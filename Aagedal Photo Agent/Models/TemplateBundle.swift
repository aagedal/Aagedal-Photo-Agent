import Foundation

nonisolated struct TemplateBundle: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var version: Int { schemaVersion }
    var exportedAt: Date
    var templates: [MetadataTemplate]

    init(version: Int = currentSchemaVersion, exportedAt: Date = Date(), templates: [MetadataTemplate]) {
        self.schemaVersion = version
        self.exportedAt = exportedAt
        self.templates = templates
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, version, kind, exportedAt, templates
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? container.decodeIfPresent(Int.self, forKey: .version)
            ?? 1
        guard decodedVersion > 0 else {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        guard decodedVersion <= Self.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: String(localized: "template bundle"),
                found: decodedVersion,
                supported: Self.currentSchemaVersion
            )
        }
        if let decodedKind = try container.decodeIfPresent(String.self, forKey: .kind),
           decodedKind != "metadata" {
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "This file is not a Metadata templates bundle (found kind \"\(decodedKind)\")."
            )
        }
        schemaVersion = Self.currentSchemaVersion
        exportedAt = try container.decode(Date.self, forKey: .exportedAt)
        templates = try container.decodeIfPresent([MetadataTemplate].self, forKey: .templates) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        // 2.x requires `version` to import a bundle.
        try container.encode(Self.currentSchemaVersion, forKey: .version)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(templates, forKey: .templates)
    }
}

nonisolated struct TemplateImportPreview: Sendable, Identifiable {
    let id = UUID()
    let source: URL
    let bundle: TemplateBundle
    let newCount: Int
    let overwriteCount: Int
    let authority: TemplateImportAuthority?

    init(source: URL, bundle: TemplateBundle, newCount: Int, overwriteCount: Int,
         authority: TemplateImportAuthority? = nil) {
        self.source = source
        self.bundle = bundle
        self.newCount = newCount
        self.overwriteCount = overwriteCount
        self.authority = authority
    }
}

nonisolated struct TemplateImportResult: Sendable {
    var added: Int
    var overwritten: Int
}

nonisolated struct DevelopTemplateBundle: Codable, Sendable {
    static let currentSchemaVersion = 1
    static let expectedKind = "develop"

    var schemaVersion: Int
    var version: Int { schemaVersion }
    var kind: String
    var exportedAt: Date
    var templates: [DevelopTemplate]

    init(
        version: Int = currentSchemaVersion,
        exportedAt: Date = Date(),
        templates: [DevelopTemplate]
    ) {
        self.schemaVersion = version
        self.kind = Self.expectedKind
        self.exportedAt = exportedAt
        self.templates = templates
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, version, kind, exportedAt, templates
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? container.decodeIfPresent(Int.self, forKey: .version)
            ?? 1
        guard decodedVersion > 0 else {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        guard decodedVersion <= Self.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: String(localized: "develop template bundle"),
                found: decodedVersion,
                supported: Self.currentSchemaVersion
            )
        }
        let decodedKind = try container.decodeIfPresent(String.self, forKey: .kind)
        guard decodedKind == Self.expectedKind else {
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "This file is not a Develop templates bundle."
            )
        }
        schemaVersion = Self.currentSchemaVersion
        kind = Self.expectedKind
        exportedAt = try container.decode(Date.self, forKey: .exportedAt)
        templates = try container.decodeIfPresent([DevelopTemplate].self, forKey: .templates) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(Self.currentSchemaVersion, forKey: .version)
        try container.encode(Self.expectedKind, forKey: .kind)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(templates, forKey: .templates)
    }
}

nonisolated struct DevelopTemplateImportPreview: Sendable, Identifiable {
    let id = UUID()
    let source: URL
    let bundle: DevelopTemplateBundle
    let newCount: Int
    let overwriteCount: Int
}
