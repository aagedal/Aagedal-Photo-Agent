import Foundation
import os

private let cloudSyncLog = Logger(subsystem: "com.aagedal.photo-agent", category: "ICloudSyncCoordinator")

nonisolated enum KnownPeopleCropSyncConsentContext {
    @TaskLocal static var confirmedForThisReconcile = false
}

/// Every user-facing data category controlled by the master iCloud switch.
/// Keeping the master implementation driven by `allCases` prevents newly-added
/// categories from being omitted from either its displayed state or its action.
nonisolated enum ICloudSyncCategory: CaseIterable, Sendable {
    case preferences
    case keywordLists
    case templates
    case knownPeople
    case teams
    case watermarks
    case events
}

extension Notification.Name {
    /// Posted after a Templates route is durably reconciled and its preference is committed.
    static let templatesStorageDidChange = Notification.Name("templatesStorageDidChange")
}

/// Cached UI state for the app's iCloud ubiquity-container availability. `checking` and
/// `unknown` are intentionally distinct so Settings never presents a transient failed state
/// while the serialized probe is still resolving a potentially slow container.
nonisolated enum ICloudAvailabilityState: Equatable, Sendable {
    case unknown
    case checking
    case available
    case unavailable
}

/// Immutable cancellation-aware evidence returned by one availability probe.
nonisolated enum ICloudAvailabilityProbeResult: Equatable, Sendable {
    case available
    case unavailable
    case cancelledBeforeResolution
    case cancelledAfterResolution(wasAvailable: Bool)
}

nonisolated protocol ICloudAvailabilityProbing: Sendable {
    func probe() async -> ICloudAvailabilityProbeResult
}

@MainActor
protocol PreferencesSyncControlling: AnyObject {
    var isEnabled: Bool { get }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool
}

extension PreferencesSyncService: PreferencesSyncControlling {}

/// Resolves the ubiquity container on a serialized actor rather than from SwiftUI body
/// evaluation or a MainActor command handler. The Foundation call is non-preemptible, so
/// cancellation is sampled on both sides and its completed observation remains explicit.
actor ICloudAvailabilityProbeService: ICloudAvailabilityProbing {
    static let shared = ICloudAvailabilityProbeService()

    // Ubiquity provisioning and coordinated copies may block indefinitely. Keep the original
    // task on a retained Dispatch executor so cancellation and task-local context are preserved
    // without occupying Swift's cooperative pool. Each service retains its existing ordering.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let resolveAvailability: @Sendable () -> Bool
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "ICloudAvailability"
    )

    init(resolveAvailability: @escaping @Sendable () -> Bool = {
        FileManager.default.url(
            forUbiquityContainerIdentifier: AppPaths.iCloudContainerID
        ) != nil
    }, filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.icloud.availability", qos: .utility
    )) {
        self.resolveAvailability = resolveAvailability
        self.filesystemQueue = filesystemQueue
    }

    func probe() async -> ICloudAvailabilityProbeResult {
        let interval = signposter.beginInterval(
            "Probe",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval("Probe", interval, "result=cancelled stage=before-resolution")
            return .cancelledBeforeResolution
        }

        let available = resolveAvailability()
        guard !Task.isCancelled else {
            signposter.endInterval("Probe", interval, "result=cancelled stage=after-resolution")
            return .cancelledAfterResolution(wasAvailable: available)
        }

        signposter.endInterval("Probe", interval, "result=\(available ? "available" : "unavailable")")
        return available ? .available : .unavailable
    }
}

