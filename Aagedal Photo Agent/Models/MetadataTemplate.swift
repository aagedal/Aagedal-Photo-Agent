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
        ("title", "Headline"),
        ("description", "Description"),
        ("extendedDescription", "Extended Description"),
        ("keywords", "Keywords"),
        ("personShown", "Person Shown"),
        ("organisationShownName", "Organisation Shown Name"),
        ("organisationShownCode", "Organisation Shown Code"),
        ("digitalSourceType", "Digital Source Type"),
        ("urgency", "Urgency"),
        ("sceneCode", "Scene Code"),
        ("subjectCode", "Subject Code"),
        ("mediaTopic", "Media Topic"),
        ("genre", "Genre"),
        ("creator", "Creator"),
        ("creatorJobTitle", "Creator Job Title"),
        ("descriptionWriter", "Description Writer"),
        ("credit", "Credit"),
        ("copyright", "Copyright"),
        ("rightsUsageTerms", "Rights Usage Terms"),
        ("webStatementOfRights", "Web Statement of Rights"),
        ("digitalImageGUID", "Digital Image GUID"),
        ("imageSupplierImageID", "Image Supplier Image ID"),
        ("imageSupplier", "Image Supplier"),
        ("jobId", "Job ID"),
        ("dateCreated", "Date Created"),
        ("city", "City"),
        ("sublocation", "Sublocation"),
        ("provinceState", "State / Province"),
        ("country", "Country"),
        ("countryCode", "Country Code"),
        ("event", "Event"),
        ("instructions", "Instructions"),
        ("source", "Source"),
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
        case .replace: "Replace"
        case .fillEmpty: "Fill Empty Fields"
        case .append: "Append"
        }
    }
}
