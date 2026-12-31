import Foundation
import SwiftMediaMetadata
import os

nonisolated private let swiftExifLog = Logger(subsystem: "com.aagedal.photo-agent", category: "SwiftExifWriteEngine")

/// XMP namespace URI for Adobe Camera Raw Settings.
nonisolated private let crsNamespace = "http://ns.adobe.com/camera-raw-settings/1.0/"

/// App-private XMP namespace for settings ACR can't represent — currently the global node's
/// position in the reorderable layer chain (mirrors XMPSidecarService's `aaphoto`).
nonisolated private let aaphotoNamespace = "http://aagedal.me/ns/photo/1.0/"

/// Thrown when a descriptive write is aimed at a RAW container. RAW metadata belongs in the XMP
/// sidecar; a caller reaching here has a routing bug that used to be a silent no-op.
nonisolated struct RawEmbeddedWriteRefusedError: LocalizedError, Equatable {
    let urls: [URL]

    var errorDescription: String? {
        let names = urls.prefix(3).map(\.lastPathComponent).joined(separator: ", ")
        return String(localized: "RAW files keep their metadata in an XMP sidecar and can't be written to directly (\(names)).")
    }
}

/// The container writer would drop a metadata segment (e.g. a JPEG XMP APP1 packet above the
/// 64 KB segment limit; ExtendedXMP isn't supported). Nothing was published.
nonisolated struct EmbeddedMetadataLossRefusal: LocalizedError, Sendable {
    /// What the refused write was doing; it decides what the user can do about it.
    enum Context: Sendable { case descriptive, develop, export }

    let imageURL: URL
    let detail: String
    var context: Context = .descriptive
    /// The staged result read back differently from what was written (not a size problem).
    var isRoundTripMismatch = false

    /// "XMP", "IPTC" or "Exif", parsed from the writer's "Dropped oversized <kind> segment" warning.
    var segmentKind: String {
        let prefix = "Dropped oversized "
        guard detail.hasPrefix(prefix) else { return "metadata" }
        return String(detail.dropFirst(prefix.count).prefix { $0 != " " })
    }

    var errorDescription: String? {
        let name = imageURL.lastPathComponent
        if isRoundTripMismatch {
            return String(localized: "\(name) was not changed: its metadata did not read back exactly as written, so the save was refused and nothing was lost.")
        }
        let kind = segmentKind
        switch context {
        case .develop:
            return String(localized: "\(name) was not changed: its Develop settings would make the file's \(kind) block larger than a JPEG metadata segment can hold (64 KB). Simplify large masks or brush strokes and try again.")
        case .descriptive:
            return String(localized: "\(name) was not changed: the file's existing \(kind) metadata is too large to fit in a JPEG metadata segment, so the save was refused and nothing was lost. Save its metadata to an XMP sidecar (Professional or Custom preset) or use another file format.")
        case .export:
            return String(localized: "The exported copy of \(name) has no copied metadata: the source's \(kind) metadata is too large for a JPEG metadata segment. Export to another format (such as TIFF or JPEG XL) to keep it.")
        }
    }

    func with(context: Context) -> EmbeddedMetadataLossRefusal {
        var copy = self
        copy.context = context
        return copy
    }

    nonisolated static func isLossWarning(_ warning: String) -> Bool {
        warning.hasPrefix("Dropped oversized")
    }
}

/// A multi-file write that refused some files (their metadata wouldn't fit) and wrote the rest.
nonisolated struct EmbeddedMetadataBatchRefusal: LocalizedError, Sendable {
    let refusals: [EmbeddedMetadataLossRefusal]
    var refusedURLs: [URL] { refusals.map(\.imageURL) }

    var errorDescription: String? {
        guard refusals.count > 1, let first = refusals.first else { return refusals.first?.errorDescription }
        let shownNames = refusals.prefix(5).map(\.imageURL.lastPathComponent).joined(separator: ", ")
        let extraCount = refusals.count - 5
        let names = refusals.count > 5
            ? String(localized: "\(shownNames) and \(extraCount) more")
            : shownNames
        let advice = first.context == .develop
            ? String(localized: "Simplify large masks or brush strokes and try again.")
            : String(localized: "Their existing metadata is too large for a JPEG metadata segment; save their metadata to an XMP sidecar (Professional or Custom preset) or use another file format.")
        let count = refusals.count
        return String(localized: "\(count) files were not changed and nothing was lost (\(names)); the other files were saved.") + " " + advice
    }
}

/// The JPEG of a RAW+JPEG pair carries Content Credentials: embedding its Develop settings
/// would break them, and the shared sidecar's crs belongs to the RAW.
nonisolated struct PairedJPEGContentCredentialsRefusal: LocalizedError, Sendable {
    let imageURL: URL
    var errorDescription: String? {
        let name = imageURL.lastPathComponent
        return String(localized: "\(name) has Content Credentials and shares its XMP sidecar with its RAW file. Develop edits can't be saved into it without breaking its credentials. Edit the RAW file instead.")
    }
}

nonisolated enum RenderedMetadataCopySafetyError: LocalizedError {
    case sourceAndDestinationAreSameFile(URL)

    var errorDescription: String? {
        switch self {
        case .sourceAndDestinationAreSameFile(let url):
            return String(localized: "Refusing to copy metadata onto its source file: \(url.lastPathComponent)")
        }
    }
}