nonisolated struct KeywordListsRoutingCommit: Equatable, Sendable {
    let requestID: UUID
    let enabled: Bool
    let sourceURL: URL
    let destinationURL: URL
    let performedMerge: Bool
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum KeywordListsRoutingResult: Equatable, Sendable {
    case committed(KeywordListsRoutingCommit)
    case unavailable(requestID: UUID, enabled: Bool)
    case cancelledBeforeResolution(requestID: UUID, enabled: Bool)
    case cancelledBeforeCommit(requestID: UUID, enabled: Bool)
}

/// Stable roots used by one Known People iCloud reconciliation. The destination is the active
/// store only after the merge and preference commit both succeed.
nonisolated struct KnownPeopleICloudRoutingCommit: Equatable, Sendable {
    let requestID: UUID
    let enabled: Bool
    let localRootURL: URL
    let cloudRootURL: URL
    let sourceURL: URL
    let destinationURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum KnownPeopleICloudRoutingResult: Equatable, Sendable {
    case committed(KnownPeopleICloudRoutingCommit)
    case unavailable(requestID: UUID, enabled: Bool)
    case cancelledBeforeResolution(requestID: UUID, enabled: Bool)
    case cancelledBeforeCommit(requestID: UUID, enabled: Bool)
}

nonisolated struct KnownPeopleStorageSnapshot: Equatable, Sendable {
    let url: URL
    let syncEnabled: Bool
}

nonisolated enum KnownPeopleCloudEnableRequirement: Equatable, Sendable {
    case ready
    case explicitLocalReplacement
    case unsafeLocalState
}

/// Immutable evidence for a Teams or Watermark library route change. These libraries share
/// the same preserve-newer directory policy even though their in-memory stores remain distinct.
nonisolated struct LibraryICloudRoutingCommit: Equatable, Sendable {
    let requestID: UUID
    let enabled: Bool
    let localRootURL: URL
    let cloudRootURL: URL
    let sourceURL: URL
    let destinationURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum LibraryICloudRoutingResult: Equatable, Sendable {
    case committed(LibraryICloudRoutingCommit)
    case unavailable(requestID: UUID, enabled: Bool)
    case cancelledBeforeResolution(requestID: UUID, enabled: Bool)
    case cancelledBeforeCommit(requestID: UUID, enabled: Bool)
}

/// Stable path evidence for a Templates route change. The security-scoped local root is retained
/// only inside the routing actor and is never allowed to escape in this public commit value.
nonisolated struct TemplateICloudRoutingCommit: Equatable, Sendable {
    let requestID: UUID
    let enabled: Bool
    let localRootURL: URL
    let cloudRootURL: URL
    let sourceURL: URL
    let destinationURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum TemplateICloudRoutingResult: Equatable, Sendable {
    case committed(TemplateICloudRoutingCommit)
    case unavailable(requestID: UUID, enabled: Bool)
    case cancelledBeforeResolution(requestID: UUID, enabled: Bool)
    case cancelledBeforeCommit(requestID: UUID, enabled: Bool)
}

nonisolated struct TemplateICloudLocalRoot: Sendable {
    let url: URL
    let release: @Sendable () -> Void
}

nonisolated struct TemplateICloudRoutingFileAccess: Sendable {
    let localRoot: @Sendable () -> TemplateICloudLocalRoot
    let cloudRootURL: @Sendable () -> URL?
    let merge: @Sendable (URL, URL) throws -> Void

    static let system = TemplateICloudRoutingFileAccess(
        localRoot: {
            let resolved = AppPaths.localTemplatesDirectory()
            return TemplateICloudLocalRoot(url: resolved.url, release: resolved.release)
        },
        cloudRootURL: { AppPaths.iCloudTemplatesURL },
        merge: TemplateTombstone.mergeCopyHonoringDeletions
    )
}

nonisolated protocol TemplateICloudRouting: Sendable {
    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> TemplateICloudRoutingResult
}

/// Serializes bookmark resolution, security-scope access, iCloud-container resolution, and the
/// recursive Templates merge away from MainActor. The local security scope remains balanced for
/// every result, including errors and cancellation before or after the non-preemptible merge.
actor TemplateICloudRoutingService: TemplateICloudRouting {
    static let shared = TemplateICloudRoutingService()

    // Ubiquity provisioning and coordinated copies may block indefinitely. Keep the original
    // task on a retained Dispatch executor so cancellation and task-local context are preserved
    // without occupying Swift's cooperative pool. Each service retains its existing ordering.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: TemplateICloudRoutingFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "TemplateICloudRouting"
    )

    init(access: TemplateICloudRoutingFileAccess = .system, filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.icloud.templates", qos: .utility
    )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> TemplateICloudRoutingResult {
        let interval = signposter.beginInterval(
            "Reconcile",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-resolution")
            return .cancelledBeforeResolution(requestID: requestID, enabled: enabled)
        }

        let local = access.localRoot()
        defer { local.release() }
        let resolvedCloud = access.cloudRootURL()
        if enabled, resolvedCloud == nil {
            signposter.endInterval("Reconcile", interval, "result=unavailable")
            return .unavailable(requestID: requestID, enabled: enabled)
        }
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-commit")
            return .cancelledBeforeCommit(requestID: requestID, enabled: enabled)
        }
        guard let cloud = resolvedCloud else {
            let commit = TemplateICloudRoutingCommit(
                requestID: requestID,
                enabled: false,
                localRootURL: local.url,
                cloudRootURL: local.url,
                sourceURL: local.url,
                destinationURL: local.url,
                cancellationRequestedAfterCommit: false
            )
            signposter.endInterval("Reconcile", interval, "result=committed cancelled=false")
            return .committed(commit)
        }

        let source = enabled ? local.url : cloud
        let destination = enabled ? cloud : local.url
        do {
            try access.merge(source, destination)
        } catch {
            signposter.endInterval("Reconcile", interval, "result=failed")
            throw error
        }
        let commit = TemplateICloudRoutingCommit(
            requestID: requestID,
            enabled: enabled,
            localRootURL: local.url,
            cloudRootURL: cloud,
            sourceURL: source,
            destinationURL: destination,
            cancellationRequestedAfterCommit: Task.isCancelled
        )
        signposter.endInterval(
            "Reconcile",
            interval,
            "result=committed cancelled=\(commit.cancellationRequestedAfterCommit)"
        )
        return .committed(commit)
    }
}

nonisolated struct LibraryICloudRoutingFileAccess: Sendable {
    let localRootURL: @Sendable () -> URL
    let cloudRootURL: @Sendable () -> URL?
    let ensureDirectory: @Sendable (URL) throws -> Void
    let merge: @Sendable (URL, URL) throws -> Void

    static let teams = LibraryICloudRoutingFileAccess(
        localRootURL: { RosterStore.localTeamsDirectory },
        cloudRootURL: { AppPaths.iCloudTeamsURL },
        ensureDirectory: CloudCoordinatedIO.ensureDirectory,
        merge: CloudCoordinatedIO.mergeCopyPreservingNewer
    )

    static let watermarks = LibraryICloudRoutingFileAccess(
        localRootURL: { WatermarkStore.localWatermarksDirectory },
        cloudRootURL: { AppPaths.iCloudWatermarksURL },
        ensureDirectory: CloudCoordinatedIO.ensureDirectory,
        merge: CloudCoordinatedIO.mergeCopyPreservingNewer
    )

    static let events = LibraryICloudRoutingFileAccess(
        localRootURL: { EventStore.localEventsDirectory },
        cloudRootURL: { AppPaths.iCloudEventsURL },
        ensureDirectory: CloudCoordinatedIO.ensureDirectory,
        merge: CloudCoordinatedIO.mergeCopyPreservingNewer
    )
}

nonisolated protocol LibraryICloudRouting: Sendable {
    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> LibraryICloudRoutingResult

    func cloudRootURL(ensuringDirectory: Bool) async -> URL?

    func storageURL(syncEnabled: Bool) async -> URL
}

/// Serializes iCloud-container resolution and recursive library reconciliation away from
/// MainActor. A Foundation merge is deliberately allowed to finish after cancellation so its
/// result can report the durable destination instead of leaving the UI to guess disk state.
actor LibraryICloudRoutingService: LibraryICloudRouting {
    static let teams = LibraryICloudRoutingService(access: .teams)
    static let watermarks = LibraryICloudRoutingService(access: .watermarks)
    static let events = LibraryICloudRoutingService(access: .events)

    // Ubiquity provisioning and coordinated copies may block indefinitely. Keep the original
    // task on a retained Dispatch executor so cancellation and task-local context are preserved
    // without occupying Swift's cooperative pool. Each service retains its existing ordering.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: LibraryICloudRoutingFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "LibraryICloudRouting"
    )

    init(access: LibraryICloudRoutingFileAccess, filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.icloud.libraries", qos: .utility
    )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> LibraryICloudRoutingResult {
        let interval = signposter.beginInterval(
            "Reconcile",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-resolution")
            return .cancelledBeforeResolution(requestID: requestID, enabled: enabled)
        }

        let local = access.localRootURL()
        let resolvedCloud = access.cloudRootURL()
        if enabled, resolvedCloud == nil {
            signposter.endInterval("Reconcile", interval, "result=unavailable")
            return .unavailable(requestID: requestID, enabled: enabled)
        }
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-commit")
            return .cancelledBeforeCommit(requestID: requestID, enabled: enabled)
        }
        guard let cloud = resolvedCloud else {
            let commit = LibraryICloudRoutingCommit(
                requestID: requestID,
                enabled: false,
                localRootURL: local,
                cloudRootURL: local,
                sourceURL: local,
                destinationURL: local,
                cancellationRequestedAfterCommit: false
            )
            signposter.endInterval("Reconcile", interval, "result=committed cancelled=false")
            return .committed(commit)
        }

        let source = enabled ? local : cloud
        let destination = enabled ? cloud : local
        try access.merge(source, destination)
        let commit = LibraryICloudRoutingCommit(
            requestID: requestID,
            enabled: enabled,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: source,
            destinationURL: destination,
            cancellationRequestedAfterCommit: Task.isCancelled
        )
        signposter.endInterval(
            "Reconcile",
            interval,
            "result=committed cancelled=\(commit.cancellationRequestedAfterCommit)"
        )
        return .committed(commit)
    }

    func cloudRootURL(ensuringDirectory: Bool) async -> URL? {
        guard let cloud = access.cloudRootURL() else { return nil }
        if ensuringDirectory {
            try? access.ensureDirectory(cloud)
        }
        return cloud
    }

    func storageURL(syncEnabled: Bool) async -> URL {
        let local = access.localRootURL()
        guard syncEnabled else { return local }
        return access.cloudRootURL() ?? local
    }
}

