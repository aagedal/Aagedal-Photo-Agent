import Foundation
import os
import SwiftMediaMetadata

/// Serialized filesystem/metadata boundary for Sony dual-card voice-memo association.
///
/// EXIF and file-resource reads are synchronous once entered. Cancellation is therefore sampled
/// before and after every read, and the main actor receives either a complete immutable report or
/// an exact processed prefix that it must not present as complete association evidence.
actor ImportVoiceMemoAssociationScanService {
    /// Keep blocking volume reads on a Dispatch worker while retaining the caller's task
    /// locals, priority, and cancellation state across the actor boundary.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    typealias ImageEvidenceReader = @Sendable (URL) -> SonyVoiceMemoImageEvidence
    typealias MemoDateReader = @Sendable (URL) -> Date

    struct Progress: Sendable, Equatable {
        let requestedPrimaryImageCount: Int
        let processedPrimaryImageCount: Int
        let requestedPrimaryMemoCount: Int
        let processedPrimaryMemoCount: Int
        let requestedCompanionFileCount: Int
        let processedCompanionFileCount: Int

        var requestedFileCount: Int {
            requestedPrimaryImageCount + requestedPrimaryMemoCount + requestedCompanionFileCount
        }

        var processedFileCount: Int {
            processedPrimaryImageCount + processedPrimaryMemoCount + processedCompanionFileCount
        }
    }

    struct Evidence: Sendable, Equatable {
        let progress: Progress
        let report: VoiceMemoAssociationReport
        /// Canonical identity captured on the filesystem actor for every source image. UI
        /// filtering and import-plan projection use this immutable map instead of resolving
        /// symlinks repeatedly from computed MainActor properties.
        let canonicalImageURLBySource: [URL: URL]
    }

    enum Result: Sendable, Equatable {
        case complete(Evidence)
        case cancelled(Progress)
    }

    private let imageEvidenceReader: ImageEvidenceReader
    private let memoDateReader: MemoDateReader

    init(
        imageEvidenceReader: @escaping ImageEvidenceReader = {
            ImportVoiceMemoAssociationScanService.readImageEvidence(from: $0)
        },
        memoDateReader: @escaping MemoDateReader = {
            ImportVoiceMemoAssociationScanService.readMemoDate(from: $0)
        },
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.import-voice-memo-association", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.imageEvidenceReader = imageEvidenceReader
        self.memoDateReader = memoDateReader
    }

    func scan(
        primaryImages: [URL],
        primaryMemos: [URL],
        companionFiles: [URL],
        primaryRoot: URL?,
        companionRoot: URL?,
        additionalCompanionRoots: [URL] = [],
        companionFileGroups: [[URL]]? = nil
    ) -> Result {
        let allRoots = [primaryRoot, companionRoot].compactMap { $0 } + additionalCompanionRoots
        var startedRoots: [URL] = []
        for root in allRoots where root.startAccessingSecurityScopedResource() {
            startedRoots.append(root)
        }
        defer {
            for root in startedRoots.reversed() {
                root.stopAccessingSecurityScopedResource()
            }
        }

        let companionBuckets = companionFileGroups ?? [companionFiles]
        let totalCompanionCount = companionBuckets.reduce(0) { $0 + $1.count }

        var primaryEvidence: [SonyVoiceMemoImageEvidence] = []
        var primaryMemoDates: [URL: Date] = [:]
        var companionSources: [(images: [SonyVoiceMemoImageEvidence], memoFileDates: [URL: Date])] = []
        var processedPrimaryImages = 0
        var processedPrimaryMemos = 0
        var processedCompanionFiles = 0

        func progress() -> Progress {
            Progress(
                requestedPrimaryImageCount: primaryImages.count,
                processedPrimaryImageCount: processedPrimaryImages,
                requestedPrimaryMemoCount: primaryMemos.count,
                processedPrimaryMemoCount: processedPrimaryMemos,
                requestedCompanionFileCount: totalCompanionCount,
                processedCompanionFileCount: processedCompanionFiles
            )
        }

        for file in primaryImages {
            guard !Task.isCancelled else { return .cancelled(progress()) }
            let evidence = imageEvidenceReader(file)
            guard !Task.isCancelled else { return .cancelled(progress()) }
            primaryEvidence.append(evidence)
            processedPrimaryImages += 1
        }
        for file in primaryMemos {
            guard !Task.isCancelled else { return .cancelled(progress()) }
            let date = memoDateReader(file)
            guard !Task.isCancelled else { return .cancelled(progress()) }
            primaryMemoDates[file] = date
            processedPrimaryMemos += 1
        }
        for bucket in companionBuckets {
            var bucketEvidence: [SonyVoiceMemoImageEvidence] = []
            var bucketMemoDates: [URL: Date] = [:]
            for file in bucket {
                guard !Task.isCancelled else { return .cancelled(progress()) }
                if file.pathExtension.caseInsensitiveCompare("wav") == .orderedSame {
                    let date = memoDateReader(file)
                    guard !Task.isCancelled else { return .cancelled(progress()) }
                    bucketMemoDates[file] = date
                } else {
                    let evidence = imageEvidenceReader(file)
                    guard !Task.isCancelled else { return .cancelled(progress()) }
                    bucketEvidence.append(evidence)
                }
                processedCompanionFiles += 1
            }
            companionSources.append((images: bucketEvidence, memoFileDates: bucketMemoDates))
        }

        let completedProgress = progress()
        guard !Task.isCancelled else { return .cancelled(completedProgress) }
        let report = SonyDualCardVoiceMemoAssociationService().associate(
            sources: [(images: primaryEvidence, memoFileDates: primaryMemoDates)] + companionSources
        )
        guard !Task.isCancelled else { return .cancelled(completedProgress) }
        let sourceImages = primaryImages + companionBuckets.flatMap { bucket in
            bucket.filter { $0.pathExtension.caseInsensitiveCompare("wav") != .orderedSame }
        }
        var canonicalImageURLBySource: [URL: URL] = [:]
        canonicalImageURLBySource.reserveCapacity(sourceImages.count)
        for source in sourceImages {
            guard !Task.isCancelled else { return .cancelled(completedProgress) }
            canonicalImageURLBySource[source] = VoiceMemoAssociationService.canonicalURL(source)
            guard !Task.isCancelled else { return .cancelled(completedProgress) }
        }
        return .complete(Evidence(
            progress: completedProgress,
            report: report,
            canonicalImageURLBySource: canonicalImageURLBySource
        ))
    }

    nonisolated private static func readMemoDate(from url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [
            .creationDateKey,
            .contentModificationDateKey,
        ])
        // Missing dates are not evidence that a WAV followed its image. `.distantPast` makes the
        // association service's lower-bound rule fail closed and visible.
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }

    nonisolated private static func readImageEvidence(from url: URL) -> SonyVoiceMemoImageEvidence {
        guard let metadata = try? ImageMetadata.read(from: url), let exif = metadata.exif,
              let captured = exif.dateTimeOriginal?.trimmingCharacters(in: .whitespacesAndNewlines),
              !captured.isEmpty else {
            return SonyVoiceMemoImageEvidence(url: url, captureSignature: nil, capturedAt: nil)
        }

        let make = exif.make?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = exif.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let software = exif.software?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let subsecond = exif.subSecTimeOriginal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = exif.offsetTimeOriginal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard make.caseInsensitiveCompare("SONY") == .orderedSame,
              !model.isEmpty, !software.isEmpty, !subsecond.isEmpty, !offset.isEmpty else {
            return SonyVoiceMemoImageEvidence(url: url, captureSignature: nil, capturedAt: nil)
        }

        let signature = [make, model, software, captured, subsecond, offset].joined(separator: "|")
        let capturedAt = Self.sonyCaptureDateFormatter.withLock { $0.date(from: captured + offset) }
        return SonyVoiceMemoImageEvidence(
            url: url,
            captureSignature: signature,
            capturedAt: capturedAt
        )
    }

    private nonisolated static let sonyCaptureDateFormatter: OSAllocatedUnfairLock<DateFormatter> = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy:MM:dd HH:mm:ssXXX"
        return OSAllocatedUnfairLock(initialState: parser)
    }()
}