/// Native, in-process metadata write engine. Reads and re-emits the image file
/// via SwiftExif. There is no external process and no fallback path.
nonisolated final class SwiftExifWriteEngine: MetadataWriteEngine, MetadataFieldMutationWriting, PendingMetadataWriting, PrimaryDevelopWriting, @unchecked Sendable {

    init() {}

    /// RAW containers must NEVER be embedded into. Rewriting a proprietary RAW via
    /// SwiftExif/libexif cannot preserve maker-private structures — e.g. Sony's
    /// `SR2Private` block, which holds the encrypted white-balance calibration — so the
    /// rewrite corrupts the file (mangled WB → garbage decode) and bloats it with orphaned
    /// data. Camera-raw and IPTC metadata for RAW always lives in an XMP sidecar instead
    /// (see `MetadataWriteMode` / Photo Mechanic + Adobe convention). This guards every
    /// file-writing path so a stray caller can never damage a RAW, regardless of preset.
    private func embeddableURLs(_ urls: [URL]) -> [URL] {
        var embeddable: [URL] = []
        var skipped: [URL] = []
        for url in urls {
            if SupportedImageFormats.isRaw(url: url) { skipped.append(url) } else { embeddable.append(url) }
        }
        if !skipped.isEmpty {
            swiftExifLog.error("Refusing to embed metadata into \(skipped.count) RAW file(s) — RAW uses XMP sidecars; skipping \(skipped.map(\.lastPathComponent).joined(separator: ", "), privacy: .private(mask: .hash))")
        }
        return embeddable
    }

    func writeFields(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData
    ) async throws {
        let rawURLs = urls.filter { SupportedImageFormats.isRaw(url: $0) }
        guard rawURLs.isEmpty else { throw RawEmbeddedWriteRefusedError(urls: rawURLs) }
        guard !urls.isEmpty, !fields.isEmpty || !structuredData.isEmpty else { return }

        try await forEachFileContinuingPastLoss(urls) { url in
            try self.writeFieldsToFile(fields, structuredData: structuredData, url: url)
        }
    }

    /// Runs one locked write per file. A file whose metadata wouldn't fit is refused (and left
    /// untouched) without stopping the rest; the refusals are thrown together at the end as an
    /// `EmbeddedMetadataBatchRefusal`, so callers can finish the files that were written.
    private func forEachFileContinuingPastLoss(
        _ urls: [URL], _ body: @escaping @Sendable (URL) throws -> Void
    ) async throws {
        var refusals: [EmbeddedMetadataLossRefusal] = []
        for url in urls {
            try Task.checkCancellation()
            do {
                try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) { try body(url) }
            } catch let refusal as EmbeddedMetadataLossRefusal {
                refusals.append(refusal)
            }
        }
        if !refusals.isEmpty { throw EmbeddedMetadataBatchRefusal(refusals: refusals) }
    }

    /// The one guarded publication for direct (non-staged) writes. Only the JPEG writer can drop
    /// a segment (`dropOversizedMetadataSegments`), so only JPEG pays for the pre-serialization.
    @discardableResult
    private func guardedWrite(_ metadata: ImageMetadata, to url: URL,
                              context: EmbeddedMetadataLossRefusal.Context) throws -> [String] {
        try Self.preflightMetadataLoss(metadata, url: url, context: context)
        return try metadata.write(to: url)
    }

    nonisolated static func preflightMetadataLoss(_ metadata: ImageMetadata, url: URL,
                                                  context: EmbeddedMetadataLossRefusal.Context) throws {
        guard metadata.format == .jpeg else { return }
        if let loss = try metadata.writeToDataWithWarnings().warnings.first(where: EmbeddedMetadataLossRefusal.isLossWarning) {
            throw EmbeddedMetadataLossRefusal(imageURL: url, detail: loss, context: context)
        }
    }

    /// Retained Primary intent is validated under the physical writer's existing photo lock.
    /// Synchronous authority is checked after preparation immediately before publication and again
    /// before issuing a verified receipt. Only an admitted physical write is possibly written.
    func writePrimaryDevelop(_ request: PrimaryDevelopWriteRequest,
        validatePreparedIntent: @escaping @Sendable () async throws -> Void,
        validateCommitAuthority: @escaping @Sendable () throws -> Void = {}
    ) async throws -> PrimaryDevelopPhysicalReceipt {
        guard !SupportedImageFormats.isRaw(url: request.imageURL) else {
            throw PrimaryDevelopPhysicalError(message: String(localized: "RAW Develop metadata must use XMP."),
                mayHaveWritten: false, sourceRevision: nil, wasCancelled: false)
        }
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: request.imageURL)) {
            var attempted = false
            var revision: SourceImageRevision?
            do {
                try Task.checkCancellation()
                let preparedSource = try await SourceImageRevision.capture(at: request.imageURL)
                // Authoritative, under this photo's I/O lock: a RAW+JPEG pair's JPEG with
                // Content Credentials is never embedded into (the editor's C2PA flag can still
                // be unset before the batch metadata read). Simple accepts it, like every
                // other Simple write.
                let developSource = request.embedsDevelopOnly ? try readMetadata(from: request.imageURL) : nil
                if let developSource, !request.allowsCredentialedEmbed,
                   SwiftExifReadService.hasContentCredentials(developSource) {
                    throw PairedJPEGContentCredentialsRefusal(imageURL: request.imageURL)
                }
                try await validatePreparedIntent()
                let beforePublication: () throws -> Void = {
                    try Task.checkCancellation()
                    try validateCommitAuthority()
                    try self.validatePrimarySource(preparedSource, at: request.imageURL)
                    try validateCommitAuthority()
                    attempted = true
                }
                if request.embedsDevelopOnly {
                    // Merge like the sidecar encoder: only the managed crs keys change, so
                    // Lightroom settings the app doesn't model (Texture, lens profile, grain...)
                    // survive. A Reset clears the managed keys, exactly as the sidecar path does.
                    try self.writeDevelopBlock(request.edited.cameraRaw, to: request.imageURL,
                        source: developSource, beforePublication: beforePublication)
                } else {
                    var fields = request.fields
                    if request.replaceDevelop, let settings = request.edited.cameraRaw {
                        fields.merge(settings.developWriteFields(imageAspect: { ImagePixelAspect.aspect(at: request.imageURL) })) { _, new in new }
                    }
                    try self.writeFieldsToFile(fields, structuredData: request.structured,
                        url: request.imageURL, completeEditorial: request.edited, verifyPrimaryTechnical: true,
                        lossContext: .develop, beforePublication: beforePublication)
                }
                let written = try await SourceImageRevision.capture(at: request.imageURL)
                revision = written
                // A develop-only embed is verified by `verifyPrimaryTechnical` (crs + orientation);
                // the file's own descriptive record was deliberately left as it was.
                if !request.embedsDevelopOnly {
                    let actual = try readMetadata(from: request.imageURL)
                    try PendingMetadataWriteService.verifyEditorial(
                        iptcMetadataFromDict(actual.asMetadataDict(fileURL: request.imageURL)), expected: request.edited)
                }
                let checked = try await SourceImageRevision.capture(at: request.imageURL)
                guard checked.canonicalURL == written.canonicalURL, checked.sha256 == written.sha256 else {
                    throw MetadataFieldMutationConflict()
                }
                try Task.checkCancellation()
                try validateCommitAuthority()
                return .init(sourceRevision: checked)
            } catch {
                throw PrimaryDevelopPhysicalError(message: error.localizedDescription, mayHaveWritten: attempted,
                    sourceRevision: revision, wasCancelled: error is CancellationError,
                    refusedForContentCredentials: error is PairedJPEGContentCredentialsRefusal,
                    refusedBeforeWrite: !attempted
                        && (error is PairedJPEGContentCredentialsRefusal || error is EmbeddedMetadataLossRefusal))
            }
        }
    }

    /// Atomic field mutation with a live physical baseline and verified receipt. The prepared
    /// JSON/XMP precondition runs inside this lock before any source write, preventing a delayed
    /// older request from overwriting the physical result of a newer admitted intent.
    func writeFieldMutation(_ mutation: MetadataPhysicalFieldMutation, to url: URL,
        validatePreparedIntent: @escaping @Sendable () async throws -> Void
    ) async throws -> MetadataFieldMutationPhysicalReceipt {
        try Task.checkCancellation()
        guard !SupportedImageFormats.isRaw(url: url) else {
            throw MetadataFieldMutationPhysicalError(message: String(localized: "RAW metadata must be written to XMP."), mayHaveWritten: false)
        }
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) {
            var attemptedWrite = false
            do {
                try await validatePreparedIntent()
                var metadata = try readMetadata(from: url)
                func value(_ record: ImageMetadata) -> MetadataPhysicalFieldValue {
                    switch mutation {
                    case .rating: return .rating(MetadataPhysicalFieldMutation.normalizedRating(record.xmp?.rating.flatMap(safeInt)))
                    case .label: return .label(MetadataPhysicalFieldMutation.normalizedLabel(record.xmp?.label))
                    case .addPersons, .replacePersons: return .persons(record.xmp?.personInImage ?? [])
                    case .orientation: return .orientation(Int(record.exif?.orientation ?? 1))
                    }
                }
                let before = value(metadata)
                let orientationCarriersNeedRepair: Bool
                if case .orientation(_, let target) = mutation {
                    orientationCarriersNeedRepair = metadata.exif?.orientation != UInt16(target)
                        || metadata.xmp?.tiffOrientation != String(target)
                        || metadata.xmp?.simpleValue(namespace: XMPNamespace.exif, property: "Orientation") != String(target)
                } else { orientationCarriersNeedRepair = false }
                switch mutation {
                case .rating(let rating):
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    metadata.xmp?.rating = Double(MetadataPhysicalFieldMutation.normalizedRating(rating) ?? 0)
                case .label(let label):
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    metadata.xmp?.label = MetadataPhysicalFieldMutation.normalizedLabel(label)
                case .orientation(_, let target):
                    guard (1...8).contains(target) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
                    metadata.setOrientation(UInt16(target))
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    metadata.xmp?.tiffOrientation = String(target)
                    metadata.xmp?.setValue(.simple(String(target)), namespace: XMPNamespace.exif, property: "Orientation")
                case .addPersons, .replacePersons:
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    let existingNames = metadata.xmp?.personInImage ?? []
                    let updatedNames = mutation.persons(applyingTo: existingNames)
                    if updatedNames != existingNames {
                        if updatedNames.isEmpty {
                            metadata.xmp?.removeValue(namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                        } else {
                            metadata.xmp?.setValue(.array(updatedNames),
                                namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                        }
                    }
                }
                let intended = value(metadata)
                let changed = before != intended || orientationCarriersNeedRepair
                if changed {
                    // A refusal here happens before the file is touched (mayHaveWritten false).
                    try Self.preflightMetadataLoss(metadata, url: url, context: .descriptive)
                    attemptedWrite = true
                    try metadata.write(to: url)
                }
                let revision = try await SourceImageRevision.capture(at: url)
                let verified = try readMetadata(from: url)
                let actual = value(verified)
                if case .orientation(_, let target) = mutation {
                    guard verified.exif?.orientation == UInt16(target),
                          verified.xmp?.tiffOrientation == String(target),
                          verified.xmp?.simpleValue(namespace: XMPNamespace.exif, property: "Orientation") == String(target) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                guard actual == intended else { throw CocoaError(.fileReadCorruptFile) }
                return MetadataFieldMutationPhysicalReceipt(value: actual, sourceRevision: revision, didWrite: changed)
            } catch let error as MetadataFieldMutationConflict {
                throw error
            } catch {
                throw MetadataFieldMutationPhysicalError(message: error.localizedDescription,
                    mayHaveWritten: attemptedWrite, wasCancelled: error is CancellationError)
            }
        }
    }

    /// Complete-record capability for Write All. The lock covers admission, the physical write,
    /// and readback so an older queued operation cannot overwrite a newer admitted draft.
    func writePendingMetadata(_ intended: IPTCMetadata, to url: URL,
        validatePreparedIntent: @escaping @Sendable () async throws -> Void
    ) async throws -> PendingMetadataPhysicalReceipt {
        try Task.checkCancellation()
        guard !SupportedImageFormats.isRaw(url: url) else {
            throw MetadataFieldMutationPhysicalError(message: String(localized: "RAW metadata must be written to XMP."), mayHaveWritten: false)
        }
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) {
            var attempted = false
            do {
                try await validatePreparedIntent()
                var fields = intended.toOverwriteFields()
                if intended.latitude == nil || intended.longitude == nil {
                    fields[.gpsLatitude] = ""; fields[.gpsLongitude] = ""
                }
                try self.writeFieldsToFile(fields,
                    structuredData: StructuredWriteData(editorial: EditorialStructuredWriteData(metadata: intended)),
                    url: url, completeEditorial: intended, beforePublication: {
                        attempted = true
                    })
                let beforeRead = try await SourceImageRevision.capture(at: url)
                let actual = try readMetadata(from: url)
                let metadata = iptcMetadataFromDict(actual.asMetadataDict(fileURL: url))
                try PendingMetadataWriteService.verifyEditorial(metadata, expected: intended)
                let revision = try await SourceImageRevision.capture(at: url)
                guard beforeRead.canonicalURL == revision.canonicalURL, beforeRead.sha256 == revision.sha256 else {
                    throw MetadataFieldMutationConflict()
                }
                return PendingMetadataPhysicalReceipt(metadata: metadata, sourceRevision: revision)
            } catch {
                // A metadata-loss refusal is always raised before publication.
                throw MetadataFieldMutationPhysicalError(message: error.localizedDescription,
                    mayHaveWritten: attempted && !(error is EmbeddedMetadataLossRefusal),
                    wasCancelled: error is CancellationError)
            }
        }
    }

    func writeDevelopFields(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData,
        allowsCredentialedEmbed: Bool
    ) async throws -> DevelopEmbedReport {
        let rawURLs = urls.filter { SupportedImageFormats.isRaw(url: $0) }
        guard rawURLs.isEmpty else { throw RawEmbeddedWriteRefusedError(urls: rawURLs) }
        guard !urls.isEmpty, !fields.isEmpty || !structuredData.isEmpty else { return DevelopEmbedReport() }
        var report = DevelopEmbedReport()
        for url in urls {
            try Task.checkCancellation()
            let outcome: Int = try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) {
                // Under the photo's lock: the authoritative credential check for this revision.
                let current = try readMetadata(from: url)
                if !allowsCredentialedEmbed, SwiftExifReadService.hasContentCredentials(current) {
                    return 1
                }
                do {
                    try self.writeFieldsToFile(fields, structuredData: structuredData, url: url,
                        source: current, synchronizesIPTC: false, verifyPrimaryTechnical: true,
                        lossContext: .develop, beforePublication: {})
                    return 0
                } catch let refusal as EmbeddedMetadataLossRefusal {
                    return refusal.isRoundTripMismatch ? 3 : 2
                }
            }
            if outcome == 1 { report.refusedForContentCredentials.append(url) }
            if outcome == 2 { report.refusedForMetadataSize.append(url) }
            if outcome == 3 { report.refusedForRoundTripMismatch.append(url) }
        }
        return report
    }

    /// Develop-only embed with sidecar-encoder semantics (see `XMPDataBuilder.applyCameraRaw`):
    /// managed crs keys are set or removed, everything else in the packet (descriptive
    /// metadata and unmodelled crs fields alike) is left exactly as it was. Published through
    /// the guarded staging path and verified by an embedded read-back.
    private func writeDevelopBlock(_ settings: CameraRawSettings?, to url: URL,
                                   source: ImageMetadata? = nil,
                                   beforePublication: () throws -> Void) throws {
        var metadata = try source ?? readMetadata(from: url)
        var xmp = metadata.xmp ?? XMPData()
        let aspect = abs(settings?.crop?.angle ?? 0) > 0.0001 ? ImagePixelAspect.aspect(at: url) : nil
        XMPDataBuilder.applyCameraRaw(settings, imageAspect: aspect, into: &xmp)
        if settings != nil, !xmp.properties(in: crsNamespace).isEmpty {
            // Explicit edited markers (Bridge/ACR treat an unmarked block as not edited), and an
            // earlier export's AlreadyApplied="True" must not hide the new settings.
            xmp.setValue(.simple("False"), namespace: crsNamespace, property: "AlreadyApplied")
            xmp.setValue(.simple("234881024"), namespace: crsNamespace, property: "CompatibleVersion")
        }
        metadata.xmp = xmp
        // The staged file is verified (crs, app-private develop, orientation) before it replaces
        // the original, and that exact file is what gets installed: no second read-back needed.
        try publishPrimaryMetadata(metadata, to: url, verifiesTechnical: true, context: .develop,
            beforePublication: beforePublication)
    }

    /// Camera Raw, app-private develop and orientation properties: what a develop write owns.
    nonisolated static func technicalXMP(_ xmp: XMPData?) -> [String: XMPValue] {
        guard let xmp else { return [:] }
        var result: [String: XMPValue] = [:]
        for namespace in [crsNamespace, aaphotoNamespace] {
            for (name, value) in xmp.properties(in: namespace) {
                if namespace == aaphotoNamespace && name == "LocalizedTitleCleared" { continue }
                result[namespace + name] = value
            }
        }
        for namespace in [XMPNamespace.tiff, XMPNamespace.exif] {
            result[namespace + "Orientation"] = xmp.value(namespace: namespace, property: "Orientation")
        }
        return result
    }

    func writeFieldsToRenderedFiles(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData
    ) async throws {
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty, !fields.isEmpty || !structuredData.isEmpty else { return }

        for url in urls {
            try Task.checkCancellation()
            try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) {
                try self.writeFieldsToFile(
                    fields,
                    structuredData: structuredData,
                    url: url,
                    lossContext: .export
                )
            }
        }
    }

    func addRemoveListValues(
        add: [MetadataFieldKey: [String]],
        remove: [MetadataFieldKey: [String]],
        to urls: [URL]
    ) async throws {
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty else { return }
        let hasAdd = add.values.contains { !$0.isEmpty }
        let hasRemove = remove.values.contains { !$0.isEmpty }
        guard hasAdd || hasRemove else { return }

        try await forEachFileContinuingPastLoss(urls) { url in
                var metadata = try readMetadata(from: url)

                for (key, valuesToRemove) in remove {
                    guard !valuesToRemove.isEmpty else { continue }
                    self.applyListRemove(key: key, values: valuesToRemove, metadata: &metadata)
                }

                for (key, valuesToAdd) in add {
                    guard !valuesToAdd.isEmpty else { continue }
                    self.applyListAdd(key: key, values: valuesToAdd, metadata: &metadata)
                }

                metadata.synchronizeIPTCToXMP()
                try self.guardedWrite(metadata, to: url, context: .descriptive)
        }
    }

    func writeRating(_ rating: StarRating, to urls: [URL]) async throws {
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty else { return }

        let value = rating == .none ? "" : String(rating.rawValue)

        try await forEachFileContinuingPastLoss(urls) { url in
                var metadata = try readMetadata(from: url)
                if value.isEmpty {
                    metadata.xmp?.removeValue(namespace: XMPNamespace.xmp, property: "Rating")
                } else {
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    metadata.xmp?.setValue(.simple(value), namespace: XMPNamespace.xmp, property: "Rating")
                }
                try self.guardedWrite(metadata, to: url, context: .descriptive)
        }
    }

    func writeLabel(_ label: ColorLabel, to urls: [URL]) async throws {
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty else { return }

        let value = label.xmpLabelValue ?? ""

        try await forEachFileContinuingPastLoss(urls) { url in
                var metadata = try readMetadata(from: url)
                if value.isEmpty {
                    metadata.xmp?.removeValue(namespace: XMPNamespace.xmp, property: "Label")
                } else {
                    if metadata.xmp == nil { metadata.xmp = XMPData() }
                    metadata.xmp?.setValue(.simple(value), namespace: XMPNamespace.xmp, property: "Label")
                }
                try self.guardedWrite(metadata, to: url, context: .descriptive)
        }
    }

    func writeOrientation(_ orientation: Int, to urls: [URL]) async throws {
        guard (1...8).contains(orientation) else { return }
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty else { return }

        try await forEachFileContinuingPastLoss(urls) { url in
                var metadata = try readMetadata(from: url)
                let clamped = UInt16(orientation)
                metadata.setOrientation(clamped)
                if metadata.xmp != nil {
                    let value = String(clamped)
                    metadata.xmp?.setValue(.simple(value), namespace: XMPNamespace.tiff, property: "Orientation")
                    metadata.xmp?.setValue(.simple(value), namespace: XMPNamespace.exif, property: "Orientation")
                }
                try self.guardedWrite(metadata, to: url, context: .descriptive)
        }
    }

    func stripIPTCAndXMP(from urls: [URL]) async throws {
        let urls = embeddableURLs(urls)
        guard !urls.isEmpty else { return }

        try await forEachFileContinuingPastLoss(urls) { url in
                var metadata = try readMetadata(from: url)
                metadata.iptc = IPTCData()
                metadata.xmp = nil
                try self.guardedWrite(metadata, to: url, context: .descriptive)
        }
    }

    func copyMetadataToRenderedFile(
        from source: URL,
        to destination: URL,
        bakedCameraRaw: CameraRawSettings?
    ) async throws {
        // This operation reads the source and then atomically replaces the destination.
        // If both URLs identify one file, that second phase can replace the source while
        // another metadata operation still owns it. Reject the invalid call before either
        // file is touched; format-export collision handling should prevent it upstream.
        if filesReferToSameItem(source, destination) {
            throw RenderedMetadataCopySafetyError.sourceAndDestinationAreSameFile(source)
        }

        // Read the source under its own lock so it can't be read mid-write while the user
        // edits the original. Locks are released between the two phases (source and destination
        // are distinct files / keys), which avoids any same-key re-entrancy.
        let sourceMetadata: ImageMetadata
        do {
            sourceMetadata = try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: source)) {
                try readMetadata(from: source)
            }
        } catch {
            swiftExifLog.error(
                "copyMetadataToRenderedFile: read source failed for \(source.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }

        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: destination)) {
            var destMetadata: ImageMetadata
            do {
                destMetadata = try readMetadata(from: destination)
            } catch {
                swiftExifLog.error(
                    "copyMetadataToRenderedFile: read destination failed for \(destination.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }

            // Copy EXIF (technical camera fields + GPS), IPTC, and XMP wholesale, then
            // strip Camera Raw and supersize-to-Standard tags that would mislead viewers
            // about the rendered output. EXIF must be copied here so non-JPEG outputs
            // (JXL/HEIC/AVIF/PNG/TIFF) carry camera metadata — only the JPEG renderer path
            // (writeJPEGWithSourceProperties) bakes EXIF in on its own. The source EXIF is
            // post-processed below: its thumbnail IFD is dropped and orientation normalized.
            destMetadata.exif = sourceMetadata.exif
            destMetadata.iptc = sourceMetadata.iptc
            destMetadata.xmp = sourceMetadata.xmp

            // Drop the entire Adobe Camera Raw namespace and app-private develop keys
            // (layer chain, watermarks, film emulation, anonymizer) the source may have
            // carried — including any live AlreadyApplied="False" marker — so the rendered
            // file starts from a clean develop slate and never re-applies stale effects.
            Self.removeDevelopRecord(from: &destMetadata)

            // Re-emit the develop settings that were baked into the rendered pixels as a
            // crs block marked AlreadyApplied="True". This documents how the image was
            // edited; the True marker means ACR/Bridge — and our own reader (see
            // crsIsAlreadyApplied) — treat the settings as already applied and never
            // re-apply them on top of the baked render. When there were no edits, the crs
            // block stays empty.
            if let baked = bakedCameraRaw, !baked.isEmpty {
                self.embedBakedCameraRaw(baked, sourceURL: source, into: &destMetadata)
            }

            // Stamp the producing application so the export records that it was rendered
            // by this app and version. xmp:CreatorTool is the Adobe/Lightroom convention
            // for "software that produced this rendition"; it does not clobber the
            // camera's original EXIF/TIFF Software string copied above.
            self.stampCreatorTool(into: &destMetadata)

            // Drop the source thumbnail. Keep `destMetadata.iccProfile`: it was parsed from the
            // freshly rendered destination and is the authoritative profile for these pixels.
            // Only EXIF/IPTC/XMP were replaced from `sourceMetadata`, so clearing ICC here would
            // remove the renderer's frozen target-gamut evidence rather than a source profile.
            destMetadata.exif?.ifd1 = nil

            // Drop source blobs that describe the *original* pixels (camera C2PA manifest,
            // Photoshop/DNG private data, embedded previews, XMP thumbnails) and, when the
            // render redacts, where the faces are (region metadata, maker-note previews).
            Self.stripSourceBlobsForRendition(
                &destMetadata, renderRedacts: bakedCameraRaw?.hasActiveRedaction == true)

            // Drop the source's Exif pixel-dimension tags (PixelXDimension/Y,
            // 0xA002/0xA003). They describe the *source* frame and drift from the
            // rendered output whenever a crop was applied, leaving a file whose Exif
            // size contradicts its actual encoded (SOF / container) dimensions.
            // Removing them lets readers fall back to the true rendered size.
            destMetadata.removeExifSubIFDTag(0xA002)
            destMetadata.removeExifSubIFDTag(0xA003)

            // Force orientation to 1 — rendered pixels are already upright.
            destMetadata.setOrientation(1)
            Self.normalizeXMPOrientation(&destMetadata)

            // PNG/HEIC/AVIF/JPEG XL can't carry IPTC-IIM: the writer drops it with only a
            // warning, so an IIM-only source (older cameras/agency files) would lose caption,
            // credit, copyright and keywords. Mirror IIM into XMP for fields the XMP lacks.
            if !Self.containerCarriesIIM(destMetadata) {
                Self.mirrorIIMIntoMissingXMP(&destMetadata)
            }

            do {
                // A segment the JPEG can't hold is a refused copy for this file (reported as an
                // export problem by the caller), never a silently degraded file.
                let warnings: [String]
                do {
                    warnings = try self.guardedWrite(destMetadata, to: destination, context: .export)
                } catch let refusal as EmbeddedMetadataLossRefusal
                            where refusal.segmentKind == "XMP" && !refusal.isRoundTripMismatch
                                && bakedCameraRaw?.isEmpty == false {
                    // The baked develop record (full layer chain, brush masks) is optional: the
                    // edits are already in the pixels. Drop it rather than the descriptive copy;
                    // refuse only if the descriptive XMP still doesn't fit.
                    var slim = destMetadata
                    Self.removeDevelopRecord(from: &slim)
                    warnings = try self.guardedWrite(slim, to: destination, context: .export)
                    swiftExifLog.warning(
                        "copyMetadataToRenderedFile: \(destination.lastPathComponent, privacy: .private(mask: .hash)): baked develop record omitted to fit the JPEG XMP segment"
                    )
                }
                for warning in warnings {
                    swiftExifLog.warning(
                        "copyMetadataToRenderedFile: \(destination.lastPathComponent, privacy: .private(mask: .hash)): \(warning, privacy: .private)"
                    )
                }
            } catch {
                swiftExifLog.error(
                    "copyMetadataToRenderedFile: write failed for \(destination.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
    }

    /// IFD0 tags a rendition keeps from its source: descriptive and technical camera fields
    /// (plus the Exif/GPS sub-IFD pointers, rebuilt by the writer). Everything else in a
    /// source IFD0 is structural (taken from the rendered file) or a source blob: the camera's
    /// C2PA manifest (0xCD41, bound to the unredacted original), Photoshop IRB/layers (0x8649,
    /// 0x935C, with their thumbnails), DNG private data and original raw data, Sony SR2
    /// (0x7200), JPEG thumbnail offsets, SubIFDs, XMP-in-TIFF (XMP is handled separately),
    /// IPTC-NAA and ICC (handled separately), PrintIM and vendor tags.
    nonisolated static let renditionIFD0Allowlist: Set<UInt16> = [
        0x010D, 0x010E, 0x010F, 0x0110,   // DocumentName, ImageDescription, Make, Model
        0x0112,                           // Orientation (normalized to 1 below)
        0x011A, 0x011B, 0x0128,           // X/Y resolution, resolution unit
        0x0131, 0x0132, 0x013B, 0x013C,   // Software, DateTime, Artist, HostComputer
        0x0213,                           // YCbCrPositioning
        0x4746, 0x4749,                   // Rating, RatingPercent
        0x8298,                           // Copyright
        0x8769, 0x8825,                   // Exif / GPS sub-IFD pointers
        0x882A,                           // TimeZoneOffset
        0x9C9B, 0x9C9C, 0x9C9D, 0x9C9E, 0x9C9F,   // XPTitle/Comment/Author/Keywords/Subject
    ]

    /// Exif-technical tags some writers (scanners, older TIFF tools) put in IFD0 instead of
    /// the Exif sub-IFD: exposure, date, lens and similar small values. Blob tags in the range
    /// (MakerNote, ImageSourceData, ICC, IPTC, Photoshop IRB, GeoTIFF, Interop pointer) are
    /// excluded.
    nonisolated static func isRenditionIFD0Tag(_ tag: UInt16) -> Bool {
        if renditionIFD0Allowlist.contains(tag) { return true }
        let excluded: Set<UInt16> = [0x83BB, 0x8649, 0x8773, 0x87AF, 0x87B0, 0x87B1,
                                     0x927C, 0x935C, 0xA005]
        return (0x829A...0xA4FF).contains(tag) && !excluded.contains(tag)
    }

    /// XMP properties that embed images of (or a pointer to the provenance of) the source:
    /// xmp:Thumbnails, Google depth/portrait payloads, and the C2PA provenance link of the
    /// original's manifest.
    nonisolated static let sourceImageXMPProperties: [(namespace: String, property: String)] = [
        (XMPNamespace.xmp, "Thumbnails"),
        ("http://purl.org/dc/terms/", "provenance"),
    ]
    nonisolated static let sourceImageXMPNamespaces: [String] = [
        XMPNamespace.gImage,   // GImage:Data — the unedited primary image of a portrait shot
        XMPNamespace.gDepth,   // GDepth:Data/Confidence — depth maps of the original
        "http://ns.adobe.com/xap/1.0/g/img/",   // xmpGImg (thumbnail payloads)
    ]
    /// Face/person region metadata (MWG, Microsoft Photo, IPTC Extension image regions).
    nonisolated static let regionXMPProperties: [(namespace: String, property: String)] = [
        (XMPNamespace.mwgRegions, "Regions"),
        ("http://ns.microsoft.com/photo/1.2/", "RegionInfo"),
        (XMPNamespace.iptcExt, "ImageRegion"),
    ]

    /// Removes source blobs a rendition must not inherit (see `renditionIFD0Allowlist`,
    /// `sourceImageXMPProperties`). When the render redacts, also drops face/person region
    /// metadata (it publishes where the blurred faces are) and the maker note (several
    /// vendors embed a preview of the unredacted original there).
    nonisolated static func stripSourceBlobsForRendition(_ metadata: inout ImageMetadata, renderRedacts: Bool) {
        if var exif = metadata.exif {
            if let ifd0 = exif.ifd0 {
                let kept = ifd0.entries.filter { isRenditionIFD0Tag($0.tag) }
                if kept.count != ifd0.entries.count {
                    exif.ifd0 = IFD(entries: kept, nextIFDOffset: ifd0.nextIFDOffset)
                }
            }
            if renderRedacts {
                if let exifIFD = exif.exifIFD, exifIFD.hasEntry(for: 0x927C) {
                    exif.exifIFD = exifIFD.removingEntry(for: 0x927C)
                }
                exif.makerNoteIFD = nil
            }
            metadata.exif = exif
        }
        guard var xmp = metadata.xmp else { return }
        for item in sourceImageXMPProperties {
            xmp.removeValue(namespace: item.namespace, property: item.property)
        }
        for namespace in sourceImageXMPNamespaces {
            xmp.removeAll(namespace: namespace)
        }
        if renderRedacts {
            for item in regionXMPProperties {
                xmp.removeValue(namespace: item.namespace, property: item.property)
            }
            for property in AnonymizerXMP.propertyNames {
                xmp.removeValue(namespace: aaphotoNamespace, property: property)
            }
        }
        metadata.xmp = xmp
    }

    /// Removes the Camera Raw namespace and the app-private develop keys (layer chain,
    /// watermarks, anonymizer, film emulation) from a packet.
    nonisolated static func removeDevelopRecord(from metadata: inout ImageMetadata) {
        metadata.xmp?.removeAll(namespace: crsNamespace)
        for property in ["GlobalLayerIndex", "LayerOrder", "WatermarkLayers",
                         "EmbeddedRedactionsReviewed", "GlobalDensity", "HighlightReconstruction",
                         "RAWDecodeProfile", "FilmGrain", "FilmGrainCoarseness",
                         "FilmHalation", "FilmBloom", "FilmVignette", "FilmEdgeBlur"]
            + AnonymizerXMP.propertyNames {
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: property)
        }
    }

    /// `setOrientation` only touches EXIF. The source XMP is copied wholesale, and the app's
    /// own rotate (like Lightroom/Bridge) also records `tiff:Orientation` and
    /// `exif:Orientation` there; left as-is, XMP-honoring readers would rotate the upright
    /// rendered pixels a second time. Reset whichever carriers the copied packet has to 1.
    nonisolated static func normalizeXMPOrientation(_ metadata: inout ImageMetadata) {
        guard var xmp = metadata.xmp else { return }
        var changed = false
        for namespace in [XMPNamespace.tiff, XMPNamespace.exif]
        where xmp.value(namespace: namespace, property: "Orientation") != nil {
            xmp.setValue(.simple("1"), namespace: namespace, property: "Orientation")
            changed = true
        }
        if changed { metadata.xmp = xmp }
    }

    nonisolated static func containerCarriesIIM(_ metadata: ImageMetadata) -> Bool {
        metadata.format.metadataCapabilities[.iptcIIM].write == .directlyWritable
    }

    /// Fill-only IIM → XMP mirror using the library's standard IIM↔XMP mapping. A value the
    /// XMP already carries is never overwritten (XMP is the modern, usually richer record);
    /// only properties the XMP lacks are taken from IIM. Object Name is mirrored to dc:title
    /// here because, in a container without IIM, there is nowhere else for it to survive.
    nonisolated static func mirrorIIMIntoMissingXMP(_ metadata: inout ImageMetadata) {
        var scratch = metadata
        scratch.synchronizeIPTCToXMP(options: IPTCXMPSynchronizationOptions(titlePolicy: .mirrorObjectName))
        guard let synced = scratch.xmp else { return }
        var xmp = metadata.xmp ?? XMPData()
        var changed = false
        for mapping in XMPNamespace.iimToXMP.values {
            guard xmp.value(namespace: mapping.namespace, property: mapping.property) == nil,
                  let value = synced.value(namespace: mapping.namespace, property: mapping.property) else { continue }
            xmp.setValue(value, namespace: mapping.namespace, property: mapping.property)
            changed = true
        }
        if changed { metadata.xmp = xmp }
    }

    private func filesReferToSameItem(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.standardizedFileURL
        let right = rhs.standardizedFileURL
        if left.path == right.path { return true }

        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        let leftID = try? left.resourceValues(forKeys: keys).fileResourceIdentifier
        let rightID = try? right.resourceValues(forKeys: keys).fileResourceIdentifier
        guard let leftID, let rightID else { return false }
        return (leftID as AnyObject).isEqual(rightID)
    }

    // MARK: - Private Helpers

    /// Rehash after serialization without yielding before publication. The stat/hash/stat
    /// check rejects concurrent source drift; rooted descriptor publication remains separate.
    private func validatePrimarySource(_ expected: SourceImageRevision, at url: URL) throws {
        let io = SourceImageRevisionCaptureIO.system
        let canonical = io.canonicalURL(url)
        guard canonical == expected.canonicalURL else { throw MetadataFieldMutationConflict() }
        let before = try io.snapshot(canonical)
        let digest = try io.hash(canonical).lowercaseHexString
        let after = try io.snapshot(canonical)
        try Task.checkCancellation()
        guard before.matches(after), digest == expected.sha256 else { throw MetadataFieldMutationConflict() }
    }

    /// Stage the library's complete serialization before checking retained authority. Keeping
    /// the original extension preserves its proprietary-RAW refusal even for a renamed container.
    /// Publication uses the same Foundation replacement and metadata preservation as the library.
    /// This remains path-based; it does not grant descriptor-anchored root authority.
    private func publishPrimaryMetadata(_ metadata: ImageMetadata, to url: URL,
        verifiesTechnical: Bool = false, context: EmbeddedMetadataLossRefusal.Context = .descriptive,
        beforePublication: () throws -> Void) throws {
        let manager = FileManager.default
        let values = try url.resourceValues(forKeys: [.isHiddenKey, .creationDateKey])
        let isHidden = values.isHidden ?? url.lastPathComponent.hasPrefix(".")
        let stagingDirectory = url.deletingLastPathComponent().appendingPathComponent(
            ".aagedal_primary_\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stagingDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stagingDirectory) }
        let stagedURL = stagingDirectory.appendingPathComponent(url.lastPathComponent)
        // The public writer retains its content-based RAW safety guard and default atomic
        // staging semantics. Its destination is private staging, never the admitted photo.
        var options = ImageMetadata.WriteOptions.default
        if let creationDate = values.creationDate { options.fileCreationDate = .set(creationDate) }
        let warnings = try metadata.write(to: stagedURL, options: options)
        // Never publish a degraded file: a dropped (oversized) segment, or a staged result whose
        // XMP packet or develop block doesn't match what was intended, is refused here, before
        // the original is touched.
        if let loss = warnings.first(where: EmbeddedMetadataLossRefusal.isLossWarning) {
            throw EmbeddedMetadataLossRefusal(imageURL: url, detail: loss, context: context)
        }
        if metadata.xmp != nil || verifiesTechnical {
            let staged = try readMetadata(from: stagedURL)
            if metadata.xmp != nil, staged.xmp == nil {
                throw EmbeddedMetadataLossRefusal(imageURL: url, detail: "Dropped oversized XMP segment",
                    context: context)
            }
            if verifiesTechnical, Self.technicalXMP(staged.xmp) != Self.technicalXMP(metadata.xmp)
                || staged.exif?.orientation != metadata.exif?.orientation {
                throw EmbeddedMetadataLossRefusal(imageURL: url, detail: "staged read-back differs",
                    context: context, isRoundTripMismatch: true)
            }
        }
        try beforePublication()
        _ = try manager.replaceItemAt(url, withItemAt: stagedURL)
        // Best-effort filesystem attribute preservation after the atomic replacement has already
        // committed. Volumes such as SMB/NFS or exFAT may reject hidden-flag or birthtime updates;
        // throwing here would falsely report a committed primary save as failed.
        var installedURL = url
        var visibility = URLResourceValues()
        visibility.isHidden = isHidden
        do {
            try installedURL.setResourceValues(visibility)
        } catch {
            swiftExifLog.warning("Post-replace visibility restore failed for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
        if let creationDate = values.creationDate {
            do {
                try manager.setAttributes([.creationDate: creationDate], ofItemAtPath: url.path)
            } catch {
                swiftExifLog.warning("Post-replace creationDate restore failed for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func writeFieldsToFile(
        _ fields: [MetadataFieldKey: String],
        structuredData: StructuredWriteData,
        url: URL,
        source: ImageMetadata? = nil,
        completeEditorial: IPTCMetadata? = nil,
        synchronizesIPTC: Bool = true,
        verifyPrimaryTechnical: Bool = false,
        lossContext: EmbeddedMetadataLossRefusal.Context = .descriptive,
        beforePublication: (() throws -> Void)? = nil
    ) throws {
        var metadata = try source ?? readMetadata(from: url)

        // Adobe-faithful develop write: ACR replaces the file's whole crs block
        // with its live state on save, dropping settings it isn't carrying —
        // otherwise stale baked globals (Texture, vignette, HSL, …) left from a
        // previously-exported JPEG survive next to AlreadyApplied="False" and
        // ACR re-applies them on top of our render. Callers opt in only when
        // the write carries the complete develop state. The crs-content check
        // keeps a save that carries no develop state at all (e.g. captioning an
        // image whose crs block we couldn't model) from wiping the block.
        let writesCameraRaw = fields.keys.contains(where: \.isCameraRawField)
            || structuredData.toneCurve != nil || structuredData.masks != nil
            || structuredData.watermarkLayers != nil
            || structuredData.hslAdjustments != nil
            || structuredData.unparsedMaskCorrections?.isEmpty == false
        if structuredData.replaceCameraRawBlock && writesCameraRaw {
            metadata.xmp?.removeAll(namespace: crsNamespace)
            // Our private global-position tag tracks develop state — clear it with the block
            // so a reset/replace can't leave a stale GlobalLayerIndex/LayerOrder/watermark
            // set behind.
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "GlobalLayerIndex")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "LayerOrder")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "WatermarkLayers")
            for property in AnonymizerXMP.propertyNames {
                metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: property)
            }
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "GlobalDensity")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "HighlightReconstruction")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "RAWDecodeProfile")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmGrain")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmGrainCoarseness")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmHalation")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmBloom")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmVignette")
            metadata.xmp?.removeValue(namespace: aaphotoNamespace, property: "FilmEdgeBlur")
        }

        // GPS coordinates are paired: SwiftExif's setGPS takes both at once and
        // derives the N/S and E/W refs from the *sign* of each value. Callers
        // (see IPTCMetadata.toWriteFields) store the magnitude in .gpsLatitude/
        // .gpsLongitude and the hemisphere in the paired *Ref field, so we must
        // re-apply the ref sign here — otherwise southern/western coordinates
        // (e.g. anywhere in the Americas) get written flipped to N/E.
        let latString = fields[.gpsLatitude]
        let lonString = fields[.gpsLongitude]
        let bothCleared = (latString?.isEmpty ?? false) && (lonString?.isEmpty ?? false)
        if let latString, let lonString, !latString.isEmpty, !lonString.isEmpty,
           let latMagnitude = Double(latString), let lonMagnitude = Double(lonString) {
            let lat = applyHemisphere(latMagnitude, ref: fields[.gpsLatitudeRef], negativeRef: "S")
            let lon = applyHemisphere(lonMagnitude, ref: fields[.gpsLongitudeRef], negativeRef: "W")
            metadata.setGPS(latitude: lat, longitude: lon)
        } else if bothCleared {
            // `SwiftMediaMetadata.removeGPS()` calls `stripGPS()`, which clears
            // `Iptc4xmpCore:Location` (sublocation) and leaves XMP `exif:GPS*` keys behind.
            // Preserve sublocation and clear all XMP GPS properties explicitly.
            let preservedSublocation = metadata.xmp?.value(namespace: XMPNamespace.iptcCore, property: "Location")
            metadata.removeGPS()
            if let preservedSublocation {
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(preservedSublocation, namespace: XMPNamespace.iptcCore, property: "Location")
            }
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSLatitude")
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSLongitude")
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSLatitudeRef")
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSLongitudeRef")
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSAltitude")
            metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "GPSAltitudeRef")
        }

        let listValues = structuredData.listValues ?? completeEditorial.map { EditorialListWriteData(metadata: $0) }
        for (key, value) in fields {
            // GPS handled above; refs are derived in setGPS.
            switch key {
            case .gpsLatitude, .gpsLongitude, .gpsLatitudeRef, .gpsLongitudeRef:
                continue
            default:
                applyField(key: key, value: value, metadata: &metadata, listValues: listValues?[key])
            }
        }

        if let tc = structuredData.toneCurve {
            applyToneCurves(tc, metadata: &metadata)
        }

        // Develop paste merges against this file's own develop state (see `mergesLayersForPaste`).
        let pasteMergeBase: CameraRawSettings? = structuredData.mergesLayersForPaste && !structuredData.replaceCameraRawBlock
            ? iptcMetadataFromDict(metadata.asMetadataDict(fileURL: url)).cameraRaw
            : nil
        if structuredData.mergesLayersForPaste, !structuredData.replaceCameraRawBlock {
            var copied = CameraRawSettings()
            copied.localAdjustments = structuredData.masks
            copied.watermarkLayers = structuredData.watermarkLayers
            copied.layerOrder = structuredData.layerOrder
            copied.unparsedMaskCorrections = structuredData.unparsedMaskCorrections
            let existing = pasteMergeBase
            let merged = (existing ?? CameraRawSettings()).pastingLayers(
                from: copied, maskIdentity: .keepUnlessTaken, watermarkIdentity: .keepUnlessTaken
            ).settings
            if merged.localAdjustments != existing?.localAdjustments
                || merged.watermarkLayers != existing?.watermarkLayers
                || merged.layerOrder != existing?.layerOrder
                || merged.unparsedMaskCorrections != existing?.unparsedMaskCorrections {
                applyLayerChain(masks: merged.localAdjustments ?? [], watermarks: merged.watermarkLayers ?? [],
                                layerOrder: merged.layerOrder,
                                preserved: merged.unparsedMaskCorrections ?? [], metadata: &metadata)
            }
        } else if structuredData.masks != nil || structuredData.watermarkLayers != nil
            || structuredData.unparsedMaskCorrections?.isEmpty == false {
            applyLayerChain(masks: structuredData.masks ?? [], watermarks: structuredData.watermarkLayers ?? [],
                            layerOrder: structuredData.layerOrder,
                            preserved: structuredData.unparsedMaskCorrections ?? [], metadata: &metadata)
        }

        if let hsl = structuredData.hslAdjustments {
            applyHSL(hsl, metadata: &metadata)
        }

        if let anon = structuredData.anonymizer {
            // A paste never turns off or weakens the file's own global Anonymizer.
            let effective = structuredData.mergesLayersForPaste
                ? AnonymizerSettings.atLeastAsStrong(target: pasteMergeBase?.anonymizer, incoming: anon) ?? anon
                : anon
            applyAnonymizer(effective, metadata: &metadata)
        }

        if let editorial = structuredData.editorial {
            var xmp = metadata.xmp ?? XMPData()
            XMPDataBuilder.applyStructuredEditorial(editorial, into: &xmp)
            metadata.xmp = xmp
        }

        // After a block replacement that carries settings, re-stamp the edited
        // markers: applyMasks sets them only when masks exist, and Bridge/ACR
        // treat a crs block without an EXPLICIT AlreadyApplied="False" as not
        // edited (absence is not enough; verified against ACR 18.3.2). A fully
        // cleared block (develop reset) stays empty — no markers, no badge.
        if structuredData.replaceCameraRawBlock, writesCameraRaw,
           let xmp = metadata.xmp, !xmp.properties(in: crsNamespace).isEmpty {
            metadata.xmp?.setValue(.simple("False"), namespace: crsNamespace, property: "AlreadyApplied")
            metadata.xmp?.setValue(.simple("234881024"), namespace: crsNamespace, property: "CompatibleVersion")
        }

        // Version 3 preserves dc:title, scalar editorial roles, and full Date Created precision
        // while synchronizing the legacy IIM carrier into XMP. A develop-only write leaves the
        // file's descriptive carriers exactly as they were.
        if synchronizesIPTC { metadata.synchronizeIPTCToXMP() }

        if let completeEditorial {
            // Canonical typed arrays avoid the comma-delimited legacy IIM transport. Preserve
            // both orientation carriers and all CRS/opaque properties during this editorial write.
            var xmp = metadata.xmp ?? XMPData()
            let tiffOrientation = xmp.simpleValue(namespace: XMPNamespace.tiff, property: "Orientation")
            let exifOrientation = xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
            XMPDataBuilder.applyDescriptive(completeEditorial, into: &xmp)
            for (namespace, value) in [(XMPNamespace.tiff, tiffOrientation), (XMPNamespace.exif, exifOrientation)] {
                if let value { xmp.setValue(.simple(value), namespace: namespace, property: "Orientation") }
                else { xmp.removeValue(namespace: namespace, property: "Orientation") }
            }
            metadata.xmp = xmp
        }

        if let beforePublication {
            // The staged file is verified before it replaces the original (see
            // publishPrimaryMetadata), so the installed file needs no second read-back.
            try publishPrimaryMetadata(metadata, to: url, verifiesTechnical: verifyPrimaryTechnical,
                context: lossContext, beforePublication: beforePublication)
            return
        }
        try guardedWrite(metadata, to: url, context: lossContext)
        if verifyPrimaryTechnical {
            let actual = try readMetadata(from: url)
            guard Self.technicalXMP(actual.xmp) == Self.technicalXMP(metadata.xmp), actual.exif?.orientation == metadata.exif?.orientation else {
                throw PrimaryDevelopWriteError(message: String(localized: "The image's written Develop settings could not be verified. The captured edit remains retained."))
            }
        }
    }

    /// Re-applies an EXIF hemisphere ref onto a coordinate magnitude. Callers split a
    /// signed coordinate into a positive magnitude plus a `*Ref` field ("N"/"S", "E"/"W");
    /// `setGPS` wants the sign back. When the ref is missing we trust the value's own sign
    /// so a directly-signed value still round-trips.
    private func applyHemisphere(_ magnitude: Double, ref: String?, negativeRef: String) -> Double {
        guard let ref = ref?.trimmingCharacters(in: .whitespaces), !ref.isEmpty else {
            return magnitude
        }
        return ref.caseInsensitiveCompare(negativeRef) == .orderedSame ? -abs(magnitude) : abs(magnitude)
    }

    /// Apply a single field to the metadata.
    private func applyField(key: MetadataFieldKey, value: String, metadata: inout ImageMetadata,
                            listValues: [String]? = nil) {
        let isEmpty = value.isEmpty

        switch key {
        // IPTC fields — set on IPTC, syncIPTCToXMP fills XMP.
        //
        // On clear we must ALSO remove the mirrored XMP property: `syncIPTCToXMP`
        // only ever *sets* XMP from a present IPTC value (never unsets), so removing
        // the IPTC entry alone leaves the old XMP value behind — and readers that
        // prefer XMP (ours does) would resurrect the field the user just cleared.
        case .headline:
            if isEmpty {
                metadata.iptc.removeAll(for: .headline)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Headline")
            } else {
                metadata.iptc.headline = value
            }

        case .description:
            if isEmpty {
                metadata.iptc.removeAll(for: .captionAbstract)
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "description")
            } else {
                metadata.iptc.caption = value
            }

        case .subject:
            let keywords = listValues ?? (isEmpty ? [] : value.components(separatedBy: ", "))
            metadata.iptc.removeAll(for: .keywords)
            metadata.iptc.keywords = keywords
            if keywords.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "subject")
            }

        case .creator:
            if isEmpty {
                metadata.iptc.removeAll(for: .byline)
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "creator")
            } else {
                metadata.iptc.bylines = IPTCMetadata.creators(fromTransportValue: value)
            }

        case .creatorJobTitle:
            if isEmpty {
                metadata.iptc.removeAll(for: .bylineTitle)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "AuthorsPosition")
            } else {
                metadata.iptc.bylineTitle = value
            }

        case .descriptionWriter:
            if isEmpty {
                metadata.iptc.removeAll(for: .writerEditor)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "CaptionWriter")
            } else {
                metadata.iptc.writerEditor = value
            }

        case .credit:
            if isEmpty {
                metadata.iptc.removeAll(for: .credit)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Credit")
            } else {
                metadata.iptc.credit = value
            }

        case .rights:
            if isEmpty {
                metadata.iptc.removeAll(for: .copyrightNotice)
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "rights")
            } else {
                metadata.iptc.copyright = value
            }

        case .rightsUsageTerms:
            setXMPField(
                &metadata,
                namespace: XMPDataBuilder.xmpRightsNamespace,
                property: "UsageTerms",
                value: isEmpty ? nil : .langAlternative(value)
            )

        case .webStatementOfRights:
            setXMPField(
                &metadata,
                namespace: XMPDataBuilder.xmpRightsNamespace,
                property: "WebStatement",
                value: isEmpty ? nil : .simple(value)
            )

        case .digitalImageGUID:
            setXMPField(
                &metadata,
                namespace: XMPNamespace.iptcExt,
                property: "DigImageGUID",
                value: isEmpty ? nil : .simple(value)
            )

        case .imageSupplierImageID:
            setXMPField(
                &metadata,
                namespace: XMPNamespace.plus,
                property: "ImageSupplierImageID",
                value: isEmpty ? nil : .simple(value)
            )
            metadata.xmp?.removeValue(
                namespace: XMPNamespace.iptcExt,
                property: "ImageSupplierImageID"
            )

        case .imageSupplier:
            if metadata.xmp == nil { metadata.xmp = XMPData() }
            if var xmp = metadata.xmp {
                let suppliers: [EditorialImageSupplier]
                if isEmpty {
                    suppliers = []
                } else if let decoded = EditorialImageSupplier.values(fromCanonicalJSONString: value) {
                    suppliers = decoded
                } else {
                    // The low-level key is structured JSON, never delimiter text. A malformed
                    // payload must not acquire clear semantics.
                    break
                }
                XMPDataBuilder.applyImageSuppliers(suppliers, into: &xmp)
                metadata.xmp = xmp
            }

        case .transmissionReference:
            if isEmpty {
                metadata.iptc.removeAll(for: .originalTransmissionReference)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "TransmissionReference")
            } else {
                metadata.iptc.jobId = value
            }

        case .dateCreated:
            if isEmpty {
                metadata.iptc.removeAll(for: .dateCreated)
                metadata.iptc.removeAll(for: .timeCreated)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "DateCreated")
            } else {
                let parsed = try? EditorialDateCreated(parsing: value)
                metadata.iptc.dateCreated = parsed?.iimDateValue
                metadata.iptc.timeCreated = parsed?.iimTimeValue
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(
                    .simple(value),
                    namespace: XMPNamespace.photoshop,
                    property: "DateCreated"
                )
            }

        case .city:
            if isEmpty {
                metadata.iptc.removeAll(for: .city)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "City")
            } else {
                metadata.iptc.city = value
            }

        case .sublocation:
            if isEmpty {
                metadata.iptc.removeAll(for: .sublocation)
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcCore, property: "Location")
            } else {
                metadata.iptc.sublocation = value
            }

        case .provinceState:
            if isEmpty {
                metadata.iptc.removeAll(for: .provinceState)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "State")
            } else {
                metadata.iptc.provinceState = value
            }

        case .country:
            if isEmpty {
                metadata.iptc.removeAll(for: .countryPrimaryLocationName)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Country")
            } else {
                metadata.iptc.countryName = value
            }

        case .countryCode:
            if isEmpty {
                metadata.iptc.removeAll(for: .countryPrimaryLocationCode)
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcCore, property: "CountryCode")
            } else {
                metadata.iptc.countryCode = ISO3166Country.normalizedAlpha3(value)
            }

        case .urgency:
            if isEmpty {
                metadata.iptc.removeAll(for: .urgency)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Urgency")
            } else if let urgency = Int(value) {
                metadata.iptc.urgency = urgency
                setXMPField(
                    &metadata,
                    namespace: XMPNamespace.photoshop,
                    property: "Urgency",
                    value: .simple(String(urgency))
                )
            }

        case .instructions:
            if isEmpty {
                metadata.iptc.removeAll(for: .specialInstructions)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Instructions")
            } else {
                metadata.iptc.specialInstructions = value
            }

        case .source:
            if isEmpty {
                metadata.iptc.removeAll(for: .source)
                metadata.xmp?.removeValue(namespace: XMPNamespace.photoshop, property: "Source")
            } else {
                metadata.iptc.source = value
            }

        // XMP-only fields
        case .extendedDescription:
            setXMPField(&metadata, namespace: XMPNamespace.iptcCore, property: "ExtDescrAccessibility",
                        value: isEmpty ? nil : .langAlternative(value))

        case .personInImage:
            let persons = listValues ?? (isEmpty ? [] : value.components(separatedBy: ", "))
            if persons.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcExt, property: "PersonInImage")
            } else {
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(.array(persons), namespace: XMPNamespace.iptcExt, property: "PersonInImage")
            }

        case .organisationInImageName:
            setXMPListField(
                &metadata,
                namespace: XMPNamespace.iptcExt,
                property: "OrganisationInImageName",
                commaSeparatedValue: value,
                typedValues: listValues
            )

        case .organisationInImageCode:
            setXMPListField(
                &metadata,
                namespace: XMPNamespace.iptcExt,
                property: "OrganisationInImageCode",
                commaSeparatedValue: value,
                typedValues: listValues
            )

        case .scene:
            setXMPListField(
                &metadata,
                namespace: XMPNamespace.iptcCore,
                property: "Scene",
                commaSeparatedValue: value,
                normalize: IPTCSceneCode.normalizedValue
            )

        case .subjectCode:
            let values = IPTCSubjectCode.normalizedValues(
                value.components(separatedBy: ",")
            )
            metadata.iptc.removeAll(for: .subjectReference)
            if values.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcCore, property: "SubjectCode")
            } else {
                try? metadata.iptc.setValues(values.map(IPTCSubjectCode.iimValue), for: .subjectReference)
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(
                    .array(values),
                    namespace: XMPNamespace.iptcCore,
                    property: "SubjectCode"
                )
            }

        case .mediaTopic:
            if isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcExt, property: "AboutCvTerm")
            }

        case .genre:
            if isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcExt, property: "Genre")
            }

        case .digitalSourceType:
            setXMPField(&metadata, namespace: XMPNamespace.iptcExt, property: "DigitalSourceType",
                        value: isEmpty ? nil : .simple(value))

        case .event:
            setXMPField(&metadata, namespace: XMPNamespace.iptcExt, property: "Event",
                        value: isEmpty ? nil : .langAlternative(value))

        case .xmpTitle:
            setXMPField(&metadata, namespace: XMPNamespace.dc, property: "title",
                        value: isEmpty ? nil : .langAlternative(value))

        case .rating:
            setXMPField(&metadata, namespace: XMPNamespace.xmp, property: "Rating",
                        value: isEmpty ? nil : .simple(value))

        case .label:
            setXMPField(&metadata, namespace: XMPNamespace.xmp, property: "Label",
                        value: isEmpty ? nil : .simple(value))

        // EXIF IFD: orientation (also keep XMP tiff/exif Orientation synchronized when present)
        case .orientation:
            if isEmpty {
                metadata.resetOrientation()
                metadata.xmp?.removeValue(namespace: XMPNamespace.tiff, property: "Orientation")
                metadata.xmp?.removeValue(namespace: XMPNamespace.exif, property: "Orientation")
            } else if let parsed = Int(value) {
                let clamped = UInt16(clamping: parsed)
                metadata.setOrientation(clamped)
                if metadata.xmp != nil {
                    let text = String(clamped)
                    metadata.xmp?.setValue(.simple(text), namespace: XMPNamespace.tiff, property: "Orientation")
                    metadata.xmp?.setValue(.simple(text), namespace: XMPNamespace.exif, property: "Orientation")
                }
            }

        // GPS coordinates are handled in `writeFieldsToFile` (paired write
        // via `setGPS`); these cases should never be reached but are here
        // to keep the switch exhaustive.
        case .gpsLatitude, .gpsLongitude, .gpsLatitudeRef, .gpsLongitudeRef:
            break

        // Camera Raw simple fields
        case .crsVersion: setCRSField(&metadata, property: "Version", value: value)
        case .crsProcessVersion: setCRSField(&metadata, property: "ProcessVersion", value: value)
        case .crsWhiteBalance: setCRSField(&metadata, property: "WhiteBalance", value: value)
        case .crsTemperature: setCRSField(&metadata, property: "Temperature", value: value)
        case .crsTint: setCRSField(&metadata, property: "Tint", value: value)
        case .crsIncrementalTemperature: setCRSField(&metadata, property: "IncrementalTemperature", value: value)
        case .crsIncrementalTint: setCRSField(&metadata, property: "IncrementalTint", value: value)
        case .crsExposure2012: setCRSField(&metadata, property: "Exposure2012", value: value)
        case .crsContrast2012: setCRSField(&metadata, property: "Contrast2012", value: value)
        case .crsHighlights2012: setCRSField(&metadata, property: "Highlights2012", value: value)
        case .crsShadows2012: setCRSField(&metadata, property: "Shadows2012", value: value)
        case .crsWhites2012: setCRSField(&metadata, property: "Whites2012", value: value)
        case .crsBlacks2012: setCRSField(&metadata, property: "Blacks2012", value: value)
        case .crsSaturation: setCRSField(&metadata, property: "Saturation", value: value)
        case .crsVibrance: setCRSField(&metadata, property: "Vibrance", value: value)
        case .crsSharpness: setCRSField(&metadata, property: "Sharpness", value: value)
        case .crsClarity2012: setCRSField(&metadata, property: "Clarity2012", value: value)
        case .crsDehaze: setCRSField(&metadata, property: "Dehaze", value: value)
        case .crsHasSettings: setCRSField(&metadata, property: "HasSettings", value: value)
        case .crsCropTop: setCRSField(&metadata, property: "CropTop", value: value)
        case .crsCropLeft: setCRSField(&metadata, property: "CropLeft", value: value)
        case .crsCropBottom: setCRSField(&metadata, property: "CropBottom", value: value)
        case .crsCropRight: setCRSField(&metadata, property: "CropRight", value: value)
        case .crsCropAngle: setCRSField(&metadata, property: "CropAngle", value: value)
        case .crsHasCrop: setCRSField(&metadata, property: "HasCrop", value: value)
        case .crsCropConstrainToWarp: setCRSField(&metadata, property: "CropConstrainToWarp", value: value)
        case .crsCropConstrainToUnitSquare: setCRSField(&metadata, property: "CropConstrainToUnitSquare", value: value)
        case .crsHDREditMode: setCRSField(&metadata, property: "HDREditMode", value: value)
        case .crsHDRMaxValue: setCRSField(&metadata, property: "HDRMaxValue", value: value)
        case .crsSDRBrightness: setCRSField(&metadata, property: "SDRBrightness", value: value)
        case .crsSDRContrast: setCRSField(&metadata, property: "SDRContrast", value: value)
        case .crsSDRClarity: setCRSField(&metadata, property: "SDRClarity", value: value)
        case .crsSDRHighlights: setCRSField(&metadata, property: "SDRHighlights", value: value)
        case .crsSDRShadows: setCRSField(&metadata, property: "SDRShadows", value: value)
        case .crsSDRWhites: setCRSField(&metadata, property: "SDRWhites", value: value)
        case .crsSDRBlend: setCRSField(&metadata, property: "SDRBlend", value: value)
        case .crsToneCurveName2012: setCRSField(&metadata, property: "ToneCurveName2012", value: value)
        case .aaphotoGlobalDensity:
            setXMPField(
                &metadata,
                namespace: aaphotoNamespace,
                property: "GlobalDensity",
                value: isEmpty ? nil : .simple(value)
            )
        case .aaphotoHighlightReconstruction:
            setXMPField(
                &metadata,
                namespace: aaphotoNamespace,
                property: "HighlightReconstruction",
                value: isEmpty ? nil : .simple(value)
            )
        case .aaphotoRAWDecodeProfile:
            setXMPField(
                &metadata,
                namespace: aaphotoNamespace,
                property: "RAWDecodeProfile",
                value: isEmpty ? nil : .simple(value)
            )
        case .aaphotoFilmGrain:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmGrain",
                        value: isEmpty ? nil : .simple(value))
        case .aaphotoFilmGrainCoarseness:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmGrainCoarseness",
                        value: isEmpty ? nil : .simple(value))
        case .aaphotoFilmHalation:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmHalation",
                        value: isEmpty ? nil : .simple(value))
        case .aaphotoFilmBloom:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmBloom",
                        value: isEmpty ? nil : .simple(value))
        case .aaphotoFilmVignette:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmVignette",
                        value: isEmpty ? nil : .simple(value))
        case .aaphotoFilmEdgeBlur:
            setXMPField(&metadata, namespace: aaphotoNamespace, property: "FilmEdgeBlur",
                        value: isEmpty ? nil : .simple(value))
        }
    }

    /// Mutate `metadata.xmp` in place, creating an empty `XMPData` first if absent — the bridge for
    /// calling the shared `XMPDataBuilder` (which works on `inout XMPData`) from the engine, whose
    /// `xmp` is optional.
    private func mutateXMP(_ metadata: inout ImageMetadata, _ body: (inout XMPData) -> Void) {
        var xmp = metadata.xmp ?? XMPData()
        body(&xmp)
        metadata.xmp = xmp
    }

    /// Apply tone curves as XMP-crs array values — shared with the `.xmp` sidecar writer via
    /// `XMPDataBuilder` so the two stores can't drift.
    private func applyToneCurves(_ tc: ToneCurve, metadata: inout ImageMetadata) {
        mutateXMP(&metadata) { XMPDataBuilder.applyToneCurves(tc, into: &$0) }
    }

    /// Write the local-mask block in render-stack order plus the app-private
    /// `aaphoto:GlobalLayerIndex` for the global node's position — shared with the `.xmp` sidecar
    /// writer via `XMPDataBuilder` (one implementation of the `MaskGroupBasedCorrections` nesting).
    private func applyLayerChain(masks: [MaskAdjustment], watermarks: [WatermarkLayer] = [], layerOrder: [LayerRef]?, preserved: [PreservedMaskCorrection] = [], metadata: inout ImageMetadata) {
        mutateXMP(&metadata) { XMPDataBuilder.applyLayerChain(masks: masks, watermarks: watermarks, layerOrder: layerOrder, preserved: preserved, into: &$0) }
    }

    /// Apply per-color HSL adjustments as simple XMP-crs properties
    /// (`HueAdjustmentRed`, `SaturationAdjustmentAqua`, …). Field content comes
    /// from the shared `encodeHSLAdjustments` (also used by the .xmp sidecar
    /// writer) so the embedded-file and sidecar HSL encodings stay identical.
    private func applyHSL(_ hsl: HSLAdjustments, metadata: inout ImageMetadata) {
        let encoded = encodeHSLAdjustments(hsl)
        guard !encoded.isEmpty else { return }
        if metadata.xmp == nil { metadata.xmp = XMPData() }
        for (name, value) in encoded {
            metadata.xmp?.setValue(.simple(value), namespace: crsNamespace, property: name)
        }
    }

    /// Apply the global Anonymizer redaction settings as app-private XMP — shared with the
    /// `.xmp` sidecar writer via `XMPDataBuilder` so the two stores can't drift.
    private func applyAnonymizer(_ anon: AnonymizerSettings, metadata: inout ImageMetadata) {
        mutateXMP(&metadata) { XMPDataBuilder.applyAnonymizer(anon, into: &$0) }
    }

    /// Set an XMP field, creating XMPData if needed. Pass nil value to remove.
    private func setXMPField(_ metadata: inout ImageMetadata, namespace: String, property: String, value: XMPValue?) {
        if let value {
            if metadata.xmp == nil { metadata.xmp = XMPData() }
            metadata.xmp?.setValue(value, namespace: namespace, property: property)
        } else {
            metadata.xmp?.removeValue(namespace: namespace, property: property)
        }
    }

    /// Set a Camera Raw Settings (XMP-crs) field.
    private func setCRSField(_ metadata: inout ImageMetadata, property: String, value: String) {
        if value.isEmpty {
            metadata.xmp?.removeValue(namespace: crsNamespace, property: property)
        } else {
            if metadata.xmp == nil { metadata.xmp = XMPData() }
            metadata.xmp?.setValue(.simple(value), namespace: crsNamespace, property: property)
        }
    }

    /// Re-emit the develop settings baked into a rendered export as a crs block marked
    /// `AlreadyApplied="True"`. Reuses the same simple-field / tone-curve / mask writers as
    /// a live develop write, then overrides the marker to True (the live writers stamp
    /// "False"). The caller is expected to have cleared the crs namespace first.
    private func embedBakedCameraRaw(
        _ settings: CameraRawSettings,
        sourceURL: URL,
        into metadata: inout ImageMetadata
    ) {
        // When the render redacts, omit global and mask Anonymizer entries so the exported
        // XMP never publishes exact blurred face coordinates or redaction parameters.
        var record = settings
        if settings.hasActiveRedaction {
            record.anonymizer = nil
            if let masks = record.localAdjustments {
                let nonRedacting = masks.filter { !($0.enabled && $0.anonymizer?.isEmpty == false) }
                let keptIDs = Set(nonRedacting.map(\.id))
                record.localAdjustments = nonRedacting.isEmpty ? nil : nonRedacting
                if let order = record.layerOrder {
                    let filteredOrder = order.filter { ref in
                        if case .mask(let id) = ref { return keptIDs.contains(id) }
                        return true
                    }
                    record.layerOrder = filteredOrder.isEmpty ? nil : filteredOrder
                }
            }
        }
        guard !record.isEmpty else { return }

        let fields = record.developWriteFields(imageAspect: { ImagePixelAspect.aspect(at: sourceURL) })
        for (key, value) in fields {
            applyField(key: key, value: value, metadata: &metadata)
        }
        if let tc = record.toneCurve, !tc.isEmpty {
            applyToneCurves(tc, metadata: &metadata)
        }
        if record.localAdjustments?.isEmpty == false || record.watermarkLayers?.isEmpty == false {
            applyLayerChain(masks: record.localAdjustments ?? [], watermarks: record.watermarkLayers ?? [],
                            layerOrder: record.layerOrder, metadata: &metadata)
        }
        if let hsl = record.hslAdjustments, !hsl.isEmpty {
            applyHSL(hsl, metadata: &metadata)
        }
        if metadata.xmp == nil { metadata.xmp = XMPData() }
        metadata.xmp?.setValue(.simple("True"), namespace: crsNamespace, property: "AlreadyApplied")
        metadata.xmp?.setValue(.simple("234881024"), namespace: crsNamespace, property: "CompatibleVersion")
    }

    /// `xmp:CreatorTool` value identifying the producing app + version, e.g.
    /// "Aagedal Photo Agent 2.0.0".
    nonisolated static let creatorTool: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return version.isEmpty ? "Aagedal Photo Agent" : "Aagedal Photo Agent \(version)"
    }()

    /// Stamp `xmp:CreatorTool` so a rendered export records which app/version produced it.
    private func stampCreatorTool(into metadata: inout ImageMetadata) {
        if metadata.xmp == nil { metadata.xmp = XMPData() }
        metadata.xmp?.setValue(.simple(Self.creatorTool), namespace: XMPNamespace.xmp, property: "CreatorTool")
    }

    // MARK: - List Operations

    private static func mergedIPTCAndXMPList(iptc: [String], xmp: [String]) -> [String] {
        var result = iptc
        for value in xmp where !result.contains(value) {
            result.append(value)
        }
        return result
    }

    private func applyListRemove(key: MetadataFieldKey, values: [String], metadata: inout ImageMetadata) {
        switch key {
        case .creator:
            var existing = Self.mergedIPTCAndXMPList(
                iptc: metadata.iptc.bylines,
                xmp: metadata.xmp?.arrayValue(namespace: XMPNamespace.dc, property: "creator") ?? []
            )
            existing.removeAll { values.contains($0) }
            metadata.iptc.bylines = existing
            if existing.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "creator")
            }

        case .subject:
            var existing = Self.mergedIPTCAndXMPList(
                iptc: metadata.iptc.keywords,
                xmp: metadata.xmp?.arrayValue(namespace: XMPNamespace.dc, property: "subject") ?? []
            )
            existing.removeAll { values.contains($0) }
            metadata.iptc.removeAll(for: .keywords)
            metadata.iptc.keywords = existing
            if existing.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.dc, property: "subject")
            }

        case .personInImage:
            if let xmpPersons = metadata.xmp?.personInImage {
                var existing = xmpPersons
                existing.removeAll { values.contains($0) }
                if existing.isEmpty {
                    metadata.xmp?.removeValue(namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                } else {
                    metadata.xmp?.setValue(.array(existing), namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                }
            }

        case .organisationInImageName:
            removeXMPListValues(values, namespace: XMPNamespace.iptcExt, property: "OrganisationInImageName", metadata: &metadata)

        case .organisationInImageCode:
            removeXMPListValues(values, namespace: XMPNamespace.iptcExt, property: "OrganisationInImageCode", metadata: &metadata)

        case .scene:
            removeXMPListValues(
                IPTCSceneCode.normalizedValues(values),
                namespace: XMPNamespace.iptcCore,
                property: "Scene",
                metadata: &metadata
            )

        case .subjectCode:
            let toRemove = Set(IPTCSubjectCode.normalizedValues(values))
            let combined = IPTCSubjectCode.normalizedValues(
                metadata.iptc.values(for: .subjectReference)
                    + (metadata.xmp?.arrayValue(namespace: XMPNamespace.iptcCore, property: "SubjectCode") ?? [])
            )
            let remaining = combined.filter { !toRemove.contains($0) }
            if remaining.isEmpty {
                metadata.xmp?.removeValue(namespace: XMPNamespace.iptcCore, property: "SubjectCode")
                metadata.iptc.removeAll(for: .subjectReference)
            } else {
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(.array(remaining), namespace: XMPNamespace.iptcCore, property: "SubjectCode")
                metadata.iptc.removeAll(for: .subjectReference)
                try? metadata.iptc.setValues(remaining.map(IPTCSubjectCode.iimValue), for: .subjectReference)
            }

        default:
            swiftExifLog.warning("addRemoveListValues: unsupported key \(key.rawValue, privacy: .public) for remove")
        }
    }

    private func applyListAdd(key: MetadataFieldKey, values: [String], metadata: inout ImageMetadata) {
        switch key {
        case .creator:
            var existing = Self.mergedIPTCAndXMPList(
                iptc: metadata.iptc.bylines,
                xmp: metadata.xmp?.arrayValue(namespace: XMPNamespace.dc, property: "creator") ?? []
            )
            for value in IPTCMetadata.normalizedCreators(values) where !existing.contains(value) {
                existing.append(value)
            }
            metadata.iptc.bylines = existing

        case .subject:
            var existing = Self.mergedIPTCAndXMPList(
                iptc: metadata.iptc.keywords,
                xmp: metadata.xmp?.arrayValue(namespace: XMPNamespace.dc, property: "subject") ?? []
            )
            for value in values {
                existing.removeAll { $0 == value }
                existing.append(value)
            }
            metadata.iptc.removeAll(for: .keywords)
            metadata.iptc.keywords = existing

        case .personInImage:
            if metadata.xmp == nil { metadata.xmp = XMPData() }
            var existing = metadata.xmp?.personInImage ?? []
            for value in values {
                existing.removeAll { $0 == value }
                existing.append(value)
            }
            metadata.xmp?.setValue(.array(existing), namespace: XMPNamespace.iptcExt, property: "PersonInImage")

        case .organisationInImageName:
            addXMPListValues(values, namespace: XMPNamespace.iptcExt, property: "OrganisationInImageName", metadata: &metadata)

        case .organisationInImageCode:
            addXMPListValues(values, namespace: XMPNamespace.iptcExt, property: "OrganisationInImageCode", metadata: &metadata)

        case .scene:
            addXMPListValues(
                IPTCSceneCode.normalizedValues(values),
                namespace: XMPNamespace.iptcCore,
                property: "Scene",
                metadata: &metadata
            )

        case .subjectCode:
            var existing = IPTCSubjectCode.normalizedValues(
                metadata.iptc.values(for: .subjectReference)
                    + (metadata.xmp?.arrayValue(namespace: XMPNamespace.iptcCore, property: "SubjectCode") ?? [])
            )
            for value in IPTCSubjectCode.normalizedValues(values) {
                existing.removeAll { $0 == value }
                existing.append(value)
            }
            if !existing.isEmpty {
                if metadata.xmp == nil { metadata.xmp = XMPData() }
                metadata.xmp?.setValue(.array(existing), namespace: XMPNamespace.iptcCore, property: "SubjectCode")
                metadata.iptc.removeAll(for: .subjectReference)
                try? metadata.iptc.setValues(existing.map(IPTCSubjectCode.iimValue), for: .subjectReference)
            }

        default:
            swiftExifLog.warning("addRemoveListValues: unsupported key \(key.rawValue, privacy: .public) for add")
        }
    }

    private func setXMPListField(
        _ metadata: inout ImageMetadata,
        namespace: String,
        property: String,
        commaSeparatedValue value: String,
        typedValues: [String]? = nil,
        normalize: (String) -> String = { $0 }
    ) {
        let values = typedValues?.uniqued() ?? value.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map(normalize)
            .filter { !$0.isEmpty }
            .uniqued()
        if values.isEmpty {
            metadata.xmp?.removeValue(namespace: namespace, property: property)
        } else {
            if metadata.xmp == nil { metadata.xmp = XMPData() }
            metadata.xmp?.setValue(.array(values), namespace: namespace, property: property)
        }
    }

    private func removeXMPListValues(
        _ values: [String],
        namespace: String,
        property: String,
        metadata: inout ImageMetadata
    ) {
        var existing = metadata.xmp?.arrayValue(
            namespace: namespace,
            property: property
        ) ?? []
        guard !existing.isEmpty else { return }
        existing.removeAll { values.contains($0) }
        if existing.isEmpty {
            metadata.xmp?.removeValue(namespace: namespace, property: property)
        } else {
            metadata.xmp?.setValue(.array(existing), namespace: namespace, property: property)
        }
    }

    private func addXMPListValues(
        _ values: [String],
        namespace: String,
        property: String,
        metadata: inout ImageMetadata
    ) {
        if metadata.xmp == nil { metadata.xmp = XMPData() }
        var existing = metadata.xmp?.arrayValue(
            namespace: namespace,
            property: property
        ) ?? []
        for value in values {
            existing.removeAll { $0 == value }
            existing.append(value)
        }
        metadata.xmp?.setValue(.array(existing), namespace: namespace, property: property)
    }
}