nonisolated struct KnownPeopleICloudRoutingFileAccess: Sendable {
    let localRootURL: @Sendable () -> URL
    let cloudRootURL: @Sendable () -> URL?
    let ensureDirectory: @Sendable (URL) throws -> Void
    let merge: @Sendable (URL, URL) throws -> Void

    static let system = KnownPeopleICloudRoutingFileAccess(
        localRootURL: { KnownPeopleService.localKnownPeopleDirectory },
        cloudRootURL: { AppPaths.iCloudKnownPeopleURL },
        ensureDirectory: CloudCoordinatedIO.ensureDirectory,
        merge: CloudCoordinatedIO.mergeCopyPreservingNewer
    )
}

nonisolated protocol KnownPeopleICloudRouting: Sendable {
    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> KnownPeopleICloudRoutingResult

    func storageURL(syncEnabled: Bool) async -> URL

    func cloudRootURL(ensuringDirectory: Bool) async -> URL?
}

/// Serializes ubiquity-container resolution and the complete recursive merge away from MainActor.
/// Coordinated file copying is synchronous and intentionally non-preemptible once entered, so
/// cancellation is sampled on both sides and a completed merge returns durable evidence.
actor KnownPeopleICloudRoutingService: KnownPeopleICloudRouting {
    static let shared = KnownPeopleICloudRoutingService()

    // Ubiquity provisioning and coordinated copies may block indefinitely. Keep the original
    // task on a retained Dispatch executor so cancellation and task-local context are preserved
    // without occupying Swift's cooperative pool. Each service retains its existing ordering.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: KnownPeopleICloudRoutingFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "KnownPeopleICloudRouting"
    )

    init(access: KnownPeopleICloudRoutingFileAccess = .system, filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.icloud.known-people", qos: .utility
    )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func reconcile(
        enabled: Bool,
        requestID: UUID
    ) async throws -> KnownPeopleICloudRoutingResult {
        let interval = signposter.beginInterval(
            "Reconcile",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-resolution")
            return .cancelledBeforeResolution(requestID: requestID, enabled: enabled)
        }

        let local = access.localRootURL()
        let resolvedCloud = access.cloudRootURL()
        if enabled, resolvedCloud == nil {
            signposter.endInterval("Reconcile", interval, "result=unavailable")
            return .unavailable(requestID: requestID, enabled: enabled)
        }
        guard !Task.isCancelled else {
            signposter.endInterval("Reconcile", interval, "result=cancelled stage=before-commit")
            return .cancelledBeforeCommit(requestID: requestID, enabled: enabled)
        }
        guard let cloud = resolvedCloud else {
            let commit = KnownPeopleICloudRoutingCommit(
                requestID: requestID,
                enabled: false,
                localRootURL: local,
                cloudRootURL: local,
                sourceURL: local,
                destinationURL: local,
                cancellationRequestedAfterCommit: false
            )
            signposter.endInterval("Reconcile", interval, "result=committed cancelled=false")
            return .committed(commit)
        }

        let activeCloud = try await KnownPeopleCloudGenerationPublisher.shared
            .resolveActiveGeneration(in: cloud) ?? cloud
        let source = enabled ? local : activeCloud
        let destination = enabled ? activeCloud : local
        try access.merge(source, destination)
        if AppDefaults.store.bool(forKey: UserDefaultsKeys.knownPeopleRetainUpgradeSources),
           !enabled || KnownPeoplePrivacyLifecycle.hasConfirmedICloudTransfer()
              || KnownPeopleCropSyncConsentContext.confirmedForThisReconcile {
            let sourceCrops = KnownPeopleUpgradeSourceStore.directory(for: source)
            if FileManager.default.fileExists(atPath: sourceCrops.path) {
                try access.merge(sourceCrops, KnownPeopleUpgradeSourceStore.directory(for: destination))
            }
        }
        let commit = KnownPeopleICloudRoutingCommit(
            requestID: requestID,
            enabled: enabled,
            localRootURL: local,
            cloudRootURL: cloud,
            sourceURL: source,
            destinationURL: destination,
            cancellationRequestedAfterCommit: Task.isCancelled
        )
        signposter.endInterval(
            "Reconcile",
            interval,
            "result=committed cancelled=\(commit.cancellationRequestedAfterCommit)"
        )
        return .committed(commit)
    }

    func storageURL(syncEnabled: Bool) async -> URL {
        let local = access.localRootURL()
        guard syncEnabled else { return local }
        guard let cloud = access.cloudRootURL() else { return local }
        do {
            return try await KnownPeopleCloudGenerationPublisher.shared
                .resolveActiveGeneration(in: cloud) ?? cloud
        } catch {
            // A present but unresolvable pointer (damaged, or synced before its generation
            // finished downloading) must not reactivate the legacy root records a replacement
            // retired; KnownPeopleCloudCoordinator refuses them too. Keep using the generation
            // this Mac last resolved, else the local library that a replacement published.
            if let id = AppDefaults.store.string(forKey: UserDefaultsKeys.knownPeopleICloudGenerationID),
               UUID(uuidString: id) != nil {
                let cached = cloud
                    .appendingPathComponent(KnownPeopleCloudGenerationPointer.generationsDirectory, isDirectory: true)
                    .appendingPathComponent(id, isDirectory: true)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: cached.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    return cached
                }
            }
            return local
        }
    }

    func cloudRootURL(ensuringDirectory: Bool) async -> URL? {
        guard let cloud = access.cloudRootURL() else { return nil }
        if ensuringDirectory {
            try? access.ensureDirectory(cloud)
        }
        return cloud
    }
}

