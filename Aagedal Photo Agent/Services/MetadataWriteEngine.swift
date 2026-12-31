import Foundation

/// Lossless values for human-readable IPTC lists. Commas inside an item are content,
/// not separators. Only keys also present in a write's field map are replaced.
nonisolated struct EditorialListWriteData: Sendable {
    private let values: [MetadataFieldKey: [String]]

    init(metadata: IPTCMetadata) {
        values = [
            .subject: metadata.keywords.uniqued(),
            .personInImage: metadata.personShown.uniqued(),
            .organisationInImageName: metadata.organisationsShownNames.uniqued(),
            .organisationInImageCode: metadata.organisationsShownCodes.uniqued(),
        ]
    }

    subscript(key: MetadataFieldKey) -> [String]? { values[key] }
}

/// The authoritative structured editorial portion of a descriptive write. Keeping this wrapper
/// optional on `StructuredWriteData` distinguishes "leave these properties untouched" from an
/// explicit record whose nil/empty values clear them.
nonisolated struct EditorialStructuredWriteData: Sendable {
    /// Ordered Dublin Core Title alternatives. nil leaves the carrier untouched; an empty
    /// collection explicitly clears it.
    var localizedTitles: [LocalizedMetadataText]?
    var creatorContactInfo: CreatorContactInfo?
    var locationsCreated: [EditorialLocation]
    var locationsShown: [EditorialLocation]
    var mediaTopics: [IPTCControlledVocabularyTerm]
    var genres: [IPTCControlledVocabularyTerm]
    var imageSuppliers: [EditorialImageSupplier]
    /// When true (`.merge` descriptive writes), empty/nil fields leave the target's existing
    /// structured XMP properties untouched instead of clearing them.
    var mergeNonEmptyOnly: Bool = false

    nonisolated init(metadata: IPTCMetadata, mergeNonEmptyOnly: Bool = false) {
        localizedTitles = metadata.localizedTitles
        creatorContactInfo = metadata.creatorContactInfo
        locationsCreated = metadata.locationsCreated
        locationsShown = metadata.locationsShown
        mediaTopics = metadata.mediaTopics
        genres = metadata.genres
        imageSuppliers = metadata.imageSuppliers
        self.mergeNonEmptyOnly = mergeNonEmptyOnly
    }
}

/// Structured data for writes that go beyond simple key-value pairs (tone curves, masks).
nonisolated struct StructuredWriteData: Sendable {
    var toneCurve: ToneCurve?
    var masks: [MaskAdjustment]?
    /// Watermark layers — app-private, carried alongside `masks` through the same
    /// `layerOrder` chain. nil ⇒ "don't touch" for a merge-style write.
    var watermarkLayers: [WatermarkLayer]?
    var hslAdjustments: HSLAdjustments?
    /// The reorderable layer chain (incl. the global node's position). nil ⇒ canonical
    /// global-first. Carried so the embedded-XMP writer can persist `aaphoto:GlobalLayerIndex`
    /// and write masks in render-stack order, matching the .xmp sidecar.
    var layerOrder: [LayerRef]?
    /// The global Anonymizer redaction settings (app-private, not an ACR concept). nil means
    /// "don't touch" for a merge-style write; see `replaceCameraRawBlock` for full-replace writes.
    var anonymizer: AnonymizerSettings?

    /// Camera Raw mask corrections this app can't model (erase-brush blobs, unknown mask types),
    /// carried through so a full-replace develop write re-emits them verbatim instead of dropping
    /// them. See `PreservedMaskCorrection`.
    var unparsedMaskCorrections: [PreservedMaskCorrection]?

    /// Creator Contact Info and Location Created/Shown. nil means "do not touch"; a present
    /// wrapper with empty values means clear the corresponding XMP properties.
    var editorial: EditorialStructuredWriteData?

    /// Optional overrides for list fields supplied in the accompanying field map.
    /// nil keeps legacy string parsing; a present empty array explicitly clears a list.
    /// This payload does not create a write for a key absent from the field map.
    var listValues: EditorialListWriteData?

    /// Replace the file's ENTIRE Camera Raw (crs) namespace block with this
    /// write's content — Adobe-faithful semantics: ACR drops settings it isn't
    /// carrying (Texture, vignette, HSL, …) when it saves, so stale baked
    /// globals from a previous export can't be re-applied on top of our render.
    /// Opt in ONLY when the write carries the complete live develop state
    /// (the edit-view save / develop reset); partial crs writes like the
    /// develop-settings paste must leave fields they don't carry untouched.
    var replaceCameraRawBlock: Bool = false

    /// Develop paste: merge `masks`/`watermarkLayers` into the file's own layers with paste
    /// semantics (`CameraRawSettings.pastingLayers`: ordinary masks / watermarks replaced, the
    /// file's Anonymizer masks always kept) and never turn off or weaken the file's global
    /// `anonymizer`. Ignored with `replaceCameraRawBlock`.
    var mergesLayersForPaste: Bool = false

    var isEmpty: Bool {
        (toneCurve == nil || (toneCurve?.isEmpty ?? true))
            && (masks == nil || (masks?.isEmpty ?? true))
            && (watermarkLayers == nil || (watermarkLayers?.isEmpty ?? true))
            && (hslAdjustments == nil || (hslAdjustments?.isEmpty ?? true))
            && (anonymizer == nil || (anonymizer?.isEmpty ?? true))
            && (unparsedMaskCorrections?.isEmpty ?? true)
            && editorial == nil
    }

    nonisolated static let empty = StructuredWriteData()
}

