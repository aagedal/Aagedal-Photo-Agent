import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("iCloud sync coordinator")
struct ICloudSyncCoordinatorTests {
    @Test("Cloud routing workers retain task context and durable cancellation", arguments: [0, 1, 2, 3])
    @MainActor
    func routingDispatchWorkers(kind: Int) async throws {
        let root = URL(fileURLWithPath: "/virtual/cloud-worker")
        let queue = DispatchSerialQueue(label: "test.cloud-routing.\(kind)")
        let check: @Sendable () -> Void = {
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(KeywordListsStoreStorageOverride.current == root)
            #expect(!Thread.isMainThread)
        }
        let merge: @Sendable (URL, URL) throws -> Void = { source, destination in
            check()
            #expect(source == root)
            #expect(destination == root.appendingPathComponent("cloud"))
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try await Task {
            try await KeywordListsStoreStorageOverride.$current.withValue(root) {
                switch kind {
                case 0:
                    let service = ICloudAvailabilityProbeService(resolveAvailability: {
                        check()
                        withUnsafeCurrentTask { $0?.cancel() }
                        return true
                    }, filesystemQueue: queue)
                    #expect(await service.probe() == .cancelledAfterResolution(wasAvailable: true))
                case 1:
                    let service = TemplateICloudRoutingService(access: TemplateICloudRoutingFileAccess(
                        localRoot: {
                            check()
                            return TemplateICloudLocalRoot(url: root, release: check)
                        },
                        cloudRootURL: { check(); return root.appendingPathComponent("cloud") },
                        merge: merge
                    ), filesystemQueue: queue)
                    guard case .committed(let commit) = try await service.reconcile(enabled: true, requestID: UUID()) else {
                        Issue.record("Missing durable template merge"); return
                    }
                    #expect(commit.cancellationRequestedAfterCommit)
                case 2:
                    let service = LibraryICloudRoutingService(access: LibraryICloudRoutingFileAccess(
                        localRootURL: { check(); return root },
                        cloudRootURL: { check(); return root.appendingPathComponent("cloud") },
                        ensureDirectory: { _ in check() }, merge: merge
                    ), filesystemQueue: queue)
                    guard case .committed(let commit) = try await service.reconcile(enabled: true, requestID: UUID()) else {
                        Issue.record("Missing durable library merge"); return
                    }
                    #expect(commit.cancellationRequestedAfterCommit)
                default:
                    let service = KnownPeopleICloudRoutingService(access: KnownPeopleICloudRoutingFileAccess(
                        localRootURL: { check(); return root },
                        cloudRootURL: { check(); return root.appendingPathComponent("cloud") },
                        ensureDirectory: { _ in check() }, merge: merge
                    ), filesystemQueue: queue)
                    guard case .committed(let commit) = try await service.reconcile(enabled: true, requestID: UUID()) else {
                        Issue.record("Missing durable Known People merge"); return
                    }
                    #expect(commit.cancellationRequestedAfterCommit)
                }
            }
        }.value
    }

    @Test("keyword and people watcher root replacement discards queued old-query callbacks", arguments: [false, true])
    @MainActor
    func watcherRootReplacement(knownPeople: Bool) async {
        var enabled = true
        var started: [CloudCallbackCountingQuery] = []
        var stopped: [NSMetadataQuery] = []
        let first = URL(fileURLWithPath: "/virtual/first")
        let second = URL(fileURLWithPath: "/virtual/second")
        let makeQuery: () -> NSMetadataQuery = {
            let query = CloudCallbackCountingQuery()
            started.append(query)
            return query
        }
        let people = KnownPeopleCloudCoordinator(
            isEnabled: { enabled }, makeMetadataQuery: makeQuery,
            startMetadataQuery: { _ in }, stopMetadataQuery: { stopped.append($0) }
        )
        let keywords = KeywordListsCloudCoordinator(
            isEnabled: { enabled }, makeMetadataQuery: makeQuery,
            startMetadataQuery: { _ in }, stopMetadataQuery: { stopped.append($0) }
        )
        let refresh: (URL) -> Void = { root in
            if knownPeople { people.refresh(resolvedRoot: root) }
            else { keywords.refresh(resolvedRoot: root) }
        }
        refresh(first)
        refresh(first)
        #expect(started.count == 1)
        NotificationCenter.default.post(name: .NSMetadataQueryDidUpdate, object: started[0])
        refresh(second)
        #expect(started.count == 2)
        #expect(stopped.count == 1)
        // FIFO MainActor jobs posted by the observer precede this sentinel.
        await Task { @MainActor in }.value
        #expect(started[0].readCount == 0)
        #expect(started[1].readCount == 0)
        NotificationCenter.default.post(name: .NSMetadataQueryDidUpdate, object: started[1])
        await Task { @MainActor in }.value
        #expect(started[1].readCount == 1)
        NotificationCenter.default.post(name: .NSMetadataQueryDidUpdate, object: started[1])
        enabled = false
        if knownPeople { people.refresh() } else { keywords.refresh() }
        await Task { @MainActor in }.value
        #expect(started[1].readCount == 1)
        #expect(stopped.count == 2)
    }

    @Test("Known People watcher follows a generation pointer moved by another Mac")
    @MainActor
    func knownPeopleGenerationPointerSwitch() async throws {
        let cloud = URL(fileURLWithPath: "/virtual/KnownPeople")
        let generations = cloud.appendingPathComponent("generations", isDirectory: true)
        let first = generations.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let second = generations.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        #expect(KnownPeopleCloudCoordinator.cloudRoot(forLibraryRoot: first).path == cloud.path)
        #expect(KnownPeopleCloudCoordinator.cloudRoot(forLibraryRoot: cloud).path == cloud.path)
        let pointer = cloud.appendingPathComponent(KnownPeopleCloudGenerationPointer.fileName)
        #expect(KnownPeopleCloudCoordinator.isGenerationPointer(pointer, root: first))
        #expect(KnownPeopleCloudCoordinator.isGenerationPointer(pointer, root: cloud))
        #expect(!KnownPeopleCloudCoordinator.isGenerationPointer(
            first.appendingPathComponent(KnownPeopleCloudGenerationPointer.fileName), root: first))

        // The pointer names the new generation before its files have synced: the first
        // resolution fails and the watcher keeps the current library, then retries.
        var resolutions: [Result<URL?, Error>] = [.failure(CocoaError(.fileReadCorruptFile)), .success(second)]
        var resolvedRoots: [URL] = []
        var activated: [URL] = []
        var started: [NSMetadataQuery] = []
        var stopped: [NSMetadataQuery] = []
        let coordinator = KnownPeopleCloudCoordinator(
            isEnabled: { true },
            makeMetadataQuery: { CloudCallbackCountingQuery() },
            startMetadataQuery: { started.append($0) },
            stopMetadataQuery: { stopped.append($0) },
            resolveGeneration: { root in
                resolvedRoots.append(root)
                return try resolutions.removeFirst().get()
            },
            activateLibrary: { activated.append($0) },
            retryDelays: [.milliseconds(1)]
        )
        coordinator.refresh(resolvedRoot: first)
        #expect(started.count == 1)
        coordinator.recheckActiveGeneration()
        for _ in 0..<500 where coordinator.activeRoot != second {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(resolvedRoots.map(\.path) == [cloud.path, cloud.path])
        #expect(coordinator.activeRoot == second)
        #expect(activated == [second])
        #expect(started.count == 2)
        #expect(stopped.count == 1)

        // Re-resolving to the library already followed changes nothing.
        resolutions = [.success(second)]
        coordinator.recheckActiveGeneration()
        for _ in 0..<500 where !resolutions.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        await Task { @MainActor in }.value
        #expect(activated == [second])
        #expect(started.count == 2)
    }

    @Test("keyword-list monitoring resolves and creates its root off MainActor")
    @MainActor
    func keywordMonitoringRootPreparation() async throws {
        let root = URL(fileURLWithPath: "/virtual/Lists")
        let service = KeywordListsRoutingService(access: KeywordListsRoutingFileAccess(
            localRootURL: { URL(fileURLWithPath: "/virtual/local") },
            cloudRootURL: {
                #expect(!Thread.isMainThread)
                return root
            },
            merge: { _, _ in Issue.record("monitoring must not merge storage") }
        ), ensureDirectory: { url in
            #expect(!Thread.isMainThread)
            #expect(url == root)
        })
        #expect(try await service.prepareMonitoringRoot() == root)
    }