nonisolated struct KeywordListsRoutingFileAccess: Sendable {
    let localRootURL: @Sendable () -> URL
    let cloudRootURL: @Sendable () -> URL?
    let merge: @Sendable (URL, URL) throws -> Void

    static let system = KeywordListsRoutingFileAccess(
        localRootURL: {
            AppPaths.applicationSupport.appendingPathComponent("Lists", isDirectory: true)
        },
        cloudRootURL: {
            FileManager.default
                .url(forUbiquityContainerIdentifier: KeywordListsStore.iCloudContainerID)?
                .appendingPathComponent("Documents/Lists", isDirectory: true)
        },
        merge: { source, destination in
            try KeywordListsStore.reconcileTree(from: source, to: destination)
        }
    )
}

/// Resolves iCloud/local roots and reconciles the selected route away from MainActor. Each merge
/// is serialized, and cancellation is sampled before resolution and before the non-preemptible
/// coordinated tree commit. A completed merge returns durable evidence even if the caller was
/// cancelled while Foundation was inside the filesystem operation.
@KeywordListsFilesystemActor
final class KeywordListsRoutingService {
    nonisolated static let shared = KeywordListsRoutingService()

    private let access: KeywordListsRoutingFileAccess
    private let ensureDirectory: @Sendable (URL) throws -> Void

    nonisolated init(
        access: KeywordListsRoutingFileAccess = .system,
        ensureDirectory: @escaping @Sendable (URL) throws -> Void = CloudCoordinatedIO.ensureDirectory
    ) {
        self.access = access
        self.ensureDirectory = ensureDirectory
    }

    /// Uses the routing executor so monitoring setup cannot overlap a route merge.
    /// Cancellation prevents publication; a directory creation already entered may finish.
    func prepareMonitoringRoot() throws -> URL? {
        try Task.checkCancellation()
        guard let root = access.cloudRootURL() else { return nil }
        try Task.checkCancellation()
        try ensureDirectory(root)
        try Task.checkCancellation()
        return root
    }

    func reconcile(enabled: Bool, requestID: UUID) throws -> KeywordListsRoutingResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeResolution(requestID: requestID, enabled: enabled)
        }

        let local = access.localRootURL()
        let resolvedCloud = access.cloudRootURL()
        if enabled, resolvedCloud == nil {
            return .unavailable(requestID: requestID, enabled: enabled)
        }
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID, enabled: enabled)
        }

        // Turning sync off must remain possible while iCloud is unavailable. In that case there
        // are no reachable cloud bytes to reconcile, and the caller can safely install the local
        // route without a filesystem commit.
        guard let cloud = resolvedCloud else {
            return .committed(KeywordListsRoutingCommit(
                requestID: requestID,
                enabled: false,
                sourceURL: local,
                destinationURL: local,
                performedMerge: false,
                cancellationRequestedAfterCommit: false
            ))
        }

        let source = enabled ? local : cloud
        let destination = enabled ? cloud : local
        try access.merge(source, destination)
        return .committed(KeywordListsRoutingCommit(
            requestID: requestID,
            enabled: enabled,
            sourceURL: source,
            destinationURL: destination,
            performedMerge: true,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }
}

/// Single entry point the Sync settings UI binds to. Owns the per-category
/// iCloud opt-in toggles and the data movement they imply:
///
/// - **Preferences** → delegates to `PreferencesSyncService` (key-value store).
/// - **Keyword lists** → reconciles roots through `KeywordListsRoutingService`, then publishes
///   the selected route through `KeywordListsStore`.
/// - **Templates** / **Known People** / **Teams** / **Watermarks** → flips a
///   flag and copies the backing directory between the local Application
///   Support folder and the iCloud ubiquity container.
@MainActor
@Observable
final class ICloudSyncCoordinator {
    static let shared = ICloudSyncCoordinator()

    nonisolated static let masterCategories = ICloudSyncCategory.allCases

    /// Bumped after any toggle so SwiftUI re-reads the derived `*Enabled` values.
    private(set) var version = 0

    /// Last failure reason for the most recent toggle, surfaced in the UI.
    private(set) var lastError: String?

    /// MainActor-owned cache populated only by `ICloudAvailabilityProbeService` results.
    private(set) var iCloudAvailability: ICloudAvailabilityState = .unknown

    private var pendingPreferencesEnabled: Bool?
    @ObservationIgnored private let availabilityProbe: any ICloudAvailabilityProbing
    @ObservationIgnored private let preferencesSync: any PreferencesSyncControlling
    @ObservationIgnored private var availabilityTask: Task<Void, Never>?
    @ObservationIgnored private var availabilityRequestID: UUID?
    private var pendingKeywordListsEnabled: Bool?
    @ObservationIgnored private var keywordListsRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var keywordListsRoutingRequestID: UUID?
    private var pendingTemplatesEnabled: Bool?
    @ObservationIgnored private let templatesRouting: any TemplateICloudRouting
    @ObservationIgnored private var templatesRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var templatesRoutingRequestID: UUID?
    private var pendingKnownPeopleEnabled: Bool?
    @ObservationIgnored private let knownPeopleRouting: any KnownPeopleICloudRouting
    @ObservationIgnored private let knownPeopleRouteMutationGate: KnownPeopleRouteMutationGate
    @ObservationIgnored private let knownPeopleLocalStateRequiresReconciliation: @Sendable () throws -> Bool
    @ObservationIgnored private var knownPeopleRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var knownPeopleRoutingRequestID: UUID?
    private var pendingTeamsEnabled: Bool?
    @ObservationIgnored private let teamsRouting: any LibraryICloudRouting
    @ObservationIgnored private var teamsRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var teamsRoutingRequestID: UUID?
    private var pendingWatermarksEnabled: Bool?
    @ObservationIgnored private let watermarksRouting: any LibraryICloudRouting
    @ObservationIgnored private var watermarksRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var watermarksRoutingRequestID: UUID?
    private var pendingEventsEnabled: Bool?
    @ObservationIgnored private let eventsRouting: any LibraryICloudRouting
    @ObservationIgnored private var eventsRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var eventsRoutingRequestID: UUID?