/// Removes `.aagedal_primary_<UUID>` staging directories that an interrupted embedded write
/// (a quit or crash mid-publication) left in a photo folder. Only directories whose name is
/// exactly that prefix plus a UUID, that are not symlinks, and that are older than the age
/// threshold are removed; nothing else is ever touched. A live write finishes in seconds, so
/// the one-hour threshold never races one.
nonisolated enum PrimaryStagingDirectorySweeper {
    static let prefix = ".aagedal_primary_"

    static func isStagingDirectoryName(_ name: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let suffix = String(name.dropFirst(prefix.count))
        guard let uuid = UUID(uuidString: suffix) else { return false }
        return uuid.uuidString == suffix
    }

    /// Returns the directories removed.
    @discardableResult
    static func sweep(folder: URL, olderThan age: TimeInterval = 3600, now: Date = Date()) -> [URL] {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .creationDateKey]
        guard let entries = try? manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: []) else { return [] }
        var removed: [URL] = []
        for entry in entries where isStagingDirectoryName(entry.lastPathComponent) {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            guard let stamp = [values.contentModificationDate, values.creationDate].compactMap({ $0 }).max(),
                  now.timeIntervalSince(stamp) > age else { continue }
            if (try? manager.removeItem(at: entry)) != nil { removed.append(entry) }
        }
        return removed
    }

    /// Off-main sweep for a folder that was just opened.
    static func sweepInBackground(folder: URL) {
        Task.detached(priority: .utility) { sweep(folder: folder) }
    }
}