/// Abstraction over metadata write backends.
/// Both implementations must handle XMP/IPTC mirroring and file creation date preservation internally.
protocol MetadataWriteEngine: AnyObject, Sendable {
    /// Write key-value metadata fields to one or more files.
    func writeFields(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData
    ) async throws

    /// Write fields to files created by the render pipeline.
    ///
    /// This remains a separate boundary so implementations can distinguish files created by the
    /// render pipeline from user-owned originals without weakening RAW-container protections.
    func writeFieldsToRenderedFiles(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData
    ) async throws

    /// Camera Raw-only embedded write (Develop paste, Reset All Edits). Unlike `writeFields` it
    /// never rewrites descriptive carriers (no IIM→XMP sync), refuses a file whose metadata
    /// would be dropped by the container (oversized XMP), and — unless the Simple preset allows
    /// it — refuses a file with Content Credentials. Refused files are skipped and reported;
    /// the rest are written.
    func writeDevelopFields(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData,
        allowsCredentialedEmbed: Bool
    ) async throws -> DevelopEmbedReport

    /// Add and/or remove individual list values (keywords, persons) with deduplication.
    func addRemoveListValues(
        add: [MetadataFieldKey: [String]],
        remove: [MetadataFieldKey: [String]],
        to urls: [URL]
    ) async throws

    /// Write star rating.
    func writeRating(_ rating: StarRating, to urls: [URL]) async throws

    /// Write color label.
    func writeLabel(_ label: ColorLabel, to urls: [URL]) async throws

    /// Write EXIF orientation.
    func writeOrientation(_ orientation: Int, to urls: [URL]) async throws

    /// Strip all IPTC and XMP metadata.
    func stripIPTCAndXMP(from urls: [URL]) async throws

    /// Copy all metadata from source to rendered destination with standard exclusions.
    ///
    /// `bakedCameraRaw` are the develop settings that were applied into the rendered
    /// pixels. When provided, they're re-emitted into the destination's crs block marked
    /// `AlreadyApplied="True"` — documenting how the image was edited without letting any
    /// reader re-apply them on top of the baked render. When nil (no edits), the crs block
    /// is left empty.
    func copyMetadataToRenderedFile(
        from source: URL,
        to destination: URL,
        bakedCameraRaw: CameraRawSettings?
    ) async throws
}

/// Files a Camera Raw-only embedded write skipped instead of degrading them.
nonisolated struct DevelopEmbedReport: Sendable, Equatable {
    var refusedForContentCredentials: [URL] = []
    var refusedForMetadataSize: [URL] = []
    var refusedForRoundTripMismatch: [URL] = []

    var isEmpty: Bool {
        refusedForContentCredentials.isEmpty && refusedForMetadataSize.isEmpty && refusedForRoundTripMismatch.isEmpty
    }

    var message: String? {
        var parts: [String] = []
        if !refusedForContentCredentials.isEmpty {
            let names = refusedForContentCredentials.map(\.lastPathComponent).joined(separator: ", ")
            parts.append(String(localized: "Not written to \(names): the file has Content Credentials, which embedding Develop settings would break."))
        }
        if !refusedForMetadataSize.isEmpty {
            let names = refusedForMetadataSize.map(\.lastPathComponent).joined(separator: ", ")
            parts.append(String(localized: "Not written to \(names): the Develop settings are too large for the file's metadata block."))
        }
        if !refusedForRoundTripMismatch.isEmpty {
            let names = refusedForRoundTripMismatch.map(\.lastPathComponent).joined(separator: ", ")
            parts.append(String(localized: "Not written to \(names): the metadata did not read back exactly as written, so the save was refused and nothing was lost."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

nonisolated struct DevelopEmbedRefusedError: LocalizedError, Sendable {
    let report: DevelopEmbedReport
    var errorDescription: String? { report.message }
}

extension MetadataWriteEngine {
    /// Engines without the Camera Raw-only guarantees fall back to an ordinary field write.
    func writeDevelopFields(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL],
        structuredData: StructuredWriteData,
        allowsCredentialedEmbed: Bool
    ) async throws -> DevelopEmbedReport {
        try await writeFields(fields, to: urls, structuredData: structuredData)
        return DevelopEmbedReport()
    }
}

extension MetadataWriteEngine {
    func copyMetadataToRenderedFile(from source: URL, to destination: URL) async throws {
        try await copyMetadataToRenderedFile(from: source, to: destination, bakedCameraRaw: nil)
    }
}

extension MetadataWriteEngine {
    func writeFields(_ fields: [MetadataFieldKey: String], to urls: [URL]) async throws {
        try await writeFields(fields, to: urls, structuredData: .empty)
    }

    func writeFieldsToRenderedFiles(
        _ fields: [MetadataFieldKey: String],
        to urls: [URL]
    ) async throws {
        try await writeFieldsToRenderedFiles(fields, to: urls, structuredData: .empty)
    }
}