    init(
        availabilityProbe: any ICloudAvailabilityProbing = ICloudAvailabilityProbeService.shared,
        preferencesSync: any PreferencesSyncControlling = PreferencesSyncService.shared,
        templatesRouting: any TemplateICloudRouting = TemplateICloudRoutingService.shared,
        knownPeopleRouting: any KnownPeopleICloudRouting = KnownPeopleICloudRoutingService.shared,
        knownPeopleRouteMutationGate: KnownPeopleRouteMutationGate = .shared,
        knownPeopleLocalStateRequiresReconciliation: @escaping @Sendable () throws -> Bool = {
            try KnownPeopleManagedStoreState.requiresCloudReconciliation(
                at: KnownPeopleService.localKnownPeopleDirectory
            )
        },
        teamsRouting: any LibraryICloudRouting = LibraryICloudRoutingService.teams,
        watermarksRouting: any LibraryICloudRouting = LibraryICloudRoutingService.watermarks,
        eventsRouting: any LibraryICloudRouting = LibraryICloudRoutingService.events
    ) {
        self.availabilityProbe = availabilityProbe
        self.preferencesSync = preferencesSync
        self.templatesRouting = templatesRouting
        self.knownPeopleRouting = knownPeopleRouting
        self.knownPeopleRouteMutationGate = knownPeopleRouteMutationGate
        self.knownPeopleLocalStateRequiresReconciliation = knownPeopleLocalStateRequiresReconciliation
        self.teamsRouting = teamsRouting
        self.watermarksRouting = watermarksRouting
        self.eventsRouting = eventsRouting
    }

    deinit {
        availabilityTask?.cancel()
        keywordListsRoutingTask?.cancel()
        templatesRoutingTask?.cancel()
        knownPeopleRoutingTask?.cancel()
        teamsRoutingTask?.cancel()
        watermarksRoutingTask?.cancel()
        eventsRoutingTask?.cancel()
    }

    /// Whether iCloud Drive is reachable for this app right now.
    var iCloudAvailable: Bool {
        iCloudAvailability == .available
    }

    /// Refreshes the cached availability shown by Settings. Repeated refreshes replace older
    /// work, and only the latest request may publish into the observable coordinator.
    func refreshICloudAvailability() {
        requestICloudAvailability(for: .refresh)
    }

    // MARK: - All categories

    /// True only when every category is currently syncing. The master toggle in
    /// Settings binds to this; a mixed state reads as off so flipping it on
    /// brings everything up.
    var allEnabled: Bool {
        _ = version
        return Self.masterCategories.allSatisfy { isEnabled($0) }
    }

    /// Enables or disables every category at once. Each per-category setter still
    /// runs its own data movement and availability check, and any failure remains
    /// surfaced in `lastError` after all categories have been attempted.
    func setAllEnabled(_ on: Bool, confirmedKnownPeopleFirstEnable: Bool = false,
                       replacingKnownPeopleCloud: Bool = false) {
        var firstError: String?
        for category in Self.masterCategories {
            if category == .knownPeople, on, replacingKnownPeopleCloud {
                replaceKnownPeopleCloudWithLocalAndEnable(
                    confirmedFirstEnable: confirmedKnownPeopleFirstEnable
                )
            } else {
                setEnabled(
                    on,
                    for: category,
                    confirmedKnownPeopleFirstEnable: confirmedKnownPeopleFirstEnable
                )
            }
            if firstError == nil { firstError = lastError }
        }
        // Each category setter clears its predecessor's error. Preserve the
        // first failure so a partially-applied master toggle remains visible.
        lastError = firstError
    }

    // MARK: - Preferences (key-value store)

    var preferencesEnabled: Bool {
        _ = version
        return pendingPreferencesEnabled ?? preferencesSync.isEnabled
    }

    func setPreferencesEnabled(_ on: Bool) {
        availabilityTask?.cancel()
        availabilityTask = nil
        availabilityRequestID = nil
        pendingPreferencesEnabled = nil
        lastError = nil
        guard on else {
            preferencesSync.setEnabled(false)
            iCloudAvailability = .unknown
            bump()
            refreshICloudAvailability()
            return
        }
        requestICloudAvailability(for: .enablePreferences)
    }

    // MARK: - Keyword lists

    var keywordListsEnabled: Bool {
        _ = version
        return pendingKeywordListsEnabled ?? KeywordListsStore.shared.iCloudEnabled
    }

    func setKeywordListsEnabled(_ on: Bool) {
        keywordListsRoutingTask?.cancel()
        let requestID = UUID()
        keywordListsRoutingRequestID = requestID
        pendingKeywordListsEnabled = on
        lastError = nil
        bump()
        keywordListsRoutingTask = Task { [weak self] in
            do {
                let result = try await KeywordListsRoutingService.shared.reconcile(
                    enabled: on,
                    requestID: requestID
                )
                guard let self, keywordListsRoutingRequestID == requestID else { return }
                keywordListsRoutingTask = nil
                keywordListsRoutingRequestID = nil
                pendingKeywordListsEnabled = nil
                switch result {
                case .committed(let commit):
                    guard KeywordListsStore.shared.applyICloudRoutingPreference(on, resolvedRoot: commit.destinationURL) else {
                        lastError = String(localized: "Could not update keyword-list routing while another operation owns its settings. Retry after it finishes.")
                        bump()
                        return
                    }
                    if on {
                        KeywordListsCloudCoordinator.shared.refresh(resolvedRoot: commit.destinationURL)
                    } else {
                        KeywordListsCloudCoordinator.shared.refresh()
                    }
                case .unavailable:
                    lastError = Self.unavailableMessage
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard let self, keywordListsRoutingRequestID == requestID else { return }
                keywordListsRoutingTask = nil
                keywordListsRoutingRequestID = nil
                pendingKeywordListsEnabled = nil
                lastError = String(localized: "Could not reconcile keyword lists with iCloud Drive: \(error.localizedDescription)")
                bump()
            }
        }
    }

    // MARK: - Templates

    var templatesEnabled: Bool {
        _ = version
        return pendingTemplatesEnabled
            ?? AppDefaults.store.bool(forKey: UserDefaultsKeys.templatesICloudEnabled)
    }

    func setTemplatesEnabled(_ on: Bool) {
        templatesRoutingTask?.cancel()
        let requestID = UUID()
        templatesRoutingRequestID = requestID
        pendingTemplatesEnabled = on
        lastError = nil
        bump()
        templatesRoutingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await templatesRouting.reconcile(
                    enabled: on,
                    requestID: requestID
                )
                guard templatesRoutingRequestID == requestID else { return }
                templatesRoutingTask = nil
                templatesRoutingRequestID = nil
                pendingTemplatesEnabled = nil
                switch result {
                case .committed:
                    AppDefaults.store.set(on, forKey: UserDefaultsKeys.templatesICloudEnabled)
                    NotificationCenter.default.post(name: .templatesStorageDidChange, object: nil)
                case .unavailable:
                    lastError = Self.unavailableMessage
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard templatesRoutingRequestID == requestID else { return }
                templatesRoutingTask = nil
                templatesRoutingRequestID = nil
                pendingTemplatesEnabled = nil
                lastError = String(localized: "Could not reconcile templates with iCloud Drive: \(error.localizedDescription)")
                bump()
            }
        }
    }

