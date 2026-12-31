import Foundation

/// A reusable snapshot of the controls in the Develop workspace.
///
/// Image-specific decoder state is deliberately excluded when a template is
/// created and restored from the destination image when it is applied.
nonisolated struct DevelopTemplate: Codable, Identifiable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var id: UUID
    var name: String
    var settings: CameraRawSettings
    var shortcutSlot: Int?
    var includesCrop: Bool

    init(
        id: UUID = UUID(),
        name: String = "",
        settings: CameraRawSettings = CameraRawSettings(),
        shortcutSlot: Int? = nil,
        includesCrop: Bool = true
    ) {
        self.id = id
        self.name = name
        self.settings = settings.settingsForDevelopTemplate
        self.shortcutSlot = shortcutSlot
        self.includesCrop = includesCrop
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, settings, shortcutSlot, includesCrop
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Only an absent version denotes the legacy format. Explicit null or
        // malformed versions must not grant permission to rewrite the document.
        let version = try container.contains(.schemaVersion)
            ? container.decode(Int.self, forKey: .schemaVersion) : 1
        guard version > 0 else {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        guard version <= Self.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: String(localized: "Develop template"), found: version, supported: Self.currentSchemaVersion
            )
        }
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        settings = try container.decode(CameraRawSettings.self, forKey: .settings).settingsForDevelopTemplate
        shortcutSlot = try container.decodeIfPresent(Int.self, forKey: .shortcutSlot)
        // Templates saved before crop inclusion became configurable always
        // applied their stored crop, so preserve that behavior when migrating.
        includesCrop = try container.decodeIfPresent(Bool.self, forKey: .includesCrop) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(settings, forKey: .settings)
        try container.encodeIfPresent(shortcutSlot, forKey: .shortcutSlot)
        try container.encode(includesCrop, forKey: .includesCrop)
    }

    /// A compact description used by the selector and Settings list.
    var summary: String {
        var parts: [String] = []
        if settings.hasTemplateGlobalAdjustments {
            parts.append(String(localized: "Global", comment: "Develop template summary: includes global adjustments"))
        }
        if includesCrop, settings.crop?.isEffectiveCrop == true {
            parts.append(String(localized: "Crop", comment: "Develop template summary: includes a crop"))
        }
        if let count = settings.localAdjustments?.count, count > 0 {
            parts.append(count == 1 ? String(localized: "1 mask") : String(localized: "\(count) masks"))
        }
        if let count = settings.watermarkLayers?.count, count > 0 {
            parts.append(count == 1 ? String(localized: "1 watermark") : String(localized: "\(count) watermarks"))
        }
        return parts.isEmpty ? String(localized: "No adjustments") : parts.joined(separator: " • ")
    }

    /// Returns a copy suitable for a different image (see `applicationResult(preserving:)`).
    func settingsForApplication(preserving target: CameraRawSettings?,
                                targetUsesIncrementalWhiteBalance: Bool? = nil) -> CameraRawSettings {
        applicationResult(preserving: target,
                          targetUsesIncrementalWhiteBalance: targetUsesIncrementalWhiteBalance).settings
    }

    /// Applies the template to `target` (see `CameraRawSettings.templateResult`): the template
    /// sets the look — every non-layer group it stores overrides the target, neutral values
    /// included — while masks and watermark layers are add-only (the target's own, incl.
    /// Anonymizer face masks, always survive; the template's get fresh identities). The global
    /// Anonymizer is never turned off. Decoder state and unknown ACR corrections stay with the
    /// target.
    /// Pass `targetUsesIncrementalWhiteBalance` (true for non-RAW files) so a template made from
    /// the other kind of file keeps only the white balance the target can use.
    func applicationResult(preserving target: CameraRawSettings?,
                           targetUsesIncrementalWhiteBalance: Bool? = nil) -> DevelopLayerAppendResult {
        CameraRawSettings.templateResult(settings.settingsForDevelopTemplate, onto: target,
                                         includeCrop: includesCrop,
                                         targetUsesIncrementalWhiteBalance: targetUsesIncrementalWhiteBalance)
    }
}

nonisolated private extension CameraRawSettings {
    var settingsForDevelopTemplate: CameraRawSettings {
        var copy = self
        copy.asShotNeutralTemperature = nil
        copy.asShotNeutralTint = nil
        copy.sourceHasHDRHeadroom = nil
        copy.rawDecodeProfile = nil
        copy.unparsedMaskCorrections = nil
        copy.embeddedRedactionsReviewed = nil
        return copy
    }

    var hasTemplateGlobalAdjustments: Bool {
        (whiteBalance != nil && whiteBalance != "As Shot")
            || temperature != nil
            || tint != nil
            || incrementalTemperature != nil
            || incrementalTint != nil
            || exposure2012 != nil
            || contrast2012 != nil
            || highlights2012 != nil
            || shadows2012 != nil
            || whites2012 != nil
            || blacks2012 != nil
            || saturation != nil
            || vibrance != nil
            || globalDensity != nil
            || sharpness != nil
            || clarity2012 != nil
            || dehaze != nil
            || highlightReconstruction != nil
            || hdrEditMode != nil
            || hdrMaxValue != nil
            || sdrBrightness != nil
            || sdrContrast != nil
            || sdrClarity != nil
            || sdrHighlights != nil
            || sdrShadows != nil
            || sdrWhites != nil
            || sdrBlend != nil
            || toneCurve != nil
            || !(hslAdjustments?.isEmpty ?? true)
            || (anonymizer?.isEmpty == false)
            || (filmEmulation?.isEmpty == false)
    }
}
