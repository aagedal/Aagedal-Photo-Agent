import Foundation

nonisolated protocol DeliveryReceiptLibraryRepository: Sendable {
    func list() async throws -> [DeliveryReceiptListEntry]
    func read(id: UUID) async throws -> DeliveryReceipt
    func delete(id: UUID) async throws
}

extension DeliveryReceiptRepository: DeliveryReceiptLibraryRepository {}

nonisolated enum DeliveryReceiptActivityStatus: String, Equatable, Sendable {
    case complete
    case warnings
    case incomplete
    case needsReview

    var title: String {
        switch self {
        case .complete: String(localized: "Complete evidence")
        case .warnings: String(localized: "Completed with accepted warnings")
        case .incomplete: String(localized: "Evidence incomplete")
        case .needsReview: String(localized: "Needs review")
        }
    }
}

/// The compact, privacy-preserving shape exposed to Activity.
///
/// There is deliberately no filename, content hash, source path, credential, or editorial value.
nonisolated struct DeliveryReceiptActivitySummary: Equatable, Identifiable, Sendable {
    let id: UUID
    let batchIdentifier: UUID
    let profileIdentifier: UUID
    let completedAt: Date
    let destinationIdentifier: String
    let destinationPath: String
    let itemCount: Int
    let uploadAcknowledgedCount: Int
    let remoteSizeMatchedCount: Int
    let warningCount: Int
    let status: DeliveryReceiptActivityStatus

    var evidenceSummary: String {
        itemCount == 1
            ? String(localized: "1 item · \(uploadAcknowledgedCount)/1 upload acknowledged · \(remoteSizeMatchedCount)/1 remote size matched")
            : String(localized: "\(itemCount) items · \(uploadAcknowledgedCount)/\(itemCount) upload acknowledged · \(remoteSizeMatchedCount)/\(itemCount) remote size matched")
    }
}

/// Safe evidence for one anonymous delivered item. Its numeric ID only reflects the receipt's
/// deterministic item ordering; the identifying filename and hashes never leave the model layer.
nonisolated struct DeliveryReceiptActivityItemEvidence: Equatable, Identifiable, Sendable {
    let id: Int
    let status: DeliveryReceiptActivityStatus
    let deliveredByteSize: Int64
    let metadataOutcome: DeliveryMetadataVerificationOutcome
    let controlledFieldIdentifiers: [IPTCMetadataVerificationField]
    let metadataIssueIdentifiers: [String]
    let renderSettings: DeliveryRenderSettings
    let uploadAcknowledgement: DeliveryUploadAcknowledgement
    let remoteStatAcknowledgement: DeliveryRemoteStatAcknowledgement
    let acceptedWarningIdentifiers: [String]
    let voiceMemo: DeliveryReceiptActivityVoiceMemoEvidence?
}

/// Privacy-safe voice-memo evidence. Filenames, paths, and hashes stay in the persisted receipt
/// and never enter the Activity presentation model.
nonisolated struct DeliveryReceiptActivityVoiceMemoEvidence: Equatable, Sendable {
    let deliveredByteSize: Int64
    let uploadAcknowledgement: DeliveryUploadAcknowledgement
    let remoteStatAcknowledgement: DeliveryRemoteStatAcknowledgement
}

/// Full Activity detail, still constrained to the receipt's human-readable privacy contract.
nonisolated struct DeliveryReceiptActivityDetail: Equatable, Identifiable, Sendable {
    let id: UUID
    let batchIdentifier: UUID
    let profileIdentifier: UUID
    let applicationVersion: DeliveryApplicationVersion
    let startedAt: Date
    let completedAt: Date
    let destinationIdentifier: String
    let destinationPath: String
    let transportSecurity: DeliveryTransportSecurity?
    let voiceMemoDeliveryPolicy: DeadlineVoiceMemoDeliveryPolicy
    let acceptedWarningIdentifiers: [String]
    let status: DeliveryReceiptActivityStatus
    let items: [DeliveryReceiptActivityItemEvidence]
    let summaryText: String
}

