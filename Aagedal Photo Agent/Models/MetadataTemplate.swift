import AppKit

nonisolated struct MetadataTemplate: Codable, Identifiable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var id: UUID
    var name: String
    var templateType: TemplateType
    var fields: [TemplateField]
    var shortcutSlot: Int?
    /// When true, applying this template immediately resolves metadata variables
    /// (e.g. {date}, {seq}, {filename}) for the images it was applied to, instead
    /// of leaving them for a later "Process Variables" pass.
    var processInstantly: Bool

    init(id: UUID = UUID(), name: String = "", templateType: TemplateType = .full, fields: [TemplateField] = [], shortcutSlot: Int? = nil, processInstantly: Bool = false) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.name = name
        self.templateType = templateType
        self.fields = fields
        self.shortcutSlot = shortcutSlot
        self.processInstantly = processInstantly
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, templateType, presetType, fields, shortcutSlot, processInstantly
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard decodedVersion > 0 else {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        guard decodedVersion <= Self.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: "metadata template",
                found: decodedVersion,
                supported: Self.currentSchemaVersion
            )
        }
        schemaVersion = Self.currentSchemaVersion
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        if let currentType = try container.decodeIfPresent(TemplateType.self, forKey: .templateType) {
            templateType = currentType
        } else {
            templateType = try container.decode(TemplateType.self, forKey: .presetType)
        }
        fields = try container.decodeIfPresent([TemplateField].self, forKey: .fields) ?? []
        shortcutSlot = try container.decodeIfPresent(Int.self, forKey: .shortcutSlot)
        // Default to false for templates saved before this flag existed.
        processInstantly = try container.decodeIfPresent(Bool.self, forKey: .processInstantly) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(templateType, forKey: .templateType)
        try container.encode(fields, forKey: .fields)
        try container.encodeIfPresent(shortcutSlot, forKey: .shortcutSlot)
        try container.encode(processInstantly, forKey: .processInstantly)
    }

    enum TemplateType: String, Codable, CaseIterable, Sendable {
        case full = "Full"
        case perField = "Per Field"
    }
}

nonisolated struct TemplateField: Codable, Identifiable, Sendable, Hashable {
    var id: UUID
    var fieldKey: String
    var templateValue: String
    /// Optional per-field overrides for conditional variable prefixes/suffixes (Description / Extended Description).
    /// Omitted from JSON when nil/empty so standard template JSON stays unchanged.
    var variableAffixes: [VariableAffixRule]?

    init(
        id: UUID = UUID(),
        fieldKey: String,
        templateValue: String,
        variableAffixes: [VariableAffixRule]? = nil
    ) {
        self.id = id
        self.fieldKey = fieldKey
        self.templateValue = templateValue
        self.variableAffixes = (variableAffixes?.isEmpty == false) ? variableAffixes : nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, fieldKey, templateValue, variableAffixes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        fieldKey = try container.decode(String.self, forKey: .fieldKey)
        templateValue = try container.decode(String.self, forKey: .templateValue)
        let decodedAffixes = try container.decodeIfPresent([VariableAffixRule].self, forKey: .variableAffixes)
        variableAffixes = (decodedAffixes?.isEmpty == false) ? decodedAffixes : nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(fieldKey, forKey: .fieldKey)
        try container.encode(templateValue, forKey: .templateValue)
        if let variableAffixes, !variableAffixes.isEmpty {
            try container.encode(variableAffixes, forKey: .variableAffixes)
        }
    }

    static let availableFields: [(key: String, label: String)] = [
        ("title", String(localized: "Headline")),
        ("description", String(localized: "Description")),
        ("extendedDescription", String(localized: "Extended Description")),
        ("keywords", String(localized: "Keywords")),
        ("personShown", String(localized: "Person Shown")),
        ("organisationShownName", String(localized: "Organisation Shown Name")),
        ("organisationShownCode", String(localized: "Organisation Shown Code")),
        ("digitalSourceType", String(localized: "Digital Source Type")),
        ("urgency", String(localized: "Urgency")),
        ("sceneCode", String(localized: "Scene Code")),
        ("subjectCode", String(localized: "Subject Code")),
        ("mediaTopic", String(localized: "Media Topic")),
        ("genre", String(localized: "Genre")),
        ("creator", String(localized: "Creator")),
        ("creatorJobTitle", String(localized: "Creator Job Title")),
        ("descriptionWriter", String(localized: "Description Writer")),
        ("credit", String(localized: "Credit")),
        ("copyright", String(localized: "Copyright")),
        ("rightsUsageTerms", String(localized: "Rights Usage Terms")),
        ("webStatementOfRights", String(localized: "Web Statement of Rights")),
        ("digitalImageGUID", String(localized: "Digital Image GUID")),
        ("imageSupplierImageID", String(localized: "Image Supplier Image ID")),
        ("imageSupplier", String(localized: "Image Supplier")),
        ("jobId", String(localized: "Job ID")),
        ("dateCreated", String(localized: "Date Created")),
        ("city", String(localized: "City")),
        ("sublocation", String(localized: "Sublocation")),
        ("provinceState", String(localized: "State / Province")),
        ("country", String(localized: "Country")),
        ("countryCode", String(localized: "Country Code")),
        ("event", String(localized: "Event")),
        ("instructions", String(localized: "Instructions")),
        ("source", String(localized: "Source")),
    ]

    static func label(for key: String) -> String {
        availableFields.first { $0.key == key }?.label ?? key
    }
}

/// How a template's fields combine with values already present. Only the fields the template
/// contains are touched in every mode.
nonisolated enum TemplateApplyMode: Sendable, Equatable {
    /// The template's value replaces the field (an empty template field clears it). Return.
    case replace
    /// The template's value is used only where the field is empty. Option-Return.
    case fillEmpty
    /// The template's value is added after the existing text or list. Shift-Return.
    case append

    /// The mode chosen by the modifier keys held when a template is picked.
    static func from(modifiers: NSEvent.ModifierFlags) -> TemplateApplyMode {
        if modifiers.contains(.shift) { return .append }
        if modifiers.contains(.option) { return .fillEmpty }
        return .replace
    }

    static var current: TemplateApplyMode { from(modifiers: NSEvent.modifierFlags) }

    var displayName: String {
        switch self {
        case .replace: String(localized: "Replace")
        case .fillEmpty: String(localized: "Fill Empty Fields")
        case .append: String(localized: "Append")
        }
    }
}