    @Test("keyword-list monitoring handles unavailable roots and directory failure")
    func keywordMonitoringRootFailures() async throws {
        let unavailable = KeywordListsRoutingService(access: KeywordListsRoutingFileAccess(
            localRootURL: { URL(fileURLWithPath: "/virtual/local") },
            cloudRootURL: { nil },
            merge: { _, _ in Issue.record("unexpected merge") }
        ), ensureDirectory: { _ in Issue.record("unavailable root must not be created") })
        #expect(try await unavailable.prepareMonitoringRoot() == nil)
        let failure = KeywordListsRoutingService(access: KeywordListsRoutingFileAccess(
            localRootURL: { URL(fileURLWithPath: "/virtual/local") },
            cloudRootURL: { URL(fileURLWithPath: "/virtual/Lists") },
            merge: { _, _ in Issue.record("unexpected merge") }
        ), ensureDirectory: { _ in throw CocoaError(.fileWriteNoPermission) })
        do {
            _ = try await failure.prepareMonitoringRoot()
            Issue.record("directory failure must propagate")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteNoPermission)
        }
    }

    @Test("cancelled keyword monitoring cannot access or publish a root")
    func keywordMonitoringCancellation() async {
        let preCancelled = KeywordListsRoutingService(access: KeywordListsRoutingFileAccess(
            localRootURL: { URL(fileURLWithPath: "/virtual/local") },
            cloudRootURL: { Issue.record("cancelled setup must not resolve"); return nil },
            merge: { _, _ in Issue.record("unexpected merge") }
        ), ensureDirectory: { _ in Issue.record("cancelled setup must not create") })
        let cancelledBefore = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await preCancelled.prepareMonitoringRoot(); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        #expect(cancelledBefore)

        let cancelledDuring = KeywordListsRoutingService(access: KeywordListsRoutingFileAccess(
            localRootURL: { URL(fileURLWithPath: "/virtual/local") },
            cloudRootURL: { URL(fileURLWithPath: "/virtual/Lists") },
            merge: { _, _ in Issue.record("unexpected merge") }
        ), ensureDirectory: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        let rejected = await Task {
            do { _ = try await cancelledDuring.prepareMonitoringRoot(); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        #expect(rejected)
    }

    @Test("keyword watcher caches its prepared root and rejects cancelled setup")
    func keywordWatcherPreparationContract() throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: workspace.appendingPathComponent(
            "Aagedal Photo Agent/Services/KeywordListsCloudCoordinator.swift"
        ), encoding: .utf8)
        #expect(source.contains("try await KeywordListsRoutingService.shared.prepareMonitoringRoot()"))
        #expect(source.contains("guard !Task.isCancelled, let self else { return }"))
        #expect(source.contains("guard let root = resolvedRoot else { return }"))
        #expect(!source.contains("iCloudContainerListsURL"))
        #expect(!source.contains("CloudCoordinatedIO.ensureDirectory"))
        #expect(!source.contains("FileManager.default"))
        #expect(!source.contains("break"))
    }

    @Test("background preferences notifications return while MainActor is occupied")
    @MainActor
    func backgroundPreferenceNotificationDoesNotWaitForMainActor() async {
        let returned = DispatchSemaphore(value: 0)
        let handled = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            PreferencesSyncService.deliverNotification {
                MainActor.assertIsolated()
                handled.signal()
            }
            returned.signal()
        }
        // Model ImageIO holding its RAW initialization lock while posting defaults.
        // The poster must return even when this actor cannot execute its callback.
        #expect(Self.waitForNotificationSignal(returned))
        let delivered = await Task.detached {
            Self.waitForNotificationSignal(handled)
        }.value
        #expect(delivered)
    }

    // Deliberately occupy the actor to reproduce the decoder lock/notification cycle.
    // Keep this synchronous helper bounded so a regression fails instead of hanging tests.
    nonisolated private static func waitForNotificationSignal(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 2) == .success
    }

    @Test("main-thread preferences notifications preserve synchronous echo suppression")
    @MainActor
    func mainPreferenceNotificationStaysInline() {
        let handled = DispatchSemaphore(value: 0)
        PreferencesSyncService.deliverNotification { handled.signal() }
        #expect(handled.wait(timeout: .now()) == .success)
    }

    @Test("master sync includes every user-facing category")
    func masterCategoryCoverage() {
        #expect(ICloudSyncCoordinator.masterCategories == [
            .preferences,
            .keywordLists,
            .templates,
            .knownPeople,
            .teams,
            .watermarks,
            .events,
        ])
    }

    @Test("iCloud availability resolution runs off MainActor and returns immutable state")
    @MainActor
    func iCloudAvailabilityRunsOffMainActor() async {
        let availableProbe = ICloudAvailabilityThreadProbe(available: true)
        let availableService = ICloudAvailabilityProbeService(
            resolveAvailability: availableProbe.resolve
        )
        let unavailableProbe = ICloudAvailabilityThreadProbe(available: false)
        let unavailableService = ICloudAvailabilityProbeService(
            resolveAvailability: unavailableProbe.resolve
        )

        let available = await availableService.probe()
        let unavailable = await unavailableService.probe()

        #expect(available == .available)
        #expect(unavailable == .unavailable)
        #expect(availableProbe.callCount == 1)
        #expect(unavailableProbe.callCount == 1)
        #expect(!availableProbe.ranOnMainThread)
        #expect(!unavailableProbe.ranOnMainThread)
    }

    @Test("iCloud availability distinguishes cancellation around container resolution")
    func iCloudAvailabilityCancellationEvidence() async {
        let preCancelledProbe = ICloudAvailabilityThreadProbe(available: true)
        let preCancelledService = ICloudAvailabilityProbeService(
            resolveAvailability: preCancelledProbe.resolve
        )
        let preCancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await preCancelledService.probe()
        }.value

        #expect(preCancelled == .cancelledBeforeResolution)
        #expect(preCancelledProbe.callCount == 0)

        let postCancelledProbe = ICloudAvailabilityThreadProbe(
            available: true,
            cancelDuringResolution: true
        )
        let postCancelledService = ICloudAvailabilityProbeService(
            resolveAvailability: postCancelledProbe.resolve
        )
        let postCancelled = await Task {
            await postCancelledService.probe()
        }.value

        #expect(postCancelled == .cancelledAfterResolution(wasAvailable: true))
        #expect(postCancelledProbe.callCount == 1)
    }

    @Test("Preferences sync commits only after current availability evidence")
    @MainActor
    func preferencesSyncWaitsForAvailability() async {
        let availablePreferences = PreferencesSyncControllerProbe()
        let availableCoordinator = ICloudSyncCoordinator(
            availabilityProbe: ICloudAvailabilityProbeService(resolveAvailability: { true }),
            preferencesSync: availablePreferences
        )

        availableCoordinator.setPreferencesEnabled(true)
        await waitForAvailabilityPublication(in: availableCoordinator)

        #expect(availableCoordinator.iCloudAvailability == .available)
        #expect(availableCoordinator.preferencesEnabled)
        #expect(availablePreferences.setValues == [true])
        #expect(availableCoordinator.lastError == nil)

        let unavailablePreferences = PreferencesSyncControllerProbe()
        let unavailableCoordinator = ICloudSyncCoordinator(
            availabilityProbe: ICloudAvailabilityProbeService(resolveAvailability: { false }),
            preferencesSync: unavailablePreferences
        )

        unavailableCoordinator.setPreferencesEnabled(true)
        await waitForAvailabilityPublication(in: unavailableCoordinator)

        #expect(unavailableCoordinator.iCloudAvailability == .unavailable)
        #expect(!unavailableCoordinator.preferencesEnabled)
        #expect(unavailablePreferences.setValues.isEmpty)
        #expect(unavailableCoordinator.lastError != nil)
    }

    @Test("keyword-list routing resolves and merges off MainActor in both directions")
    @MainActor
    func keywordListRoutingRunsOffMainActor() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-lists", isDirectory: true)
        let cloud = URL(fileURLWithPath: "/virtual/cloud-lists", isDirectory: true)
        let probe = KeywordListsRoutingProbe(local: local, cloud: cloud)
        let service = KeywordListsRoutingService(access: probe.fileAccess)
        let enableID = UUID()
        let disableID = UUID()

        let enable = try await service.reconcile(enabled: true, requestID: enableID)
        let disable = try await service.reconcile(enabled: false, requestID: disableID)

        #expect(enable == .committed(KeywordListsRoutingCommit(
            requestID: enableID,
            enabled: true,
            sourceURL: local,
            destinationURL: cloud,
            performedMerge: true,
            cancellationRequestedAfterCommit: false
        )))
        #expect(disable == .committed(KeywordListsRoutingCommit(
            requestID: disableID,
            enabled: false,
            sourceURL: cloud,
            destinationURL: local,
            performedMerge: true,
            cancellationRequestedAfterCommit: false
        )))
        let merges = probe.merges
        #expect(merges.count == 2)
        #expect(merges[0].0 == local)
        #expect(merges[0].1 == cloud)
        #expect(merges[1].0 == cloud)
        #expect(merges[1].1 == local)
        #expect(!probe.ranOnMainThread)
    }

    @Test("keyword-list routing reports unavailable without entering the merger")
    func keywordListRoutingUnavailable() async throws {
        let probe = KeywordListsRoutingProbe(
            local: URL(fileURLWithPath: "/virtual/local"),
            cloud: nil
        )
        let service = KeywordListsRoutingService(access: probe.fileAccess)
        let requestID = UUID()

        let result = try await service.reconcile(enabled: true, requestID: requestID)

        #expect(result == .unavailable(requestID: requestID, enabled: true))
        #expect(probe.merges.isEmpty)
    }

    @Test("turning keyword-list sync off remains available without an iCloud container")
    func keywordListRoutingDisableWithoutCloud() async throws {
        let local = URL(fileURLWithPath: "/virtual/local")
        let probe = KeywordListsRoutingProbe(local: local, cloud: nil)
        let service = KeywordListsRoutingService(access: probe.fileAccess)
        let requestID = UUID()

        let result = try await service.reconcile(enabled: false, requestID: requestID)

        #expect(result == .committed(KeywordListsRoutingCommit(
            requestID: requestID,
            enabled: false,
            sourceURL: local,
            destinationURL: local,
            performedMerge: false,
            cancellationRequestedAfterCommit: false
        )))
        #expect(probe.merges.isEmpty)
    }

    @Test("turning templates, libraries, and known-people sync off remains available without iCloud")
    func otherCategoriesDisableWithoutCloud() async throws {
        let local = URL(fileURLWithPath: "/virtual/local")

        let templateID = UUID()
        let templateService = TemplateICloudRoutingService(access: TemplateICloudRoutingFileAccess(
            localRoot: { TemplateICloudLocalRoot(url: local, release: {}) },
            cloudRootURL: { nil },
            merge: { _, _ in Issue.record("Disable without cloud must not attempt merge") }
        ))
        let templateResult = try await templateService.reconcile(enabled: false, requestID: templateID)
        #expect(templateResult == .committed(TemplateICloudRoutingCommit(
            requestID: templateID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: local,
            sourceURL: local,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))

        let libraryID = UUID()
        let libraryService = LibraryICloudRoutingService(access: LibraryICloudRoutingFileAccess(
            localRootURL: { local },
            cloudRootURL: { nil },
            ensureDirectory: { _ in },
            merge: { _, _ in Issue.record("Disable without cloud must not attempt merge") }
        ))
        let libraryResult = try await libraryService.reconcile(enabled: false, requestID: libraryID)
        #expect(libraryResult == .committed(LibraryICloudRoutingCommit(
            requestID: libraryID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: local,
            sourceURL: local,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))

        let peopleID = UUID()
        let peopleService = KnownPeopleICloudRoutingService(access: KnownPeopleICloudRoutingFileAccess(
            localRootURL: { local },
            cloudRootURL: { nil },
            ensureDirectory: { _ in },
            merge: { _, _ in Issue.record("Disable without cloud must not attempt merge") }
        ))
        let peopleResult = try await peopleService.reconcile(enabled: false, requestID: peopleID)
        #expect(peopleResult == .committed(KnownPeopleICloudRoutingCommit(
            requestID: peopleID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: local,
            sourceURL: local,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))
    }

    @Test("keyword-list routing returns durable evidence when cancellation arrives during merge")
    func keywordListRoutingDurableCancellation() async throws {
        let local = URL(fileURLWithPath: "/virtual/local")
        let cloud = URL(fileURLWithPath: "/virtual/cloud")
        let probe = KeywordListsRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringMerge: true
        )
        let service = KeywordListsRoutingService(access: probe.fileAccess)
        let requestID = UUID()

        let result = try await Task {
            try await service.reconcile(enabled: true, requestID: requestID)
        }.value

        #expect(result == .committed(KeywordListsRoutingCommit(
            requestID: requestID,
            enabled: true,
            sourceURL: local,
            destinationURL: cloud,
            performedMerge: true,
            cancellationRequestedAfterCommit: true
        )))
    }

    @Test("Templates iCloud routing balances security scope off MainActor in both directions")
    @MainActor
    func templateRoutingRunsOffMainActorAndBalancesScope() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-templates", isDirectory: true)
        let cloud = URL(fileURLWithPath: "/virtual/cloud-templates", isDirectory: true)
        let probe = TemplateICloudRoutingProbe(local: local, cloud: cloud)
        let service = TemplateICloudRoutingService(access: probe.fileAccess)
        let enableID = UUID()
        let disableID = UUID()

        let enable = try await service.reconcile(enabled: true, requestID: enableID)
        let disable = try await service.reconcile(enabled: false, requestID: disableID)

        #expect(enable == .committed(TemplateICloudRoutingCommit(
            requestID: enableID,
            enabled: true,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: local,
            destinationURL: cloud,
            cancellationRequestedAfterCommit: false
        )))
        #expect(disable == .committed(TemplateICloudRoutingCommit(
            requestID: disableID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: cloud,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))
        #expect(probe.merges.map(\.0) == [local, cloud])
        #expect(probe.merges.map(\.1) == [cloud, local])
        #expect(probe.localResolutions == 2)
        #expect(probe.releases == 2)
        #expect(!probe.ranOnMainThread)
    }

    @Test("Templates routing balances security scope for unavailable and cancelled work")
    func templateRoutingBalancesScopeWithoutCommit() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-templates")
        let unavailableProbe = TemplateICloudRoutingProbe(local: local, cloud: nil)
        let unavailableService = TemplateICloudRoutingService(access: unavailableProbe.fileAccess)
        let unavailableID = UUID()

        let unavailable = try await unavailableService.reconcile(
            enabled: true,
            requestID: unavailableID
        )

        #expect(unavailable == .unavailable(requestID: unavailableID, enabled: true))
        #expect(unavailableProbe.merges.isEmpty)
        #expect(unavailableProbe.releases == 1)

        let cloud = URL(fileURLWithPath: "/virtual/cloud-templates")
        let cancelledProbe = TemplateICloudRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringResolution: true
        )
        let cancelledService = TemplateICloudRoutingService(access: cancelledProbe.fileAccess)
        let cancelledID = UUID()

        let cancelled = try await Task {
            try await cancelledService.reconcile(enabled: false, requestID: cancelledID)
        }.value

        #expect(cancelled == .cancelledBeforeCommit(requestID: cancelledID, enabled: false))
        #expect(cancelledProbe.merges.isEmpty)
        #expect(cancelledProbe.releases == 1)
    }

    @Test("Templates routing releases security scope after a durable cancelled merge or error")
    func templateRoutingBalancesScopeAfterMerge() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-templates")
        let cloud = URL(fileURLWithPath: "/virtual/cloud-templates")
        let cancelledProbe = TemplateICloudRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringMerge: true
        )
        let cancelledService = TemplateICloudRoutingService(access: cancelledProbe.fileAccess)
        let cancelledID = UUID()

        let cancelled = try await Task {
            try await cancelledService.reconcile(enabled: true, requestID: cancelledID)
        }.value

        #expect(cancelled == .committed(TemplateICloudRoutingCommit(
            requestID: cancelledID,
            enabled: true,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: local,
            destinationURL: cloud,
            cancellationRequestedAfterCommit: true
        )))
        #expect(cancelledProbe.releases == 1)

        let failingProbe = TemplateICloudRoutingProbe(
            local: local,
            cloud: cloud,
            mergeError: TemplateICloudRoutingProbe.ProbeError.mergeFailed
        )
        let failingService = TemplateICloudRoutingService(access: failingProbe.fileAccess)

        await #expect(throws: TemplateICloudRoutingProbe.ProbeError.mergeFailed) {
            try await failingService.reconcile(enabled: false, requestID: UUID())
        }
        #expect(failingProbe.releases == 1)
    }

    @Test("Known People iCloud routing resolves and merges off MainActor in both directions")
    @MainActor
    func knownPeopleRoutingRunsOffMainActor() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-known-people", isDirectory: true)
        let cloud = URL(fileURLWithPath: "/virtual/cloud-known-people", isDirectory: true)
        let probe = KnownPeopleICloudRoutingProbe(local: local, cloud: cloud)
        let service = KnownPeopleICloudRoutingService(access: probe.fileAccess)
        let enableID = UUID()
        let disableID = UUID()

        let enable = try await service.reconcile(enabled: true, requestID: enableID)
        let disable = try await service.reconcile(enabled: false, requestID: disableID)

        #expect(enable == .committed(KnownPeopleICloudRoutingCommit(
            requestID: enableID,
            enabled: true,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: local,
            destinationURL: cloud,
            cancellationRequestedAfterCommit: false
        )))
        #expect(disable == .committed(KnownPeopleICloudRoutingCommit(
            requestID: disableID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: cloud,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))
        #expect(probe.merges.map(\.0) == [local, cloud])
        #expect(probe.merges.map(\.1) == [cloud, local])
        #expect(!probe.ranOnMainThread)
    }

    @Test("A damaged Known People generation pointer routes to the local library, not legacy cloud records")
    func damagedGenerationPointerAvoidsLegacyRoot() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KnownPeopleDamagedPointer-\(UUID().uuidString)", isDirectory: true)
        let local = parent.appendingPathComponent("local", isDirectory: true)
        let cloud = parent.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let probe = KnownPeopleICloudRoutingProbe(local: local, cloud: cloud)
        let service = KnownPeopleICloudRoutingService(access: probe.fileAccess)

        #expect(await service.storageURL(syncEnabled: true) == cloud)
        try Data("{\"not\":\"a pointer\"}".utf8).write(
            to: cloud.appendingPathComponent(KnownPeopleCloudGenerationPointer.fileName))
        #expect(await service.storageURL(syncEnabled: true) == local)
        #expect(await service.storageURL(syncEnabled: false) == local)

        // A generation this Mac already resolved keeps serving while the pointer is unreadable.
        let key = UserDefaultsKeys.knownPeopleICloudGenerationID
        let previous = AppDefaults.store.object(forKey: key)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: key) }
            else { AppDefaults.store.removeObject(forKey: key) }
        }
        let id = UUID().uuidString.lowercased()
        let generation = cloud.appendingPathComponent(KnownPeopleCloudGenerationPointer.generationsDirectory)
            .appendingPathComponent(id, isDirectory: true)
        AppDefaults.store.set(id, forKey: key)
        #expect(await service.storageURL(syncEnabled: true) == local)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: true)
        #expect(await service.storageURL(syncEnabled: true).standardizedFileURL == generation.standardizedFileURL)
    }

    @Test("Opt-in Known People crops follow routing without entering the managed root")
    func knownPeopleCropRouting() async throws {
        let key = UserDefaultsKeys.knownPeopleRetainUpgradeSources
        let previous = AppDefaults.store.object(forKey: key)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: key) }
            else { AppDefaults.store.removeObject(forKey: key) }
        }
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KnownPeopleCropRouting-\(UUID().uuidString)", isDirectory: true)
        let local = parent.appendingPathComponent("local", isDirectory: true)
        let cloud = parent.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let crops = KnownPeopleUpgradeSourceStore.directory(for: local)
        try FileManager.default.createDirectory(at: crops, withIntermediateDirectories: true)
        let probe = KnownPeopleICloudRoutingProbe(local: local, cloud: cloud)
        let service = KnownPeopleICloudRoutingService(access: probe.fileAccess)
        AppDefaults.store.set(true, forKey: key)
        let result = try await KnownPeopleCropSyncConsentContext.$confirmedForThisReconcile
            .withValue(true) { try await service.reconcile(enabled: true, requestID: UUID()) }
        guard case .committed = result else {
            Issue.record("Crop routing did not commit")
            return
        }
        #expect(probe.merges.map(\.0) == [local, crops])
        #expect(probe.merges.map(\.1) == [cloud,
            KnownPeopleUpgradeSourceStore.directory(for: cloud)])
        #expect(crops.path != local.appendingPathComponent("upgrade_sources").path)
    }

    @Test("Known People routing uses the pointer's exact active generation")
    func knownPeopleRoutingUsesActiveGeneration() async throws {
        let parent = URL(fileURLWithPath:
            "/private/tmp/KnownPeopleRoutingGeneration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let local = parent.appendingPathComponent("local", isDirectory: true)
        let cloud = parent.appendingPathComponent("cloud", isDirectory: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PeopleLibraryV2", isDirectory: true)
        let source = parent.appendingPathComponent("source.aagedalpeople", isDirectory: true)
        let files = [
            "manifest.json": "manifest.json.base64",
            "people.json": "people.json.base64",
            "editor/photo-agent.json": "editor-photo-agent.json.base64",
            "embeddings/cccccccc-cccc-cccc-cccc-cccccccccccc.fem2": "embedding.fem2.base64",
        ]
        for (path, encodedName) in files {
            let text = try String(contentsOf: fixture.appendingPathComponent(encodedName),
                                  encoding: .utf8)
            let destination = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let bytes = try #require(Data(base64Encoded:
                text.components(separatedBy: .whitespacesAndNewlines).joined()))
            try bytes.write(to: destination)
        }
        let snapshot = try await KnownPeoplePackageDirectoryReader().read(directoryURL: source)
        let publication = try await KnownPeopleCloudGenerationPublisher().publish(
            snapshot: snapshot, cloudRootURL: cloud
        )
        let probe = KnownPeopleICloudRoutingProbe(local: local, cloud: cloud)
        let service = KnownPeopleICloudRoutingService(access: probe.fileAccess)

        guard case .committed(let enable) = try await service.reconcile(
            enabled: true, requestID: UUID()
        ) else {
            Issue.record("Expected committed enable route")
            return
        }
        guard case .committed(let disable) = try await service.reconcile(
            enabled: false, requestID: UUID()
        ) else {
            Issue.record("Expected committed disable route")
            return
        }

        #expect(enable.destinationURL == publication.destinationURL)
        #expect(disable.sourceURL == publication.destinationURL)
        #expect(probe.merges.map(\.0) == [local, publication.destinationURL])
        #expect(probe.merges.map(\.1) == [publication.destinationURL, local])
    }

    @Test("Known People routing reports unavailable before entering the recursive merger")
    func knownPeopleRoutingUnavailable() async throws {
        let probe = KnownPeopleICloudRoutingProbe(
            local: URL(fileURLWithPath: "/virtual/local-known-people"),
            cloud: nil
        )
        let service = KnownPeopleICloudRoutingService(access: probe.fileAccess)
        let requestID = UUID()

        let result = try await service.reconcile(enabled: true, requestID: requestID)

        #expect(result == .unavailable(requestID: requestID, enabled: true))
        #expect(probe.merges.isEmpty)
    }

    @Test("Known People routing distinguishes pre-commit cancellation from a durable merge")
    func knownPeopleRoutingCancellationEvidence() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-known-people")
        let cloud = URL(fileURLWithPath: "/virtual/cloud-known-people")
        let beforeProbe = KnownPeopleICloudRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringResolution: true
        )
        let beforeService = KnownPeopleICloudRoutingService(access: beforeProbe.fileAccess)
        let beforeID = UUID()

        let before = try await Task {
            try await beforeService.reconcile(enabled: true, requestID: beforeID)
        }.value

        #expect(before == .cancelledBeforeCommit(requestID: beforeID, enabled: true))
        #expect(beforeProbe.merges.isEmpty)

        let afterProbe = KnownPeopleICloudRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringMerge: true
        )
        let afterService = KnownPeopleICloudRoutingService(access: afterProbe.fileAccess)
        let afterID = UUID()

        let after = try await Task {
            try await afterService.reconcile(enabled: false, requestID: afterID)
        }.value

        #expect(after == .committed(KnownPeopleICloudRoutingCommit(
            requestID: afterID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: cloud,
            destinationURL: local,
            cancellationRequestedAfterCommit: true
        )))
    }

    @Test("Known People routing waits for managed replacement ownership")
    @MainActor
    func knownPeopleRoutingWaitsForReplacementLease() async throws {
        let preferenceLease = try await knownPeopleICloudPreferenceTestGate.acquire()
        defer { preferenceLease.release() }
        let defaultsKey = UserDefaultsKeys.knownPeopleICloudEnabled
        let previous = AppDefaults.store.object(forKey: defaultsKey)
        AppDefaults.store.set(false, forKey: defaultsKey)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: defaultsKey) }
            else { AppDefaults.store.removeObject(forKey: defaultsKey) }
        }
        let gate = KnownPeopleRouteMutationGate()
        let replacement = try await gate.acquire()
        let routing = KnownPeopleRoutingCallProbe()
        let coordinator = ICloudSyncCoordinator(knownPeopleRouting: routing,
            knownPeopleRouteMutationGate: gate,
            knownPeopleLocalStateRequiresReconciliation: { false })

        coordinator.setKnownPeopleEnabled(true, confirmedFirstEnable: true)
        try await waitForRouteGateWaiters(1, gate: gate)
        #expect(await routing.callCount == 0)
        replacement.release()
        try await waitForRoutingCalls(1, probe: routing)
        #expect(await routing.callCount == 1)
    }

    @Test("Local interchange availability reflects queued and completed Known People routing")
    @MainActor
    func localInterchangeRoutingStatus() async throws {
        let preferenceLease = try await knownPeopleICloudPreferenceTestGate.acquire()
        defer { preferenceLease.release() }
        let defaultsKey = UserDefaultsKeys.knownPeopleICloudEnabled
        let previous = AppDefaults.store.object(forKey: defaultsKey)
        AppDefaults.store.set(false, forKey: defaultsKey)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: defaultsKey) }
            else { AppDefaults.store.removeObject(forKey: defaultsKey) }
        }
        let gate = KnownPeopleRouteMutationGate()
        let held = try await gate.acquire()
        let routing = KnownPeopleRoutingCallProbe()
        let coordinator = ICloudSyncCoordinator(knownPeopleRouting: routing,
            knownPeopleRouteMutationGate: gate,
            knownPeopleLocalStateRequiresReconciliation: { false })
        #expect(!coordinator.isKnownPeopleRouting)
        #expect(coordinator.canUseLocalKnownPeopleInterchange)

        coordinator.setKnownPeopleEnabled(true, confirmedFirstEnable: true)
        try await waitForRouteGateWaiters(1, gate: gate)
        #expect(coordinator.isKnownPeopleRouting)
        #expect(!coordinator.canUseLocalKnownPeopleInterchange)
        held.release()
        try await waitForRoutingCalls(1, probe: routing)
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.isKnownPeopleRouting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!coordinator.isKnownPeopleRouting)
        #expect(coordinator.canUseLocalKnownPeopleInterchange)
    }

    /// Races cancellation against lease hand-over, the window where the old "cancelled before
    /// enqueue" set kept one id forever. Every acquisition must leave no bookkeeping behind.
    @Test("Cancelled route-gate acquisitions leave no bookkeeping behind")
    func routeGateCancellationLeavesNoBookkeeping() async throws {
        let gate = KnownPeopleRouteMutationGate()
        for round in 0..<300 {
            let holder = try await gate.acquire()
            let contender = Task.detached { try await gate.acquire() }
            if round.isMultiple(of: 3) { await Task.yield() }
            if round.isMultiple(of: 2) {
                contender.cancel()
                holder.release()
            } else {
                holder.release()
                contender.cancel()
            }
            if let lease = try? await contender.value { lease.release() }
        }
        let alreadyCancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await gate.acquire()
        }
        #expect((try? await alreadyCancelled.value) == nil)
        #expect(gate.pendingRegistrationCount == 0)
        #expect(gate.waitingCount == 0)
        #expect(!gate.isHeld)
    }

    @Test("A queued cloud enable rechecks replacement reconciliation inside the lease")
    @MainActor
    func queuedCloudEnableRechecksManagedState() async throws {
        let preferenceLease = try await knownPeopleICloudPreferenceTestGate.acquire()
        defer { preferenceLease.release() }
        let defaultsKey = UserDefaultsKeys.knownPeopleICloudEnabled
        let previous = AppDefaults.store.object(forKey: defaultsKey)
        AppDefaults.store.set(false, forKey: defaultsKey)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: defaultsKey) }
            else { AppDefaults.store.removeObject(forKey: defaultsKey) }
        }
        let gate = KnownPeopleRouteMutationGate()
        let replacement = try await gate.acquire()
        let routing = KnownPeopleRoutingCallProbe()
        let state = KnownPeopleReconciliationProbe(required: false)
        let coordinator = ICloudSyncCoordinator(knownPeopleRouting: routing,
            knownPeopleRouteMutationGate: gate,
            knownPeopleLocalStateRequiresReconciliation: { state.required })

        coordinator.setKnownPeopleEnabled(true, confirmedFirstEnable: true)
        try await waitForRouteGateWaiters(1, gate: gate)
        state.required = true
        replacement.release()
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.lastError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await routing.callCount == 0)
        #expect(coordinator.lastError?.contains("reconciled explicitly") == true)
        #expect(!coordinator.knownPeopleEnabled)
    }

    @Test("Malformed local managed state blocks cloud routing conservatively")
    @MainActor
    func malformedManagedStateBlocksCloudEnable() async throws {
        let preferenceLease = try await knownPeopleICloudPreferenceTestGate.acquire()
        defer { preferenceLease.release() }
        let defaultsKey = UserDefaultsKeys.knownPeopleICloudEnabled
        let previous = AppDefaults.store.object(forKey: defaultsKey)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: defaultsKey) }
            else { AppDefaults.store.removeObject(forKey: defaultsKey) }
        }
        let routing = KnownPeopleRoutingCallProbe()
        let coordinator = ICloudSyncCoordinator(knownPeopleRouting: routing,
            knownPeopleRouteMutationGate: KnownPeopleRouteMutationGate(),
            knownPeopleLocalStateRequiresReconciliation: {
                throw KnownPeopleManagedStoreFailure.malformedState
            })

        coordinator.setKnownPeopleEnabled(true, confirmedFirstEnable: true)

        #expect(await routing.callCount == 0)
        #expect(coordinator.lastError?.contains("unsafe or malformed") == true)
    }

    @Test("library iCloud routing resolves and merges off MainActor in both directions")
    @MainActor
    func libraryRoutingRunsOffMainActor() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-library", isDirectory: true)
        let cloud = URL(fileURLWithPath: "/virtual/cloud-library", isDirectory: true)
        let probe = LibraryICloudRoutingProbe(local: local, cloud: cloud)
        let service = LibraryICloudRoutingService(access: probe.fileAccess)
        let enableID = UUID()
        let disableID = UUID()

        let enable = try await service.reconcile(enabled: true, requestID: enableID)
        let disable = try await service.reconcile(enabled: false, requestID: disableID)

        #expect(enable == .committed(LibraryICloudRoutingCommit(
            requestID: enableID,
            enabled: true,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: local,
            destinationURL: cloud,
            cancellationRequestedAfterCommit: false
        )))
        #expect(disable == .committed(LibraryICloudRoutingCommit(
            requestID: disableID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: cloud,
            destinationURL: local,
            cancellationRequestedAfterCommit: false
        )))
        #expect(probe.merges.map(\.0) == [local, cloud])
        #expect(probe.merges.map(\.1) == [cloud, local])
        #expect(!probe.ranOnMainThread)
    }

    @Test("library routing reports unavailable and distinguishes durable cancellation")
    func libraryRoutingFailureEvidence() async throws {
        let local = URL(fileURLWithPath: "/virtual/local-library")
        let unavailableProbe = LibraryICloudRoutingProbe(local: local, cloud: nil)
        let unavailableService = LibraryICloudRoutingService(access: unavailableProbe.fileAccess)
        let unavailableID = UUID()

        let unavailable = try await unavailableService.reconcile(
            enabled: true,
            requestID: unavailableID
        )

        #expect(unavailable == .unavailable(requestID: unavailableID, enabled: true))
        #expect(unavailableProbe.merges.isEmpty)

        let cloud = URL(fileURLWithPath: "/virtual/cloud-library")
        let cancelledProbe = LibraryICloudRoutingProbe(
            local: local,
            cloud: cloud,
            cancelDuringMerge: true
        )
        let cancelledService = LibraryICloudRoutingService(access: cancelledProbe.fileAccess)
        let cancelledID = UUID()

        let cancelled = try await Task {
            try await cancelledService.reconcile(enabled: false, requestID: cancelledID)
        }.value

        #expect(cancelled == .committed(LibraryICloudRoutingCommit(
            requestID: cancelledID,
            enabled: false,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: cloud,
            destinationURL: local,
            cancellationRequestedAfterCommit: true
        )))
    }

    @Test("coordinator starts serialized routing and applies only its latest request")
    func keywordListRoutingSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/ICloudSyncCoordinator.swift"
            ),
            encoding: .utf8
        )

        #expect(source.contains("keywordListsRoutingTask?.cancel()"))
        #expect(source.contains("try await KeywordListsRoutingService.shared.reconcile("))
        #expect(source.contains("keywordListsRoutingRequestID == requestID"))
        #expect(source.contains("KeywordListsStore.shared.applyICloudRoutingPreference(on, resolvedRoot: commit.destinationURL)"))
        #expect(!source.contains("let ok = KeywordListsStore.shared.setICloudEnabled(on)"))
        #expect(source.contains("try await templatesRouting.reconcile("))
        #expect(source.contains("templatesRoutingRequestID == requestID"))
        #expect(source.contains("NotificationCenter.default.post(name: .templatesStorageDidChange"))
        #expect(!source.contains("let (current, release) = AppPaths.localTemplatesDirectory()"))
        #expect(!source.contains("try mergeCopy(from: cloud, to: dest)"))
        #expect(source.contains("try await knownPeopleRouting.reconcile("))
        #expect(source.contains("knownPeopleRoutingRequestID == requestID"))
        #expect(source.contains("resolvedStorageURL: commit.destinationURL"))
        #expect(source.contains("await routingTask.value"))
        #expect(!source.contains("try mergeCopy(from: KnownPeopleService.localKnownPeopleDirectory, to: cloud)"))
        #expect(source.contains("try await teamsRouting.reconcile("))
        #expect(source.contains("teamsRoutingRequestID == requestID"))
        #expect(source.contains("resolvedStorageURL: commit.destinationURL"))
        #expect(source.contains("try await watermarksRouting.reconcile("))
        #expect(source.contains("watermarksRoutingRequestID == requestID"))
        #expect(!source.contains("try mergeCopy(from: RosterStore.localTeamsDirectory, to: cloud)"))
        #expect(!source.contains("try mergeCopy(from: WatermarkStore.localWatermarksDirectory, to: cloud)"))
        #expect(source.contains("let result = await availabilityProbe.probe()"))
        #expect(source.contains("pendingPreferencesEnabled ?? preferencesSync.isEnabled"))
        #expect(!source.contains("AppPaths.iCloudDocuments != nil"))

        let watcherSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/KnownPeopleCloudCoordinator.swift"
            ),
            encoding: .utf8
        )
        #expect(watcherSource.contains("guard !Task.isCancelled, let self else { return }"))
        #expect(watcherSource.contains("guard let root = resolvedRoot else { return }"))
        #expect(!watcherSource.contains("AppPaths.iCloudKnownPeopleURL"))

        let rosterWatcherSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/RosterCloudCoordinator.swift"
            ),
            encoding: .utf8
        )
        #expect(rosterWatcherSource.contains("let root = resolvedRoot else { return }"))
        #expect(!rosterWatcherSource.contains("AppPaths.iCloudTeamsURL"))

        let watermarkWatcherSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/WatermarkCloudCoordinator.swift"
            ),
            encoding: .utf8
        )
        #expect(watermarkWatcherSource.contains("let root = resolvedRoot else { return }"))
        #expect(!watermarkWatcherSource.contains("AppPaths.iCloudWatermarksURL"))

        let eventWatcherSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/EventCloudCoordinator.swift"
            ),
            encoding: .utf8
        )
        #expect(eventWatcherSource.contains("let root = resolvedRoot else { return }"))
        #expect(!eventWatcherSource.contains("AppPaths.iCloudEventsURL"))

        let settingsSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Settings/SettingsView.swift"
            ),
            encoding: .utf8
        )
        let contentSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ContentView.swift"
            ),
            encoding: .utf8
        )
        #expect(settingsSource.contains("publisher(for: .templatesStorageDidChange)"))
        #expect(settingsSource.contains("ICloudSyncCoordinator.shared.refreshICloudAvailability()"))
        #expect(settingsSource.contains("coordinator.iCloudAvailability == .checking"))
        #expect(contentSource.contains("publisher(for: .templatesStorageDidChange)"))
    }

    @Test("keyword-list routing unions flat lists and preserves an existing structured tree")
    func keywordListRoutingMergePolicy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KeywordListsRoutingPolicyTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceQuick = source.appendingPathComponent("quick/keywords.txt")
        let destinationQuick = destination.appendingPathComponent("quick/keywords.txt")
        let sourceStructured = source.appendingPathComponent("structured/keywords.txt")
        let destinationStructured = destination.appendingPathComponent("structured/keywords.txt")
        try FileManager.default.createDirectory(
            at: sourceQuick.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: destinationQuick.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: sourceStructured.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: destinationStructured.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("Local\nShared\n".utf8).write(to: sourceQuick)
        try Data("Cloud\nShared\n".utf8).write(to: destinationQuick)
        try Data("source tree\n".utf8).write(to: sourceStructured)
        try Data("destination tree\n".utf8).write(to: destinationStructured)

        try KeywordListsStore.reconcileTree(from: source, to: destination)

        #expect(try Data(contentsOf: destinationQuick) == Data("Cloud\nShared\nLocal\n".utf8))
        #expect(try Data(contentsOf: destinationStructured) == Data("destination tree\n".utf8))
    }

    @Test("Known People disclosure and iCloud confirmation are versioned independently")
    func knownPeoplePrivacyAcknowledgements() throws {
        let suiteName = "KnownPeoplePrivacyLifecycleTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!KnownPeoplePrivacyLifecycle.hasAcknowledgedDisclosure(in: defaults))
        #expect(!KnownPeoplePrivacyLifecycle.hasConfirmedICloudTransfer(in: defaults))
        #expect(KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: true,
            currentlyEnabled: false,
            defaults: defaults
        ))
        #expect(!KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: false,
            currentlyEnabled: true,
            defaults: defaults
        ))
        defaults.set(1, forKey: UserDefaultsKeys.knownPeopleICloudConsentVersion)
        #expect(KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: true, currentlyEnabled: true, defaults: defaults))

        KnownPeoplePrivacyLifecycle.acknowledgeDisclosure(in: defaults)
        #expect(KnownPeoplePrivacyLifecycle.hasAcknowledgedDisclosure(in: defaults))
        #expect(KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: true,
            currentlyEnabled: false,
            defaults: defaults
        ))

        KnownPeoplePrivacyLifecycle.recordICloudTransferConfirmation(in: defaults)
        #expect(KnownPeoplePrivacyLifecycle.hasConfirmedICloudTransfer(in: defaults))
        #expect(!KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: true,
            currentlyEnabled: false,
            defaults: defaults
        ))
    }

    @Test("Known People Data Management summary counts nested storage and reports its destination")
    func knownPeopleDataSummary() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KnownPeopleDataSummaryTests-\(UUID().uuidString)", isDirectory: true)
        let people = root.appendingPathComponent("people", isDirectory: true)
        let thumbnails = root.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 1, count: 7).write(to: people.appendingPathComponent("person.json"))
        try Data(repeating: 2, count: 11).write(to: thumbnails.appendingPathComponent("sample.jpg"))

        let localEvidence = await KnownPeopleDataSummaryService().summarize(
            peopleCount: 3,
            sampleCount: 8,
            storageURL: root,
            syncEnabled: false
        )
        let local = try #require(completeSummary(from: localEvidence))
        #expect(local.peopleCount == 3)
        #expect(local.sampleCount == 8)
        #expect(local.storedBytes == 18)
        #expect(local.storageDestination.contains("This Mac"))

        let cloudEvidence = await KnownPeopleDataSummaryService().summarize(
            peopleCount: 3,
            sampleCount: 8,
            storageURL: root,
            syncEnabled: true
        )
        let cloud = try #require(completeSummary(from: cloudEvidence))
        #expect(cloud.storedBytes == 18)
        #expect(cloud.storageDestination.contains("iCloud Drive"))
    }

    @Test("Known People measurement distinguishes missing storage, invalid roots, and symbolic links")
    func knownPeopleDataSummaryRootFailures() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KnownPeopleSummaryRoots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data([1, 2, 3]).write(to: file)
        let link = root.appendingPathComponent("linked-directory")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)

        #expect(KnownPeopleDataSummaryService.systemDirectorySize(at: root.appendingPathComponent("missing")) == .complete(0))
        #expect(KnownPeopleDataSummaryService.systemDirectorySize(at: file) == .unavailable)
        #expect(KnownPeopleDataSummaryService.systemDirectorySize(at: link) == .unavailable)
        #expect(KnownPeopleDataSummaryService.systemDirectorySize(at: root) == .complete(3))
    }

    @Test("Known People unavailable measurement preserves counts without advertising zero bytes")
    func knownPeopleDataSummaryUnavailable() async throws {
        let service = KnownPeopleDataSummaryService(measureDirectory: { _ in .unavailable })
        let evidence = await service.summarize(
            peopleCount: 3, sampleCount: 8,
            storageURL: URL(fileURLWithPath: "/unavailable-known-people"), syncEnabled: true
        )
        let summary = try #require(completeSummary(from: evidence))
        #expect(summary.peopleCount == 3)
        #expect(summary.sampleCount == 8)
        #expect(summary.syncEnabled)
        #expect(summary.storedBytes == nil)
    }

    @Test("Known People measurement rejects partial totals when a nested directory is unreadable")
    func knownPeopleDataSummaryUnreadableSubdirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KnownPeopleSummaryUnreadable-\(UUID().uuidString)", isDirectory: true)
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? FileManager.default.removeItem(at: root)
        }
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("readable"))
        try Data([4, 5]).write(to: blocked.appendingPathComponent("hidden"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        #expect(KnownPeopleDataSummaryService.systemDirectorySize(at: root) == .unavailable)
    }

    @Test("Known People storage measurement executes away from the main thread")
    @MainActor
    func knownPeopleDataSummaryRunsOffMainThread() async throws {
        let probe = KnownPeopleDataSummaryThreadProbe()
        let service = KnownPeopleDataSummaryService(measureDirectory: probe.measure)

        let evidence = await service.summarize(
            peopleCount: 1,
            sampleCount: 2,
            storageURL: URL(fileURLWithPath: "/simulated-known-people"),
            syncEnabled: false
        )

        let summary = try #require(completeSummary(from: evidence))
        #expect(summary.storedBytes == 23)
        #expect(!probe.ranOnMainThread)
    }

    @Test("Known People storage scans serialize and a cancelled queued request performs no read")
    @MainActor
    func knownPeopleDataSummarySerializesAndCancels() async throws {
        let probe = BlockingKnownPeopleDataSummaryProbe()
        defer { probe.release() }
        let service = KnownPeopleDataSummaryService(measureDirectory: probe.measure)
        let firstURL = URL(fileURLWithPath: "/simulated-known-people/first")
        let cancelledURL = URL(fileURLWithPath: "/simulated-known-people/cancelled")

        let first = Task {
            await service.summarize(
                peopleCount: 1,
                sampleCount: 1,
                storageURL: firstURL,
                syncEnabled: false
            )
        }
        let didBlock = await probe.waitUntilBlocked()
        #expect(didBlock, "The simulated storage measurement did not start within 30 seconds")
        guard didBlock else { return }

        let queued = Task {
            await service.summarize(
                peopleCount: 2,
                sampleCount: 2,
                storageURL: cancelledURL,
                syncEnabled: false
            )
        }
        first.cancel()
        queued.cancel()
        probe.release()

        let firstEvidence = await first.value
        let queuedEvidence = await queued.value
        #expect(firstEvidence == .cancelled)
        #expect(queuedEvidence == .cancelled)
        #expect(probe.urls == [firstURL])
    }

    @Test("Known People settings publishes only the latest complete async summary")
    func knownPeopleDataSummarySourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let settingsSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Settings/SettingsView.swift"
            ),
            encoding: .utf8
        )
        let summarySource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Models/KnownPeoplePrivacyLifecycle.swift"
            ),
            encoding: .utf8
        )

        #expect(settingsSource.contains("knownPeopleDataSummaryTask?.cancel()"))
        #expect(settingsSource.contains("await coordinator.knownPeopleStorageSnapshot()"))
        #expect(settingsSource.contains("await KnownPeopleDataSummaryService.shared.summarize("))
        #expect(settingsSource.contains("knownPeopleDataSummaryRequestID == requestID"))
        #expect(settingsSource.contains("if case .complete(let summary) = evidence"))
        #expect(!summarySource.contains("FileManager.default.enumerator"))
        #expect(!summarySource.contains("static func make("))
        #expect(!settingsSource.contains("AppPaths.iCloudKnownPeopleURL ?? KnownPeopleService.localKnownPeopleDirectory"))
    }

    private func completeSummary(
        from evidence: KnownPeopleDataSummaryEvidence
    ) -> KnownPeopleDataSummary? {
        guard case .complete(let summary) = evidence else { return nil }
        return summary
    }

    @MainActor
    private func waitForAvailabilityPublication(
        in coordinator: ICloudSyncCoordinator
    ) async {
        for _ in 0..<100 where coordinator.iCloudAvailability == .checking {
            await Task.yield()
        }
    }

    private func waitForRouteGateWaiters(_ count: Int,
                                         gate: KnownPeopleRouteMutationGate) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while gate.waitingCount != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.waitingCount == count)
    }

    private func waitForRoutingCalls(_ count: Int,
                                     probe: KnownPeopleRoutingCallProbe) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await probe.callCount != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await probe.callCount == count)
    }


    @Test("store migration preserves a newer destination and accepts a newer source")
    func migrationUsesNewestFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudMergeTests-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceFile = source.appendingPathComponent("record.json")
        let destinationFile = destination.appendingPathComponent("record.json")
        try Data("stale-local".utf8).write(to: sourceFile)
        try Data("new-cloud".utf8).write(to: destinationFile)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: sourceFile.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: destinationFile.path)

        try CloudCoordinatedIO.mergeCopyPreservingNewer(from: source, to: destination)
        #expect(try Data(contentsOf: destinationFile) == Data("new-cloud".utf8))

        try Data("newest-local".utf8).write(to: sourceFile)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: sourceFile.path)
        try CloudCoordinatedIO.mergeCopyPreservingNewer(from: source, to: destination)
        #expect(try Data(contentsOf: destinationFile) == Data("newest-local".utf8))
    }

    @Test("mergeCopyPreservingNewer refuses to overwrite an evicted .icloud destination placeholder")
    func mergeCopyPreservingNewerPreservesEvictedPlaceholder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-io-evicted-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceFile = source.appendingPathComponent("record.json")
        let placeholder = destination.appendingPathComponent(".record.json.icloud")
        let destinationFile = destination.appendingPathComponent("record.json")
        try Data("stale-local".utf8).write(to: sourceFile)
        try Data("evicted-placeholder".utf8).write(to: placeholder)

        try CloudCoordinatedIO.mergeCopyPreservingNewer(from: source, to: destination)
        #expect(!FileManager.default.fileExists(atPath: destinationFile.path))
        #expect(FileManager.default.fileExists(atPath: placeholder.path))
    }

    @Test("XMPSidecarService.saveCameraRawOnlySerialized(nil) does not create an empty sidecar")
    func resetCameraRawSerializedDoesNotCreateEmptySidecar() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xmp-reset-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let photoURL = root.appendingPathComponent("IMG_0001.JPG")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: photoURL)

        let service = XMPSidecarService()
        try await service.saveCameraRawOnlySerialized(nil, orientation: nil, for: photoURL)
        #expect(!FileManager.default.fileExists(atPath: service.sidecarURL(for: photoURL).path))

        try await service.saveCameraRawOnlySerialized(CameraRawSettings(), orientation: nil, for: photoURL)
        #expect(!FileManager.default.fileExists(atPath: service.sidecarURL(for: photoURL).path))
    }
}

