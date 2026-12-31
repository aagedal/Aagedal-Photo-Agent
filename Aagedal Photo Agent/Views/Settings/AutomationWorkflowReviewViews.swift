import Foundation
import ImageIO
import Observation
import os
import SwiftUI

// MARK: - Auto Draft Review View & Model

@MainActor
@Observable
final class AutomationAutoDraftReviewModel {
    private(set) var requests: [MCPAutoDraftReviewRequestStore.Record] = []
    private(set) var isRunning = false
    private(set) var progressText: String?
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private var activeTask: Task<Void, Never>?

    func refresh() {
        do {
            let store = try MCPAutoDraftReviewRequestStore(
                storageDirectory: MCPAutoDraftReviewRequestStore.defaultStorageDirectory()
            )
            requests = try store.records().sorted { $0.createdAt > $1.createdAt }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancel(_ record: MCPAutoDraftReviewRequestStore.Record) {
        guard let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        do {
            let store = try MCPAutoDraftReviewRequestStore(
                storageDirectory: MCPAutoDraftReviewRequestStore.defaultStorageDirectory()
            )
            _ = try store.cancel(id, requestEpoch: epoch)
            statusMessage = String(localized: "Cancelled Auto Draft request \(record.requestID).")
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveAndRun(_ record: MCPAutoDraftReviewRequestStore.Record) {
        guard !isRunning,
              let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        isRunning = true
        errorMessage = nil
        statusMessage = nil
        progressText = String(localized: "Validating authorization and preparing Auto Draft…")

        let vlmBackend = record.intent.options.mode == "advanced"
            ? AutoDevelopVLMAdvisor.resolveConfiguredVisionBackend()
            : nil

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.progressText = nil
                self.activeTask = nil
                self.refresh()
            }
            do {
                let authStore = MCPAuthorizationStore()
                let config = try authStore.load()
                guard config.isEnabled else { throw MCPAuthorizationError.disabled }

                var authorizedTargets: [(url: URL, identity: MCPFileIdentity)] = []
                for path in record.intent.canonicalPaths {
                    let target = try authStore.authorizeExistingPath(path)
                    guard !target.isDirectory else { throw MCPAutoDraftReviewRequestStore.Failure.invalidArguments }
                    authorizedTargets.append((target.url, target.identity))
                }

                let store = try MCPAutoDraftReviewRequestStore(
                    storageDirectory: MCPAutoDraftReviewRequestStore.defaultStorageDirectory()
                )
                let current = try store.inspect(id, requestEpoch: epoch)
                try store.checkFresh(current)

                let registry = try AutomationOperationRegistry(
                    storageDirectory: AutomationOperationRegistry.defaultStorageDirectory()
                )
                let ownerID = UUID()
                let operationID = UUID()
                let ownerLease = try registry.acquireOwnerLease(ownerID: ownerID)
                defer { withExtendedLifetime(ownerLease) {} }

                _ = try registry.enqueue(kind: .autoDraft, ownerID: ownerID, operationID: operationID, ownerLease: ownerLease)
                var operationStarted = false
                do {
                    _ = try store.admitAndLink(id, requestEpoch: epoch, operationID: operationID)
                    _ = try registry.start(operationID, ownerID: ownerID)
                    operationStarted = true
                    self.refresh()

                    let batch = AutoDevelopBatchService.live(
                        metadataReadService: SwiftExifReadService(),
                        writeEngine: SwiftExifWriteEngine(),
                        vlmBackend: vlmBackend
                    )
                    let options = record.intent.options.draftOptions
                    var succeeded = 0
                    var failed = 0
                    var cancelledByRequest = false
                    for (index, item) in authorizedTargets.enumerated() {
                        if Task.isCancelled { break }
                        if (try? registry.inspect(operationID).cancellationRequestedAt) != nil {
                            cancelledByRequest = true
                            break
                        }
                        guard (try? authStore.load()) == config else {
                            throw MCPAuthorizationError.rootChanged
                        }
                        // Re-verify path containment and file identity under a photo reservation
                        // before processing so post-approval symlink/file swaps fail closed.
                        let liveTarget = try authStore.authorizeExistingPath(item.url.path)
                        guard !liveTarget.isDirectory, liveTarget.identity == item.identity else {
                            failed += 1
                            continue
                        }
                        let reservation = try MCPProcessReservation.acquirePhoto(liveTarget.url)
                        defer { reservation.release() }
                        self.progressText = String(localized: "Auto Draft \(index + 1)/\(authorizedTargets.count): \(liveTarget.url.lastPathComponent)")
                        let result = await batch.process(AutoDevelopBatchTarget(url: liveTarget.url), options: options)
                        if result.succeeded { succeeded += 1 }
                        else if !result.wasCancelled { failed += 1 }
                    }

                    if Task.isCancelled || cancelledByRequest {
                        _ = try? registry.requestCancellation(operationID)
                        _ = try? registry.acknowledgeCancellation(operationID, ownerID: ownerID, outcome: .cancelled)
                        self.statusMessage = succeeded == 1
                            ? String(localized: "Auto Draft cancelled after 1 photo.")
                            : String(localized: "Auto Draft cancelled after \(succeeded) photos.")
                    } else {
                        let outcome: AutomationOperationRegistry.Outcome = failed == 0 ? .verified : .failed
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: outcome)
                        self.statusMessage = String(localized: "Auto Draft finished: \(succeeded) succeeded, \(failed) failed (operation \(operationID.uuidString.lowercased())).")
                    }
                } catch is CancellationError {
                    _ = try? registry.requestCancellation(operationID)
                    _ = try? registry.acknowledgeCancellation(operationID, ownerID: ownerID, outcome: .cancelled)
                    self.statusMessage = String(localized: "Auto Draft cancelled.")
                } catch {
                    if operationStarted {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .failed)
                    } else {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .stale)
                    }
                    throw error
                }
            } catch is CancellationError {
                self.statusMessage = String(localized: "Auto Draft cancelled.")
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stopRunning() {
        activeTask?.cancel()
    }
}

struct AutomationAutoDraftReviewView: View {
    @State private var model = AutomationAutoDraftReviewModel()
    @State private var nativeInvocation = AutomationNativeInvocationController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Client Auto Draft requests apply Develop adjustments only after your explicit approval here.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Refresh Auto Draft Requests") { model.refresh() }
                    .disabled(model.isRunning)
                if model.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Stop", role: .destructive) { model.stopRunning() }
                }
            }
            if let progress = model.progressText {
                Text(progress).font(.caption).foregroundStyle(.secondary)
            }
            if let status = model.statusMessage {
                Text(status).font(.caption).foregroundStyle(.green)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if model.requests.isEmpty {
                Text("No retained Auto Draft review requests").foregroundStyle(.secondary)
            } else {
                ForEach(model.requests, id: \.requestID) { record in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Auto Draft (\(record.intent.options.mode.capitalized)) — \(record.intent.canonicalPaths.count) photo(s)")
                                .font(.headline)
                            Spacer()
                            Text(record.state.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("Stages: WB \(record.intent.options.adjustWhiteBalance ? "on" : "off") · Tone \(record.intent.options.adjustTone ? "on" : "off") · Color \(record.intent.options.adjustColor ? "on" : "off") · Faces \(record.intent.options.useFaceDetection ? "on" : "off")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(record.intent.canonicalPaths.prefix(5), id: \.self) { path in
                            Text(path).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if record.intent.canonicalPaths.count > 5 {
                            Text("…and \(record.intent.canonicalPaths.count - 5) more").font(.caption2).foregroundStyle(.secondary)
                        }
                        if record.state == .awaitingReview {
                            HStack {
                                Button("Approve & Run Auto Draft") { model.approveAndRun(record) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.isRunning)
                                Button("Cancel", role: .destructive) { model.cancel(record) }
                                    .disabled(model.isRunning)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .onAppear { model.refresh() }
        .onDisappear { model.stopRunning() }
        .onChange(of: nativeInvocation.pendingAutoDraftReview?.id, initial: true) { _, id in
            guard let review = nativeInvocation.pendingAutoDraftReview, id != nil else { return }
            model.refresh()
            nativeInvocation.consumeAutoDraftReview(review)
        }
    }
}

// MARK: - Ingest Review View & Model

@MainActor
@Observable
final class AutomationIngestReviewModel {
    private(set) var requests: [MCPIngestReviewRequestStore.Record] = []
    private(set) var isRunning = false
    private(set) var progressText: String?
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private var activeTask: Task<Void, Never>?

    func refresh() {
        do {
            let store = try MCPIngestReviewRequestStore(
                storageDirectory: MCPIngestReviewRequestStore.defaultStorageDirectory()
            )
            requests = try store.records().sorted { $0.createdAt > $1.createdAt }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancel(_ record: MCPIngestReviewRequestStore.Record) {
        guard let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        do {
            let store = try MCPIngestReviewRequestStore(
                storageDirectory: MCPIngestReviewRequestStore.defaultStorageDirectory()
            )
            _ = try store.cancel(id, requestEpoch: epoch)
            statusMessage = String(localized: "Cancelled Ingest request \(record.requestID).")
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveAndRun(_ record: MCPIngestReviewRequestStore.Record) {
        guard !isRunning,
              let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        isRunning = true
        errorMessage = nil
        statusMessage = nil
        progressText = String(localized: "Validating paths and building ingest jobs…")

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.progressText = nil
                self.activeTask = nil
                self.refresh()
            }
            do {
                let authStore = MCPAuthorizationStore()
                let config = try authStore.load()
                guard config.isEnabled else { throw MCPAuthorizationError.disabled }

                let opts = record.intent.options
                let sourceTarget = try authStore.authorizeExistingPath(opts.sourcePath)
                let destTarget = try authStore.authorizeExistingPath(opts.destinationBasePath)
                guard sourceTarget.isDirectory, destTarget.isDirectory else {
                    throw MCPIngestPreflight.Failure.invalidArguments
                }
                var backupURLs: [URL] = []
                for backupPath in opts.backupDestinationPaths {
                    let bTarget = try authStore.authorizeExistingPath(backupPath)
                    guard bTarget.isDirectory else { throw MCPIngestPreflight.Failure.invalidArguments }
                    backupURLs.append(bTarget.url)
                }

                let store = try MCPIngestReviewRequestStore(
                    storageDirectory: MCPIngestReviewRequestStore.defaultStorageDirectory()
                )
                let current = try store.inspect(id, requestEpoch: epoch)
                try store.checkFresh(current)

                let registry = try AutomationOperationRegistry(
                    storageDirectory: AutomationOperationRegistry.defaultStorageDirectory()
                )
                let ownerID = UUID()
                let operationID = UUID()
                let ownerLease = try registry.acquireOwnerLease(ownerID: ownerID)
                defer { withExtendedLifetime(ownerLease) {} }

                _ = try registry.enqueue(kind: .ingest, ownerID: ownerID, operationID: operationID, ownerLease: ownerLease)
                var operationStarted = false
                let committedResults = OSAllocatedUnfairLock<[ImportCopyService.CopyResult]>(initialState: [])
                var capturedDatesByURL: [URL: Date] = [:]
                let destRootURL = destTarget.url

                do {
                    _ = try store.admitAndLink(id, requestEpoch: epoch, operationID: operationID)
                    _ = try registry.start(operationID, ownerID: ownerID)
                    operationStarted = true
                    self.refresh()

                    func checkNotCancelledOrRevoked() throws {
                        try Task.checkCancellation()
                        if (try? registry.inspect(operationID).cancellationRequestedAt) != nil {
                            throw CancellationError()
                        }
                        guard (try? authStore.load()) == config else {
                            throw MCPAuthorizationError.rootChanged
                        }
                    }

                    let discovery = ImportSourceDiscoveryService()
                    let discovered = try await discovery.discoverFiles(at: sourceTarget.url)
                    try checkNotCancelledOrRevoked()

                    // Authorize every discovered source file (rejects symlinks, aliases,
                    // hardlinks, private app storage, and out-of-root paths) and read EXIF
                    // capture dates off MainActor so large cards never freeze the Stop button.
                    let fileTypeFilter = opts.fileTypeFilter
                    let (imageURLs, captureDateByURL, dateStringByURL) = try await Task.detached(priority: .utility) {
                        var authorizedImages: [URL] = []
                        for url in discovered {
                            try Task.checkCancellation()
                            guard SupportedImageFormats.isSupported(url: url) else { continue }
                            let isRaw = SupportedImageFormats.isRaw(url: url)
                            let matchesFilter: Bool = switch fileTypeFilter {
                            case "rawOnly": isRaw
                            case "jpegOnly": !isRaw
                            default: true
                            }
                            guard matchesFilter else { continue }
                            guard let authFile = try? authStore.authorizeExistingPath(url.path),
                                  !authFile.isDirectory else {
                                continue
                            }
                            authorizedImages.append(authFile.url)
                        }

                        let dayFormatter = DateFormatter()
                        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
                        dayFormatter.dateFormat = "yyyy-MM-dd"
                        let exifParser = DateFormatter()
                        exifParser.locale = Locale(identifier: "en_US_POSIX")
                        exifParser.dateFormat = "yyyy:MM:dd HH:mm:ss"

                        var captureDates: [URL: Date] = [:]
                        var dateStrings: [URL: String] = [:]
                        for url in authorizedImages {
                            try Task.checkCancellation()
                            var capture: Date?
                            if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
                               let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
                               let raw = (exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (exif[kCGImagePropertyExifDateTimeDigitized] as? String) {
                                capture = exifParser.date(from: raw)
                            }
                            let resolved = capture ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                            captureDates[url] = resolved
                            dateStrings[url] = dayFormatter.string(from: resolved)
                        }
                        return (authorizedImages, captureDates, dateStrings)
                    }.value
                    capturedDatesByURL = captureDateByURL
                    try checkNotCancelledOrRevoked()

                    let conflictPolicy = ImportConflictPolicy(rawValue: opts.conflictPolicy) ?? .renameWithSuffix
                    let verificationMode = CopyVerificationMode(rawValue: opts.verificationMode) ?? .on

                    var preflightCandidates: [PreviousImportDetector.Candidate] = []
                    var jobs: [ImportCopyService.CopyJob] = []
                    var targetFolders = Set<URL>()
                    let fallbackDayFormatter = DateFormatter()
                    fallbackDayFormatter.locale = Locale(identifier: "en_US_POSIX")
                    fallbackDayFormatter.dateFormat = "yyyy-MM-dd"
                    let fallbackDateStr = fallbackDayFormatter.string(from: Date())

                    let grouped = Dictionary(grouping: imageURLs) { dateStringByURL[$0] ?? fallbackDateStr }
                    for (dateStr, files) in grouped.sorted(by: { $0.key < $1.key }) {
                        let folderURL = try authStore.authorizeOutputDirectoryPath(
                            MCPIngestPreflight.resolvedDateFolderURL(
                                base: destRootURL,
                                dateString: dateStr,
                                title: opts.title,
                                grouping: opts.dateFolderGrouping
                            ).path
                        )
                        targetFolders.insert(folderURL)
                        let hasBoth = files.contains(where: { SupportedImageFormats.isRaw(url: $0) })
                            && files.contains(where: { !SupportedImageFormats.isRaw(url: $0) })
                        let useSub = opts.createSubFolders && hasBoth

                        var verifiedDirs = Set<String>()
                        for url in files {
                            let isRaw = SupportedImageFormats.isRaw(url: url)
                            let subName = useSub ? (isRaw ? "RAW" : "JPEG") : nil
                            let rawPrimaryDir = subName.map { folderURL.appendingPathComponent($0, isDirectory: true) } ?? folderURL
                            let primaryDir: URL
                            if verifiedDirs.insert(rawPrimaryDir.path).inserted {
                                primaryDir = try authStore.authorizeOutputDirectoryPath(rawPrimaryDir.path)
                            } else {
                                primaryDir = rawPrimaryDir
                            }
                            let primaryDest = primaryDir.appendingPathComponent(url.lastPathComponent)

                            var primaryBackup: URL?
                            var extraBackups: [ImportCopyService.CopyJob.BackupLeg] = []
                            for (idx, bRoot) in backupURLs.enumerated() {
                                let bFolder = MCPIngestPreflight.resolvedDateFolderURL(
                                    base: bRoot, dateString: dateStr, title: opts.title, grouping: opts.dateFolderGrouping
                                )
                                let rawBDir = subName.map { bFolder.appendingPathComponent($0, isDirectory: true) } ?? bFolder
                                let bDir: URL
                                if verifiedDirs.insert(rawBDir.path).inserted {
                                    bDir = try authStore.authorizeOutputDirectoryPath(rawBDir.path)
                                } else {
                                    bDir = rawBDir
                                }
                                let bDest = bDir.appendingPathComponent(url.lastPathComponent)
                                if idx == 0 {
                                    primaryBackup = bDest
                                } else {
                                    extraBackups.append(.init(destination: bDest, verifyAfterWrite: verificationMode == .on))
                                }
                            }

                            preflightCandidates.append(PreviousImportDetector.Candidate(
                                source: url,
                                dateFolderName: dateStr,
                                captureDate: captureDateByURL[url]
                            ))
                            jobs.append(ImportCopyService.CopyJob(
                                source: url,
                                desiredPrimaryDest: primaryDest,
                                desiredBackupDest: primaryBackup,
                                verifyPrimaryBackup: verificationMode == .on,
                                additionalBackupLegs: extraBackups
                            ))
                        }
                    }

                    let preflight = ImportPreflightService()
                    let prepared = try await preflight.prepare(ImportPreflightService.Request(
                        jobs: jobs,
                        previousImportCandidates: preflightCandidates,
                        companionParentBySource: [:],
                        destinationBaseURL: destRootURL,
                        skipPreviouslyImported: opts.skipPreviouslyImported,
                        freezeOverwriteCollisions: conflictPolicy == .overwrite
                    ))
                    try checkNotCancelledOrRevoked()

                    let copyService = ImportCopyService()
                    let total = prepared.jobs.count
                    var processed = 0
                    let results = try await copyService.run(
                        jobs: prepared.jobs,
                        conflictPolicy: conflictPolicy,
                        verificationMode: verificationMode,
                        verifyBackup: verificationMode == .on,
                        progress: { result in
                            committedResults.withLock { $0.append(result) }
                            let cancelRequested = (try? registry.inspect(operationID).cancellationRequestedAt) != nil
                            let authRevoked = (try? authStore.load()) != config
                            await MainActor.run {
                                processed += 1
                                self.progressText = String(localized: "Ingesting \(processed)/\(total)…")
                                if cancelRequested || authRevoked {
                                    self.activeTask?.cancel()
                                }
                            }
                        }
                    )

                    let (copiedCount, skippedCount, failedCount, copiedURLs) = await Task.detached(priority: .utility) {
                        var copied = 0
                        var skipped = 0
                        var failed = 0
                        var urls: [URL] = []
                        var ledgerEntries: [ImportLedger.Entry] = []

                        for result in results {
                            switch result.primary {
                            case .copied(let dest, _, _, _):
                                copied += 1
                                urls.append(dest)
                                if let entry = try? ImportLedger.entry(
                                    source: result.source,
                                    destination: dest,
                                    root: destRootURL,
                                    captureDate: captureDateByURL[result.source],
                                    finished: true
                                ) {
                                    ledgerEntries.append(entry)
                                }
                            case .skipped:
                                skipped += 1
                            case .failed:
                                failed += 1
                            }
                        }
                        if !ledgerEntries.isEmpty {
                            try? ImportLedger.append(ledgerEntries, root: destRootURL)
                        }
                        return (copied, skipped, failed, urls)
                    }.value

                    // Link mission context if requested
                    if let missionIDStr = opts.missionID, let missionUUID = UUID(uuidString: missionIDStr) {
                        await MissionPlanStore.shared.loadIfNeeded()
                        if let mission = MissionPlanStore.shared.mission(withID: missionUUID) {
                            for folderURL in targetFolders where FileManager.default.fileExists(atPath: folderURL.path) {
                                try? await FolderMissionContextService.shared.save(mission.makeFolderContext(), to: folderURL)
                                if let roster = mission.matchConfiguration?.makeMatchRoster(for: folderURL) {
                                    _ = try? await MatchRosterService.shared.save(roster, requestID: UUID())
                                }
                                MissionPlanStore.shared.recordIngestedFolder(folderURL, for: missionUUID)
                            }
                        }
                    }

                    // Trigger post-import automation hooks if requested
                    let autoDraftMode = ImportAutoDraftMode(rawValue: opts.autoDraftMode) ?? .off
                    if !copiedURLs.isEmpty && (autoDraftMode != .off || opts.autoFaceScan) {
                        let folders = Array(targetFolders).filter { FileManager.default.fileExists(atPath: $0.path) }
                        NotificationCenter.default.post(
                            name: .importCompleted,
                            object: nil,
                            userInfo: [
                                ImportCompletedUserInfoKey.autoDraftMode: autoDraftMode.rawValue,
                                ImportCompletedUserInfoKey.autoFaceScanAfterImport: opts.autoFaceScan,
                                ImportCompletedUserInfoKey.importedImageURLs: copiedURLs,
                                ImportCompletedUserInfoKey.importedFolders: folders,
                            ]
                        )
                    }

                    let outcome: AutomationOperationRegistry.Outcome = failedCount == 0 ? .verified : .failed
                    _ = try? registry.finish(operationID, ownerID: ownerID, outcome: outcome)
                    self.statusMessage = String(localized: "Ingest finished: \(copiedCount) copied, \(skippedCount) skipped, \(failedCount) failed (operation \(operationID.uuidString.lowercased())).")
                } catch is CancellationError {
                    // Record any files committed before Stop/cancellation so they aren't re-imported.
                    let partial = committedResults.withLock { $0 }
                    let datesSnapshot = capturedDatesByURL
                    let copiedBeforeCancel = await Task.detached(priority: .utility) {
                        var ledgerEntries: [ImportLedger.Entry] = []
                        var copied = 0
                        for result in partial {
                            if case .copied(let dest, _, _, _) = result.primary {
                                copied += 1
                                if let entry = try? ImportLedger.entry(
                                    source: result.source,
                                    destination: dest,
                                    root: destRootURL,
                                    captureDate: datesSnapshot[result.source],
                                    finished: true
                                ) {
                                    ledgerEntries.append(entry)
                                }
                            }
                        }
                        if !ledgerEntries.isEmpty {
                            try? ImportLedger.append(ledgerEntries, root: destRootURL)
                        }
                        return copied
                    }.value
                    _ = try? registry.requestCancellation(operationID)
                    _ = try? registry.acknowledgeCancellation(operationID, ownerID: ownerID, outcome: .cancelled)
                    self.statusMessage = copiedBeforeCancel == 1
                        ? String(localized: "Ingest cancelled after 1 file copied.")
                        : String(localized: "Ingest cancelled after \(copiedBeforeCancel) files copied.")
                } catch {
                    if operationStarted {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .failed)
                    } else {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .stale)
                    }
                    throw error
                }
            } catch is CancellationError {
                self.statusMessage = String(localized: "Ingest cancelled.")
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stopRunning() {
        activeTask?.cancel()
    }
}

struct AutomationIngestReviewView: View {
    @State private var model = AutomationIngestReviewModel()
    @State private var nativeInvocation = AutomationNativeInvocationController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Client Ingest requests copy files only after your explicit approval here.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Refresh Ingest Requests") { model.refresh() }
                    .disabled(model.isRunning)
                if model.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Stop", role: .destructive) { model.stopRunning() }
                }
            }
            if let progress = model.progressText {
                Text(progress).font(.caption).foregroundStyle(.secondary)
            }
            if let status = model.statusMessage {
                Text(status).font(.caption).foregroundStyle(.green)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if model.requests.isEmpty {
                Text("No retained Ingest review requests").foregroundStyle(.secondary)
            } else {
                ForEach(model.requests, id: \.requestID) { record in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Ingest — \(record.intent.newImagesToCopy) new photo(s)")
                                .font(.headline)
                            Spacer()
                            Text(record.state.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("Source: \(record.intent.options.sourcePath)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        Text("Destination: \(record.intent.options.destinationBasePath)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        Text("Filter: \(record.intent.options.fileTypeFilter) · Conflict: \(record.intent.options.conflictPolicy) · Verify: \(record.intent.options.verificationMode) · Skipped duplicates: \(record.intent.previouslyImportedCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if record.state == .awaitingReview {
                            HStack {
                                Button("Approve & Run Ingest") { model.approveAndRun(record) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.isRunning)
                                Button("Cancel", role: .destructive) { model.cancel(record) }
                                    .disabled(model.isRunning)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .onAppear { model.refresh() }
        .onDisappear { model.stopRunning() }
        .onChange(of: nativeInvocation.pendingIngestReview?.id, initial: true) { _, id in
            guard let review = nativeInvocation.pendingIngestReview, id != nil else { return }
            model.refresh()
            nativeInvocation.consumeIngestReview(review)
        }
    }
}

// MARK: - Export Review View & Model

@MainActor
@Observable
final class AutomationExportReviewModel {
    private(set) var requests: [MCPExportReviewRequestStore.Record] = []
    private(set) var isRunning = false
    private(set) var progressText: String?
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private var activeTask: Task<Void, Never>?

    func refresh() {
        do {
            let store = try MCPExportReviewRequestStore(
                storageDirectory: MCPExportReviewRequestStore.defaultStorageDirectory()
            )
            requests = try store.records().sorted { $0.createdAt > $1.createdAt }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancel(_ record: MCPExportReviewRequestStore.Record) {
        guard let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        do {
            let store = try MCPExportReviewRequestStore(
                storageDirectory: MCPExportReviewRequestStore.defaultStorageDirectory()
            )
            _ = try store.cancel(id, requestEpoch: epoch)
            statusMessage = String(localized: "Cancelled Export request \(record.requestID).")
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveAndRun(_ record: MCPExportReviewRequestStore.Record) {
        guard !isRunning,
              let id = UUID(uuidString: record.requestID),
              let epoch = UUID(uuidString: record.requestEpoch) else { return }
        isRunning = true
        errorMessage = nil
        statusMessage = nil
        progressText = String(localized: "Validating export paths and preparing renderer…")

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.progressText = nil
                self.activeTask = nil
                self.refresh()
            }
            do {
                let authStore = MCPAuthorizationStore()
                let config = try authStore.load()
                guard config.isEnabled else { throw MCPAuthorizationError.disabled }

                var sourceTargets: [(url: URL, identity: MCPFileIdentity)] = []
                for path in record.intent.canonicalPaths {
                    let target = try authStore.authorizeExistingPath(path)
                    guard !target.isDirectory else { throw MCPExportReviewRequestStore.Failure.invalidArguments }
                    sourceTargets.append((target.url, target.identity))
                }
                if let destPath = record.intent.settings.destinationPath {
                    let destTarget = try authStore.authorizeExistingPath(destPath)
                    guard destTarget.isDirectory else { throw MCPExportReviewRequestStore.Failure.invalidArguments }
                }

                let store = try MCPExportReviewRequestStore(
                    storageDirectory: MCPExportReviewRequestStore.defaultStorageDirectory()
                )
                let current = try store.inspect(id, requestEpoch: epoch)
                try store.checkFresh(current)

                let registry = try AutomationOperationRegistry(
                    storageDirectory: AutomationOperationRegistry.defaultStorageDirectory()
                )
                let ownerID = UUID()
                let operationID = UUID()
                let ownerLease = try registry.acquireOwnerLease(ownerID: ownerID)
                defer { withExtendedLifetime(ownerLease) {} }

                _ = try registry.enqueue(kind: .export, ownerID: ownerID, operationID: operationID, ownerLease: ownerLease)
                var operationStarted = false
                do {
                    _ = try store.admitAndLink(id, requestEpoch: epoch, operationID: operationID)
                    _ = try registry.start(operationID, ownerID: ownerID)
                    operationStarted = true
                    self.refresh()

                    let s = record.intent.settings
                    let sdrFormat = ExportFormatSDR(rawValue: s.sdrFormat) ?? .jpeg
                    let hdrFormat = ExportFormatHDR(rawValue: s.hdrFormat) ?? .jpegGainMap
                    let exportConfig = AdvancedExportConfiguration(
                        sdrFormat: sdrFormat,
                        sdrQuality: s.sdrQuality,
                        sdrGamut: TargetColorGamut(rawValue: s.sdrGamut) ?? .sRGB,
                        hdrFormat: hdrFormat,
                        hdrQuality: s.hdrQuality,
                        hdrGamut: TargetColorGamut(rawValue: s.hdrGamut) ?? .displayP3,
                        tiffCompression: TIFFCompression(rawValue: s.tiffCompression) ?? .lzw,
                        resolutionLimit: ExportResolutionLimit(rawValue: s.resolutionLimit) ?? .original,
                        locationMode: ExportLocationMode(rawValue: s.locationMode) ?? .formatSubfolder,
                        customSubfolderName: s.customSubfolderName
                    )
                    let collisionPolicy: EditedImageRenderer.OutputCollisionPolicy =
                        s.collisionPolicy == "replaceExisting" ? .replaceExisting : .appendNumber

                    let readService = SwiftExifReadService()
                    let writeEngine = SwiftExifWriteEngine()
                    let xmpService = XMPSidecarService()
                    let failureTracker = MetadataFailureTracker()

                    var exportedCount = 0
                    var failedCount = 0
                    var cancelledByRequest = false

                    for (index, item) in sourceTargets.enumerated() {
                        if Task.isCancelled { break }
                        if (try? registry.inspect(operationID).cancellationRequestedAt) != nil {
                            cancelledByRequest = true
                            break
                        }
                        guard (try? authStore.load()) == config else {
                            throw MCPAuthorizationError.rootChanged
                        }
                        self.progressText = String(localized: "Exporting \(index + 1)/\(sourceTargets.count): \(item.url.lastPathComponent)")
                        do {
                            // Re-verify path containment and file identity under a photo reservation
                            // so post-approval symlink/file swaps or concurrent edits cannot race export.
                            let liveTarget = try authStore.authorizeExistingPath(item.url.path)
                            guard !liveTarget.isDirectory, liveTarget.identity == item.identity else {
                                failedCount += 1
                                continue
                            }
                            let url = liveTarget.url
                            let reservation = try MCPProcessReservation.acquirePhoto(url)
                            defer { reservation.release() }
                            let embedded = try? await readService.readFullMetadata(url: url).cameraRaw
                            let isPairedJPEG = !SupportedImageFormats.isRaw(url: url)
                                && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: url, requiringFreshListing: true)
                            let sidecar = isPairedJPEG ? nil : xmpService.loadDevelopSettings(for: url)
                            let cameraRaw = ExportCameraRawSourcePolicy.persisted(
                                imageURL: url,
                                sidecar: sidecar,
                                embedded: embedded
                            )
                            let isHDR = cameraRaw?.hdrEditMode == 1
                            let outputFolder = MCPExportPlanning.resolveOutputFolder(
                                sourceURL: url,
                                isHDR: isHDR,
                                settings: s,
                                sdrFormat: sdrFormat,
                                hdrFormat: hdrFormat
                            )
                            let safeOutputFolder = try authStore.authorizeOutputDirectoryPath(outputFolder.path)
                            _ = try await ExportDirectoryService.shared.ensureDirectory(at: safeOutputFolder)
                            _ = try await EditExportPipeline.renderItem(
                                sourceURL: url,
                                cameraRaw: cameraRaw,
                                kind: .format,
                                outputFolder: safeOutputFolder,
                                folderURL: url.deletingLastPathComponent(),
                                writeEngine: writeEngine,
                                failureTracker: failureTracker,
                                configuration: exportConfig,
                                collisionPolicy: collisionPolicy
                            )
                            exportedCount += 1
                        } catch {
                            failedCount += 1
                        }
                    }

                    if Task.isCancelled || cancelledByRequest {
                        _ = try? registry.requestCancellation(operationID)
                        _ = try? registry.acknowledgeCancellation(operationID, ownerID: ownerID, outcome: .cancelled)
                        self.statusMessage = exportedCount == 1
                            ? String(localized: "Export cancelled after 1 photo.")
                            : String(localized: "Export cancelled after \(exportedCount) photos.")
                    } else {
                        let outcome: AutomationOperationRegistry.Outcome = failedCount == 0 ? .verified : .failed
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: outcome)
                        self.statusMessage = String(localized: "Export finished: \(exportedCount) exported, \(failedCount) failed (operation \(operationID.uuidString.lowercased())).")
                    }
                } catch is CancellationError {
                    _ = try? registry.requestCancellation(operationID)
                    _ = try? registry.acknowledgeCancellation(operationID, ownerID: ownerID, outcome: .cancelled)
                    self.statusMessage = String(localized: "Export cancelled.")
                } catch {
                    if operationStarted {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .failed)
                    } else {
                        _ = try? registry.finish(operationID, ownerID: ownerID, outcome: .stale)
                    }
                    throw error
                }
            } catch is CancellationError {
                self.statusMessage = String(localized: "Export cancelled.")
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func stopRunning() {
        activeTask?.cancel()
    }
}

struct AutomationExportReviewView: View {
    @State private var model = AutomationExportReviewModel()
    @State private var nativeInvocation = AutomationNativeInvocationController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Client Export requests render and write image files only after your explicit approval here.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Refresh Export Requests") { model.refresh() }
                    .disabled(model.isRunning)
                if model.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Stop", role: .destructive) { model.stopRunning() }
                }
            }
            if let progress = model.progressText {
                Text(progress).font(.caption).foregroundStyle(.secondary)
            }
            if let status = model.statusMessage {
                Text(status).font(.caption).foregroundStyle(.green)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if model.requests.isEmpty {
                Text("No retained Export review requests").foregroundStyle(.secondary)
            } else {
                ForEach(model.requests, id: \.requestID) { record in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Export — \(record.intent.canonicalPaths.count) photo(s) (\(record.intent.hdrCount) HDR)")
                                .font(.headline)
                            Spacer()
                            Text(record.state.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("SDR: \(record.intent.settings.sdrFormat) (\(record.intent.settings.sdrGamut)) · HDR: \(record.intent.settings.hdrFormat) · Limit: \(record.intent.settings.resolutionLimit) · Location: \(record.intent.settings.locationMode)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let dest = record.intent.settings.destinationPath {
                            Text("Destination: \(dest)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                        if record.intent.existingCollisionCount > 0 {
                            Text("Existing collisions: \(record.intent.existingCollisionCount) (\(record.intent.settings.collisionPolicy))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if record.state == .awaitingReview {
                            HStack {
                                Button("Approve & Run Export") { model.approveAndRun(record) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.isRunning)
                                Button("Cancel", role: .destructive) { model.cancel(record) }
                                    .disabled(model.isRunning)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .onAppear { model.refresh() }
        .onDisappear { model.stopRunning() }
        .onChange(of: nativeInvocation.pendingExportReview?.id, initial: true) { _, id in
            guard let review = nativeInvocation.pendingExportReview, id != nil else { return }
            model.refresh()
            nativeInvocation.consumeExportReview(review)
        }
    }
}