    // MARK: - Known People

    var knownPeopleEnabled: Bool {
        _ = version
        return pendingKnownPeopleEnabled
            ?? AppDefaults.store.bool(forKey: UserDefaultsKeys.knownPeopleICloudEnabled)
    }

    var isKnownPeopleRouting: Bool {
        _ = version
        return knownPeopleRoutingRequestID != nil
    }

    var canUseLocalKnownPeopleInterchange: Bool {
        !knownPeopleEnabled && !isKnownPeopleRouting
    }

    var knownPeopleCloudEnableRequirement: KnownPeopleCloudEnableRequirement {
        guard !knownPeopleEnabled else { return .ready }
        do {
            return try knownPeopleLocalStateRequiresReconciliation()
                ? .explicitLocalReplacement : .ready
        } catch {
            return .unsafeLocalState
        }
    }

    func setKnownPeopleEnabled(_ on: Bool, confirmedFirstEnable: Bool = false) {
        if KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: on,
            currentlyEnabled: knownPeopleEnabled
        ), !confirmedFirstEnable {
            lastError = Self.knownPeopleConfirmationRequiredMessage
            bump()
            return
        }
        if on {
            do {
                guard try knownPeopleLocalStateRequiresReconciliation() == false else {
                    lastError = String(localized: "This locally replaced Known People library must be reconciled explicitly before iCloud sync can be enabled.")
                    bump()
                    return
                }
            } catch {
                lastError = String(localized: "The local Known People identity record is unsafe or malformed. Repair or restore the library before enabling iCloud sync.")
                bump()
                return
            }
        }
        knownPeopleRoutingTask?.cancel()
        let requestID = UUID()
        knownPeopleRoutingRequestID = requestID
        pendingKnownPeopleEnabled = on
        lastError = nil
        bump()
        knownPeopleRoutingTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Retain route ownership through preference, service-generation and watcher
                // publication so a waiting managed replacement cannot observe half a route.
                let routeLease = try await knownPeopleRouteMutationGate.acquire()
                defer { routeLease.release() }
                if on {
                    do {
                        guard try knownPeopleLocalStateRequiresReconciliation() == false else {
                            guard knownPeopleRoutingRequestID == requestID else { return }
                            knownPeopleRoutingTask = nil
                            knownPeopleRoutingRequestID = nil
                            pendingKnownPeopleEnabled = nil
                            lastError = String(localized: "This locally replaced Known People library must be reconciled explicitly before iCloud sync can be enabled.")
                            bump()
                            return
                        }
                    } catch {
                        guard knownPeopleRoutingRequestID == requestID else { return }
                        knownPeopleRoutingTask = nil
                        knownPeopleRoutingRequestID = nil
                        pendingKnownPeopleEnabled = nil
                        lastError = String(localized: "The local Known People identity record is unsafe or malformed. Repair or restore the library before enabling iCloud sync.")
                        bump()
                        return
                    }
                }
                let result = try await KnownPeopleCropSyncConsentContext.$confirmedForThisReconcile
                    .withValue(confirmedFirstEnable) {
                        try await knownPeopleRouting.reconcile(enabled: on, requestID: requestID)
                    }
                guard knownPeopleRoutingRequestID == requestID else { return }
                knownPeopleRoutingTask = nil
                knownPeopleRoutingRequestID = nil
                pendingKnownPeopleEnabled = nil
                switch result {
                case .committed(let commit):
                    AppDefaults.store.set(on, forKey: UserDefaultsKeys.knownPeopleICloudEnabled)
                    if on { Self.cacheKnownPeopleCloudGeneration(from: commit.destinationURL) }
                    if confirmedFirstEnable {
                        KnownPeoplePrivacyLifecycle.recordICloudTransferConfirmation()
                    }
                    KnownPeopleService.shared.reloadAfterStorageChange(
                        resolvedStorageURL: commit.destinationURL
                    )
                    if on {
                        KnownPeopleCloudCoordinator.shared.refresh(resolvedRoot: commit.destinationURL)
                    } else {
                        KnownPeopleCloudCoordinator.shared.refresh()
                    }
                case .unavailable:
                    lastError = Self.unavailableMessage
                    KnownPeopleCloudCoordinator.shared.refresh()
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard knownPeopleRoutingRequestID == requestID else { return }
                knownPeopleRoutingTask = nil
                knownPeopleRoutingRequestID = nil
                pendingKnownPeopleEnabled = nil
                lastError = String(localized: "Could not reconcile the Known People database with iCloud Drive: \(error.localizedDescription)")
                KnownPeopleCloudCoordinator.shared.refresh()
                bump()
            }
        }
    }

    /// The destructive counterpart to normal preserve-newer routing. It is available only for
    /// a tracked local store whose state explicitly requires reconciliation, and publishes that
    /// complete library as a new immutable cloud generation before enabling the route.
    func replaceKnownPeopleCloudWithLocalAndEnable(confirmedFirstEnable: Bool = false) {
        if KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: true,
            currentlyEnabled: knownPeopleEnabled
        ), !confirmedFirstEnable {
            lastError = Self.knownPeopleConfirmationRequiredMessage
            bump()
            return
        }
        guard knownPeopleCloudEnableRequirement == .explicitLocalReplacement else {
            if knownPeopleCloudEnableRequirement == .ready {
                setKnownPeopleEnabled(true, confirmedFirstEnable: confirmedFirstEnable)
            } else {
                lastError = String(localized: "The local Known People identity record is unsafe or malformed. Repair or restore the library before enabling iCloud sync.")
                bump()
            }
            return
        }

        knownPeopleRoutingTask?.cancel()
        let requestID = UUID()
        knownPeopleRoutingRequestID = requestID
        pendingKnownPeopleEnabled = true
        lastError = nil
        bump()
        knownPeopleRoutingTask = Task { [weak self] in
            guard let self else { return }
            guard let cloudRoot = await knownPeopleRouting.cloudRootURL(ensuringDirectory: true) else {
                guard knownPeopleRoutingRequestID == requestID else { return }
                knownPeopleRoutingTask = nil
                knownPeopleRoutingRequestID = nil
                pendingKnownPeopleEnabled = nil
                lastError = Self.unavailableMessage
                bump()
                return
            }
            do {
                let exporter = try KnownPeopleInterchangeBundleExporterFactory().make()
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let result = await KnownPeopleService.shared.reconcileLocalManagedStoreToCloud(
                    exportedAt: formatter.string(from: Date()),
                    exporter: exporter,
                    cloudRootURL: cloudRoot,
                    routeMutationGate: knownPeopleRouteMutationGate
                )
                guard knownPeopleRoutingRequestID == requestID else { return }
                knownPeopleRoutingTask = nil
                knownPeopleRoutingRequestID = nil
                pendingKnownPeopleEnabled = nil
                guard result.cloudPublished, result.verified,
                      let destination = result.destinationURL else {
                    lastError = result.wasCancelled
                        ? String(localized: "Known People iCloud replacement was cancelled before publication.")
                        : String(localized: "Could not replace the Known People iCloud library: \(result.failure ?? String(localized: "The transaction did not verify."))")
                    bump()
                    return
                }
                AppDefaults.store.set(true, forKey: UserDefaultsKeys.knownPeopleICloudEnabled)
                Self.cacheKnownPeopleCloudGeneration(from: destination)
                if confirmedFirstEnable {
                    KnownPeoplePrivacyLifecycle.recordICloudTransferConfirmation()
                }
                KnownPeopleService.shared.reloadAfterStorageChange(resolvedStorageURL: destination)
                KnownPeopleCloudCoordinator.shared.refresh(resolvedRoot: destination)
                bump()
            } catch {
                guard knownPeopleRoutingRequestID == requestID else { return }
                knownPeopleRoutingTask = nil
                knownPeopleRoutingRequestID = nil
                pendingKnownPeopleEnabled = nil
                lastError = String(localized: "Could not prepare the Known People iCloud replacement: \(error.localizedDescription)")
                KnownPeopleCloudCoordinator.shared.refresh()
                bump()
            }
        }
    }

    /// Returns a route that agrees with the latest observable preference. If a toggle completes
    /// while the actor is resolving the container, repeat once rather than publishing stale
    /// storage-location evidence in Settings.
    func knownPeopleStorageSnapshot() async -> KnownPeopleStorageSnapshot {
        while true {
            if let routingTask = knownPeopleRoutingTask {
                await routingTask.value
                continue
            }
            let enabled = knownPeopleEnabled
            let url = await knownPeopleRouting.storageURL(syncEnabled: enabled)
            guard enabled == knownPeopleEnabled else { continue }
            return KnownPeopleStorageSnapshot(url: url, syncEnabled: enabled)
        }
    }

    // MARK: - Teams library

    var isTeamsRouting: Bool {
        _ = version
        return teamsRoutingRequestID != nil
    }

    var teamsEnabled: Bool {
        _ = version
        return pendingTeamsEnabled
            ?? AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled)
    }

    func setTeamsEnabled(_ on: Bool) {
        guard !RosterStore.shared.isImportingReviewedTeam else {
            lastError = String(localized: "Wait for the reviewed team import to finish before changing Teams storage.")
            return
        }
        teamsRoutingTask?.cancel()
        let requestID = UUID()
        teamsRoutingRequestID = requestID
        pendingTeamsEnabled = on
        lastError = nil
        bump()
        teamsRoutingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await teamsRouting.reconcile(
                    enabled: on,
                    requestID: requestID
                )
                guard teamsRoutingRequestID == requestID else { return }
                teamsRoutingTask = nil
                teamsRoutingRequestID = nil
                pendingTeamsEnabled = nil
                switch result {
                case .committed(let commit):
                    AppDefaults.store.set(on, forKey: UserDefaultsKeys.teamsICloudEnabled)
                    await RosterStore.shared.reloadAfterStorageChange(
                        resolvedStorageURL: commit.destinationURL
                    )
                    if on {
                        RosterCloudCoordinator.shared.refresh(resolvedRoot: commit.cloudRootURL)
                    } else {
                        RosterCloudCoordinator.shared.refresh()
                    }
                case .unavailable:
                    lastError = Self.unavailableMessage
                    RosterCloudCoordinator.shared.refresh()
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard teamsRoutingRequestID == requestID else { return }
                teamsRoutingTask = nil
                teamsRoutingRequestID = nil
                pendingTeamsEnabled = nil
                lastError = String(localized: "Could not reconcile the Teams library with iCloud Drive: \(error.localizedDescription)")
                RosterCloudCoordinator.shared.refresh()
                bump()
            }
        }
    }

    // MARK: - Watermark library

    var watermarksEnabled: Bool {
        _ = version
        return pendingWatermarksEnabled
            ?? AppDefaults.store.bool(forKey: UserDefaultsKeys.watermarksICloudEnabled)
    }

    func setWatermarksEnabled(_ on: Bool) {
        watermarksRoutingTask?.cancel()
        let requestID = UUID()
        watermarksRoutingRequestID = requestID
        pendingWatermarksEnabled = on
        lastError = nil
        bump()
        watermarksRoutingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await watermarksRouting.reconcile(
                    enabled: on,
                    requestID: requestID
                )
                guard watermarksRoutingRequestID == requestID else { return }
                watermarksRoutingTask = nil
                watermarksRoutingRequestID = nil
                pendingWatermarksEnabled = nil
                switch result {
                case .committed(let commit):
                    AppDefaults.store.set(on, forKey: UserDefaultsKeys.watermarksICloudEnabled)
                    await WatermarkStore.shared.reloadAfterStorageChange(
                        resolvedStorageURL: commit.destinationURL
                    )
                    if on {
                        WatermarkCloudCoordinator.shared.refresh(resolvedRoot: commit.cloudRootURL)
                    } else {
                        WatermarkCloudCoordinator.shared.refresh()
                    }
                case .unavailable:
                    lastError = Self.unavailableMessage
                    WatermarkCloudCoordinator.shared.refresh()
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard watermarksRoutingRequestID == requestID else { return }
                watermarksRoutingTask = nil
                watermarksRoutingRequestID = nil
                pendingWatermarksEnabled = nil
                lastError = String(localized: "Could not reconcile the Watermark library with iCloud Drive: \(error.localizedDescription)")
                WatermarkCloudCoordinator.shared.refresh()
                bump()
            }
        }
    }

    // MARK: - Events library

    var isEventsRouting: Bool {
        _ = version
        return eventsRoutingRequestID != nil
    }

    var eventsEnabled: Bool {
        _ = version
        return pendingEventsEnabled
            ?? AppDefaults.store.bool(forKey: UserDefaultsKeys.eventsICloudEnabled)
    }

    func setEventsEnabled(_ on: Bool) {
        eventsRoutingTask?.cancel()
        let requestID = UUID()
        eventsRoutingRequestID = requestID
        pendingEventsEnabled = on
        lastError = nil
        bump()
        eventsRoutingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await eventsRouting.reconcile(
                    enabled: on,
                    requestID: requestID
                )
                guard eventsRoutingRequestID == requestID else { return }
                eventsRoutingTask = nil
                eventsRoutingRequestID = nil
                pendingEventsEnabled = nil
                switch result {
                case .committed(let commit):
                    AppDefaults.store.set(on, forKey: UserDefaultsKeys.eventsICloudEnabled)
                    await EventStore.shared.reloadAfterStorageChange(
                        resolvedStorageURL: commit.destinationURL
                    )
                    if on {
                        EventCloudCoordinator.shared.refresh(resolvedRoot: commit.cloudRootURL)
                    } else {
                        EventCloudCoordinator.shared.refresh()
                    }
                case .unavailable:
                    lastError = Self.unavailableMessage
                    EventCloudCoordinator.shared.refresh()
                case .cancelledBeforeResolution, .cancelledBeforeCommit:
                    break
                }
                bump()
            } catch {
                guard eventsRoutingRequestID == requestID else { return }
                eventsRoutingTask = nil
                eventsRoutingRequestID = nil
                pendingEventsEnabled = nil
                lastError = String(localized: "Could not reconcile the Events library with iCloud Drive: \(error.localizedDescription)")
                EventCloudCoordinator.shared.refresh()
                bump()
            }
        }
    }

    // MARK: - Helpers

    private enum AvailabilityRequestPurpose: Equatable {
        case refresh
        case enablePreferences
    }

    private func requestICloudAvailability(for purpose: AvailabilityRequestPurpose) {
        availabilityTask?.cancel()
        let requestID = UUID()
        availabilityRequestID = requestID
        if purpose == .enablePreferences {
            pendingPreferencesEnabled = true
        }
        iCloudAvailability = .checking
        bump()

        availabilityTask = Task { [weak self] in
            guard let self else { return }
            let result = await availabilityProbe.probe()
            guard availabilityRequestID == requestID else { return }
            availabilityTask = nil
            availabilityRequestID = nil

            switch result {
            case .available:
                iCloudAvailability = .available
                if purpose == .enablePreferences {
                    pendingPreferencesEnabled = nil
                    preferencesSync.setEnabled(true)
                }
            case .unavailable:
                iCloudAvailability = .unavailable
                if purpose == .enablePreferences {
                    pendingPreferencesEnabled = nil
                    lastError = Self.unavailableMessage
                }
            case .cancelledBeforeResolution, .cancelledAfterResolution:
                iCloudAvailability = .unknown
                if purpose == .enablePreferences {
                    pendingPreferencesEnabled = nil
                }
            }
            bump()
        }
    }

    private func isEnabled(_ category: ICloudSyncCategory) -> Bool {
        switch category {
        case .preferences: return preferencesEnabled
        case .keywordLists: return keywordListsEnabled
        case .templates: return templatesEnabled
        case .knownPeople: return knownPeopleEnabled
        case .teams: return teamsEnabled
        case .watermarks: return watermarksEnabled
        case .events: return eventsEnabled
        }
    }

    private func setEnabled(
        _ on: Bool,
        for category: ICloudSyncCategory,
        confirmedKnownPeopleFirstEnable: Bool = false
    ) {
        switch category {
        case .preferences: setPreferencesEnabled(on)
        case .keywordLists: setKeywordListsEnabled(on)
        case .templates: setTemplatesEnabled(on)
        case .knownPeople:
            setKnownPeopleEnabled(on, confirmedFirstEnable: confirmedKnownPeopleFirstEnable)
        case .teams: setTeamsEnabled(on)
        case .watermarks: setWatermarksEnabled(on)
        case .events: setEventsEnabled(on)
        }
    }

    private static let unavailableMessage =
        String(localized: "iCloud Drive is not available. Sign in to iCloud in System Settings and enable iCloud Drive for this app.")
    private static let knownPeopleConfirmationRequiredMessage =
        String(localized: "Confirm the Known People iCloud transfer before turning on this sync category.")

    static func cacheKnownPeopleCloudGeneration(from destination: URL) {
        let parent = destination.standardizedFileURL.deletingLastPathComponent()
        guard parent.lastPathComponent == KnownPeopleCloudGenerationPointer.generationsDirectory,
              let generationID = UUID(uuidString: destination.lastPathComponent),
              generationID.uuidString.lowercased() == destination.lastPathComponent else {
            AppDefaults.store.removeObject(forKey: UserDefaultsKeys.knownPeopleICloudGenerationID)
            return
        }
        AppDefaults.store.set(destination.lastPathComponent,
                                  forKey: UserDefaultsKeys.knownPeopleICloudGenerationID)
    }

    private func bump() { version &+= 1 }

}