nonisolated enum DeliveryReceiptLibraryError: Error, Equatable, LocalizedError, Sendable {
    case loadFailed(reason: String)
    case detailLoadFailed(receiptID: UUID, reason: String)
    case deleteFailed(receiptID: UUID, reason: String)
    case summaryExportFailed(receiptID: UUID, reason: String)
    case summaryExportCancelled(receiptID: UUID)

    var errorDescription: String? {
        switch self {
        case let .loadFailed(reason):
            String(localized: "Delivery receipts could not be loaded. \(reason)")
        case let .detailLoadFailed(receiptID, reason):
            String(localized: "Receipt \(receiptID.uuidString.lowercased()) could not be opened. \(reason)")
        case let .deleteFailed(receiptID, reason):
            String(localized: "Receipt \(receiptID.uuidString.lowercased()) could not be deleted. \(reason)")
        case let .summaryExportFailed(receiptID, reason):
            String(localized: "The summary for receipt \(receiptID.uuidString.lowercased()) could not be exported. \(reason)")
        case let .summaryExportCancelled(receiptID):
            String(localized: "The summary export for receipt \(receiptID.uuidString.lowercased()) was cancelled.")
        }
    }
}

nonisolated struct DeliveryReceiptSummaryExportCommit: Equatable, Sendable {
    let destinationURL: URL
    let byteCount: Int
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum DeliveryReceiptSummaryExportResult: Equatable, Sendable {
    case committed(DeliveryReceiptSummaryExportCommit)
    case cancelledBeforeWrite
}

nonisolated protocol DeliveryReceiptSummaryExporting: Sendable {
    func write(
        _ text: String,
        to destination: URL
    ) async throws -> DeliveryReceiptSummaryExportResult
}

nonisolated struct DeliveryReceiptSummaryFileWriter: Sendable {
    let write: @Sendable (Data, URL) throws -> Void

    static let system = DeliveryReceiptSummaryFileWriter { data, destination in
        try data.write(to: destination, options: .withoutOverwriting)
    }
}

/// Shared exclusive-create boundary for receipt summaries. All potentially blocking writes are
/// serialized off the MainActor, while callers receive immutable evidence of whether bytes were
/// committed or cancellation prevented the write from starting.
actor DeliveryReceiptSummaryExportBoundary: DeliveryReceiptSummaryExporting {
    static let shared = DeliveryReceiptSummaryExportBoundary()

    private let writer: DeliveryReceiptSummaryFileWriter

    init(writer: DeliveryReceiptSummaryFileWriter = .system) {
        self.writer = writer
    }

    func write(
        _ text: String,
        to destination: URL
    ) throws -> DeliveryReceiptSummaryExportResult {
        guard !Task.isCancelled else { return .cancelledBeforeWrite }
        let data = Data((text + "\n").utf8)
        // Foundation does not support combining `.atomic` and `.withoutOverwriting`.
        // Exclusive create is the important transaction boundary: export never replaces bytes.
        try writer.write(data, destination)
        return .committed(DeliveryReceiptSummaryExportCommit(
            destinationURL: destination,
            byteCount: data.count,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }
}

@MainActor
@Observable
final class DeliveryReceiptLibraryModel {
    private(set) var receipts: [DeliveryReceiptActivitySummary] = []
    private(set) var isLoaded = false
    private(set) var isReloading = false
    private(set) var loadingDetailIDs: Set<UUID> = []
    private(set) var deletingReceiptIDs: Set<UUID> = []
    private(set) var details: [UUID: DeliveryReceiptActivityDetail] = [:]
    var error: DeliveryReceiptLibraryError?

    @ObservationIgnored private let repository: any DeliveryReceiptLibraryRepository
    @ObservationIgnored private let summaryGenerator: DeliveryReceiptSummaryGenerator
    @ObservationIgnored private let summaryExporter: any DeliveryReceiptSummaryExporting
    @ObservationIgnored private var summaryExportGeneration: UInt64 = 0

    init(
        repository: (any DeliveryReceiptLibraryRepository)? = nil,
        summaryGenerator: DeliveryReceiptSummaryGenerator = DeliveryReceiptSummaryGenerator(),
        summaryExporter: any DeliveryReceiptSummaryExporting = DeliveryReceiptSummaryExportBoundary.shared
    ) {
        self.repository = repository ?? DeliveryReceiptRepository(
            documentURL: AppPaths.applicationSupport
                .appendingPathComponent("DeliveryReceipts", isDirectory: true)
                .appendingPathComponent("receipts.json")
        )
        self.summaryGenerator = summaryGenerator
        self.summaryExporter = summaryExporter
    }

    /// Reloads every time Activity appears as well as at app launch. A failed refresh keeps the
    /// last good snapshot visible and exposes a typed error instead of turning it into an empty log.
    func reload() async {
        guard !isReloading else { return }
        isReloading = true
        defer {
            isReloading = false
            isLoaded = true
        }
        do {
            let entries = try await repository.list()
            receipts = entries.map(Self.makeSummary).sorted(by: Self.summaryOrder)
            let currentIDs = Set(receipts.map(\.id))
            details = details.filter { currentIDs.contains($0.key) }
            error = nil
        } catch {
            self.error = .loadFailed(reason: Self.reason(for: error))
        }
    }

    func detail(for id: UUID) -> DeliveryReceiptActivityDetail? {
        details[id]
    }

    func loadDetail(id: UUID) async {
        guard details[id] == nil, !loadingDetailIDs.contains(id) else { return }
        loadingDetailIDs.insert(id)
        defer { loadingDetailIDs.remove(id) }
        do {
            details[id] = Self.makeDetail(
                try await repository.read(id: id),
                summaryGenerator: summaryGenerator
            )
            error = nil
        } catch {
            self.error = .detailLoadFailed(receiptID: id, reason: Self.reason(for: error))
        }
    }

    /// The UI requires a confirmation before calling this method. Once persistence confirms the
    /// deletion, the immutable local snapshot can be updated without a second fallible read.
    @discardableResult
    func delete(id: UUID) async -> Bool {
        guard !deletingReceiptIDs.contains(id) else { return false }
        deletingReceiptIDs.insert(id)
        defer { deletingReceiptIDs.remove(id) }
        do {
            try await repository.delete(id: id)
            receipts.removeAll { $0.id == id }
            details[id] = nil
            error = nil
            return true
        } catch {
            self.error = .deleteFailed(receiptID: id, reason: Self.reason(for: error))
            return false
        }
    }

    /// Writes only the repository's human-readable aggregate summary and refuses replacement.
    func exportSummary(id: UUID, to destination: URL) async -> Bool {
        summaryExportGeneration &+= 1
        let generation = summaryExportGeneration
        do {
            let text: String
            if let detail = details[id] {
                text = detail.summaryText
            } else {
                let receipt = try await repository.read(id: id)
                text = summaryGenerator.summary(for: receipt)
            }
            switch try await summaryExporter.write(text, to: destination) {
            case .committed:
                if generation == summaryExportGeneration {
                    error = nil
                }
                return true
            case .cancelledBeforeWrite:
                if generation == summaryExportGeneration {
                    error = .summaryExportCancelled(receiptID: id)
                }
                return false
            }
        } catch {
            if generation == summaryExportGeneration {
                self.error = .summaryExportFailed(receiptID: id, reason: Self.reason(for: error))
            }
            return false
        }
    }

    private nonisolated static func makeSummary(
        _ entry: DeliveryReceiptListEntry
    ) -> DeliveryReceiptActivitySummary {
        let status: DeliveryReceiptActivityStatus
        if entry.uploadAcknowledgedCount < entry.itemCount {
            status = .incomplete
        } else if entry.warningCount > 0 {
            status = .warnings
        } else {
            status = .complete
        }
        return DeliveryReceiptActivitySummary(
            id: entry.id,
            batchIdentifier: entry.batchIdentifier,
            profileIdentifier: entry.profileIdentifier,
            completedAt: entry.completedAt,
            destinationIdentifier: entry.destinationIdentifier,
            destinationPath: entry.destinationPath,
            itemCount: entry.itemCount,
            uploadAcknowledgedCount: entry.uploadAcknowledgedCount,
            remoteSizeMatchedCount: entry.remoteSizeMatchedCount,
            warningCount: entry.warningCount,
            status: status
        )
    }

    private nonisolated static func makeDetail(
        _ receipt: DeliveryReceipt,
        summaryGenerator: DeliveryReceiptSummaryGenerator
    ) -> DeliveryReceiptActivityDetail {
        let items = receipt.deterministicallyOrdered.items.enumerated().map { index, item in
            DeliveryReceiptActivityItemEvidence(
                id: index + 1,
                status: itemStatus(item),
                deliveredByteSize: item.deliveredByteSize,
                metadataOutcome: item.metadataVerification.outcome,
                controlledFieldIdentifiers: item.metadataVerification.controlledFieldIdentifiers,
                metadataIssueIdentifiers: item.metadataVerification.issueIdentifiers,
                renderSettings: item.renderSettings,
                uploadAcknowledgement: item.uploadAcknowledgement,
                remoteStatAcknowledgement: item.remoteStatAcknowledgement,
                acceptedWarningIdentifiers: item.acceptedWarningIdentifiers,
                voiceMemo: item.voiceMemo.map {
                    DeliveryReceiptActivityVoiceMemoEvidence(
                        deliveredByteSize: $0.deliveredByteSize,
                        uploadAcknowledgement: $0.uploadAcknowledgement,
                        remoteStatAcknowledgement: $0.remoteStatAcknowledgement
                    )
                }
            )
        }
        return DeliveryReceiptActivityDetail(
            id: receipt.id,
            batchIdentifier: receipt.batchIdentifier,
            profileIdentifier: receipt.profileIdentifier,
            applicationVersion: receipt.applicationVersion,
            startedAt: receipt.startedAt,
            completedAt: receipt.completedAt,
            destinationIdentifier: receipt.destination.identifier,
            destinationPath: receipt.destination.path,
            transportSecurity: receipt.destination.transportSecurity,
            voiceMemoDeliveryPolicy: receipt.voiceMemoDeliveryPolicy,
            acceptedWarningIdentifiers: receipt.acceptedWarningIdentifiers,
            status: detailStatus(
                items,
                acceptedWarningIdentifiers: receipt.acceptedWarningIdentifiers
            ),
            items: items,
            summaryText: summaryGenerator.summary(for: receipt)
        )
    }

    private nonisolated static func itemStatus(
        _ item: DeliveryReceiptItem
    ) -> DeliveryReceiptActivityStatus {
        if item.metadataVerification.outcome == .failed
            || item.uploadAcknowledgement.status == .rejected
            || item.remoteStatAcknowledgement.status == .doesNotMatchDeliveredByteSize {
            return .needsReview
        }
        if !item.acceptedWarningIdentifiers.isEmpty
            || item.metadataVerification.outcome == .verifiedWithWarnings {
            return .warnings
        }
        if item.metadataVerification.outcome == .notPerformed
            || item.uploadAcknowledgement.status == .notAttempted {
            return .incomplete
        }
        return .complete
    }

    private nonisolated static func detailStatus(
        _ items: [DeliveryReceiptActivityItemEvidence],
        acceptedWarningIdentifiers: [String]
    ) -> DeliveryReceiptActivityStatus {
        if items.contains(where: { $0.status == .needsReview }) { return .needsReview }
        if items.contains(where: { $0.status == .incomplete }) { return .incomplete }
        if !acceptedWarningIdentifiers.isEmpty
            || items.contains(where: { $0.status == .warnings }) {
            return .warnings
        }
        return .complete
    }

    private nonisolated static func summaryOrder(
        _ lhs: DeliveryReceiptActivitySummary,
        _ rhs: DeliveryReceiptActivitySummary
    ) -> Bool {
        if lhs.completedAt != rhs.completedAt { return lhs.completedAt > rhs.completedAt }
        return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
    }

    private nonisolated static func reason(for error: Error) -> String {
        if let description = (error as? LocalizedError)?.errorDescription,
           !description.isEmpty {
            return description
        }
        return String(describing: error)
    }
}