nonisolated let knownPeopleICloudPreferenceTestGate = KnownPeopleRouteMutationGate()

nonisolated private final class ICloudAvailabilityThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let available: Bool
    private let cancelDuringResolution: Bool
    private var observedMainThread = false
    private var recordedCallCount = 0

    init(available: Bool, cancelDuringResolution: Bool = false) {
        self.available = available
        self.cancelDuringResolution = cancelDuringResolution
    }

    func resolve() -> Bool {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
            recordedCallCount += 1
        }
        if cancelDuringResolution {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return available
    }

    var callCount: Int { lock.withLock { recordedCallCount } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

@MainActor
private final class PreferencesSyncControllerProbe: PreferencesSyncControlling {
    private(set) var isEnabled = false
    private(set) var setValues: [Bool] = []

    func setEnabled(_ enabled: Bool) -> Bool {
        setValues.append(enabled)
        isEnabled = enabled
        return true
    }
}

nonisolated private final class TemplateICloudRoutingProbe: @unchecked Sendable {
    enum ProbeError: Error, Equatable {
        case mergeFailed
    }

    private let lock = NSLock()
    private let local: URL
    private let cloud: URL?
    private let cancelDuringResolution: Bool
    private let cancelDuringMerge: Bool
    private let mergeError: ProbeError?
    private var observedMainThread = false
    private var recordedMerges: [(URL, URL)] = []
    private var recordedLocalResolutions = 0
    private var recordedReleases = 0

    init(
        local: URL,
        cloud: URL?,
        cancelDuringResolution: Bool = false,
        cancelDuringMerge: Bool = false,
        mergeError: ProbeError? = nil
    ) {
        self.local = local
        self.cloud = cloud
        self.cancelDuringResolution = cancelDuringResolution
        self.cancelDuringMerge = cancelDuringMerge
        self.mergeError = mergeError
    }

    var fileAccess: TemplateICloudRoutingFileAccess {
        TemplateICloudRoutingFileAccess(
            localRoot: { [self] in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                    recordedLocalResolutions += 1
                }
                return TemplateICloudLocalRoot(
                    url: local,
                    release: { [self] in
                        lock.withLock {
                            observedMainThread = observedMainThread || Thread.isMainThread
                            recordedReleases += 1
                        }
                    }
                )
            },
            cloudRootURL: { [self] in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                if cancelDuringResolution {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return cloud
            },
            merge: { [self] source, destination in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                    recordedMerges.append((source, destination))
                }
                if cancelDuringMerge {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                if let mergeError {
                    throw mergeError
                }
            }
        )
    }

    var merges: [(URL, URL)] { lock.withLock { recordedMerges } }
    var localResolutions: Int { lock.withLock { recordedLocalResolutions } }
    var releases: Int { lock.withLock { recordedReleases } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

nonisolated private final class KeywordListsRoutingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let local: URL
    private let cloud: URL?
    private let cancelDuringMerge: Bool
    private var observedMainThread = false
    private var recordedMerges: [(URL, URL)] = []

    init(local: URL, cloud: URL?, cancelDuringMerge: Bool = false) {
        self.local = local
        self.cloud = cloud
        self.cancelDuringMerge = cancelDuringMerge
    }

    var fileAccess: KeywordListsRoutingFileAccess {
        KeywordListsRoutingFileAccess(
            localRootURL: { [self] in
                recordThread()
                return local
            },
            cloudRootURL: { [self] in
                recordThread()
                return cloud
            },
            merge: { [self] source, destination in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                    recordedMerges.append((source, destination))
                }
                if cancelDuringMerge {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
    }

    var merges: [(URL, URL)] { lock.withLock { recordedMerges } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }

    private func recordThread() {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
}

nonisolated private final class KnownPeopleICloudRoutingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let local: URL
    private let cloud: URL?
    private let cancelDuringResolution: Bool
    private let cancelDuringMerge: Bool
    private var observedMainThread = false
    private var recordedMerges: [(URL, URL)] = []

    init(
        local: URL,
        cloud: URL?,
        cancelDuringResolution: Bool = false,
        cancelDuringMerge: Bool = false
    ) {
        self.local = local
        self.cloud = cloud
        self.cancelDuringResolution = cancelDuringResolution
        self.cancelDuringMerge = cancelDuringMerge
    }

    var fileAccess: KnownPeopleICloudRoutingFileAccess {
        KnownPeopleICloudRoutingFileAccess(
            localRootURL: { [self] in
                recordThread()
                return local
            },
            cloudRootURL: { [self] in
                recordThread()
                if cancelDuringResolution {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return cloud
            },
            ensureDirectory: { _ in },
            merge: { [self] source, destination in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                    recordedMerges.append((source, destination))
                }
                if cancelDuringMerge {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
    }

    var merges: [(URL, URL)] { lock.withLock { recordedMerges } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }

    private func recordThread() {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
}

private actor KnownPeopleRoutingCallProbe: KnownPeopleICloudRouting {
    private(set) var callCount = 0

    func reconcile(enabled: Bool, requestID: UUID) async throws -> KnownPeopleICloudRoutingResult {
        callCount += 1
        return .unavailable(requestID: requestID, enabled: enabled)
    }

    func storageURL(syncEnabled: Bool) async -> URL {
        URL(fileURLWithPath: syncEnabled ? "/virtual/cloud-known-people" : "/virtual/local-known-people")
    }

    func cloudRootURL(ensuringDirectory: Bool) async -> URL? {
        URL(fileURLWithPath: "/virtual/cloud-known-people")
    }
}

nonisolated private final class KnownPeopleReconciliationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(required: Bool) { value = required }
    var required: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

nonisolated private final class LibraryICloudRoutingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let local: URL
    private let cloud: URL?
    private let cancelDuringMerge: Bool
    private var observedMainThread = false
    private var recordedMerges: [(URL, URL)] = []

    init(local: URL, cloud: URL?, cancelDuringMerge: Bool = false) {
        self.local = local
        self.cloud = cloud
        self.cancelDuringMerge = cancelDuringMerge
    }

    var fileAccess: LibraryICloudRoutingFileAccess {
        LibraryICloudRoutingFileAccess(
            localRootURL: { [self] in
                recordThread()
                return local
            },
            cloudRootURL: { [self] in
                recordThread()
                return cloud
            },
            ensureDirectory: { _ in },
            merge: { [self] source, destination in
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                    recordedMerges.append((source, destination))
                }
                if cancelDuringMerge {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
    }

    var merges: [(URL, URL)] { lock.withLock { recordedMerges } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }

    private func recordThread() {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
}

nonisolated private final class KnownPeopleDataSummaryThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observedMainThread = false

    var ranOnMainThread: Bool {
        lock.withLock { observedMainThread }
    }

    func measure(_ url: URL) -> KnownPeopleDataSummaryService.DirectorySizeEvidence {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return .complete(23)
    }
}

nonisolated private final class BlockingKnownPeopleDataSummaryProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var isBlocked = false
    private var isReleased = false
    private var measuredURLs: [URL] = []

    var urls: [URL] {
        condition.withLock { measuredURLs }
    }

    func measure(_ url: URL) -> KnownPeopleDataSummaryService.DirectorySizeEvidence {
        condition.lock()
        measuredURLs.append(url)
        isBlocked = true
        condition.broadcast()
        while !isReleased {
            if !condition.waitBounded() { break }
        }
        condition.unlock()
        return .complete(31)
    }

    func waitUntilBlocked(timeout: TimeInterval = 30) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [self] in
                let deadline = Date().addingTimeInterval(timeout)
                condition.lock()
                defer { condition.unlock() }
                while !isBlocked {
                    guard condition.wait(until: deadline) else {
                        continuation.resume(returning: false)
                        return
                    }
                }
                continuation.resume(returning: true)
            }
        }
    }

    func release() {
        condition.withLock {
            isReleased = true
            condition.broadcast()
        }
    }
}

/// No provider access; counting results detects callback admission on the actual observer path.
nonisolated private final class CloudCallbackCountingQuery: NSMetadataQuery {
    private let lock = NSLock()
    private var storedReadCount = 0
    var readCount: Int { lock.withLock { storedReadCount } }
    override var results: [Any] {
        lock.withLock { storedReadCount += 1 }
        return []
    }
}
