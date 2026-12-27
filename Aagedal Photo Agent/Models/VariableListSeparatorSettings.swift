import Foundation

/// Configures how list-based metadata variables (`{persons}`, `{persons:title}`,
/// `{persons:titleFirst}`, `{persons:titleAfter}`, and `{keywords}`) join multiple values.
/// Spaces are preserved literally in all separator fields so users can write `", "`, `"; "`,
/// `" og "`, `" and "`, etc.
nonisolated struct VariableListSeparatorSettings: Codable, Equatable, Hashable, Sendable {
    /// Separator between items for `{persons}`, `{persons:title}`, and `{persons:titleFirst}`.
    var personSeparator: String
    /// Optional separator between the second-to-last and last item for people lists (e.g. `" og "` or `" and "`).
    /// When empty, `personSeparator` is used for every gap.
    var personFinalSeparator: String

    /// Separator between items for `{persons:titleAfter}` (defaults to `"; "` because each titled item contains a comma).
    var personTitleAfterSeparator: String
    /// Optional final separator for `{persons:titleAfter}`. When empty, `personTitleAfterSeparator` is used.
    var personTitleAfterFinalSeparator: String
    /// When true (default), `{persons:titleAfter}` falls back to `personSeparator` / `personFinalSeparator`
    /// if none of the people on the photo have a title in Structured Person Shown.
    var personTitleAfterFallbackToPersonSeparator: Bool

    /// Separator between items for `{keywords}`.
    var keywordSeparator: String
    /// Optional final separator for `{keywords}`. When empty, `keywordSeparator` is used.
    var keywordFinalSeparator: String

    static let `default` = VariableListSeparatorSettings()

    init(
        personSeparator: String = ", ",
        personFinalSeparator: String = "",
        personTitleAfterSeparator: String = "; ",
        personTitleAfterFinalSeparator: String = "",
        personTitleAfterFallbackToPersonSeparator: Bool = true,
        keywordSeparator: String = ", ",
        keywordFinalSeparator: String = ""
    ) {
        self.personSeparator = personSeparator
        self.personFinalSeparator = personFinalSeparator
        self.personTitleAfterSeparator = personTitleAfterSeparator
        self.personTitleAfterFinalSeparator = personTitleAfterFinalSeparator
        self.personTitleAfterFallbackToPersonSeparator = personTitleAfterFallbackToPersonSeparator
        self.keywordSeparator = keywordSeparator
        self.keywordFinalSeparator = keywordFinalSeparator
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.personSeparator = try container.decodeIfPresent(String.self, forKey: .personSeparator) ?? ", "
        self.personFinalSeparator = try container.decodeIfPresent(String.self, forKey: .personFinalSeparator) ?? ""
        self.personTitleAfterSeparator = try container.decodeIfPresent(String.self, forKey: .personTitleAfterSeparator) ?? "; "
        self.personTitleAfterFinalSeparator = try container.decodeIfPresent(String.self, forKey: .personTitleAfterFinalSeparator) ?? ""
        self.personTitleAfterFallbackToPersonSeparator = try container.decodeIfPresent(Bool.self, forKey: .personTitleAfterFallbackToPersonSeparator) ?? true
        self.keywordSeparator = try container.decodeIfPresent(String.self, forKey: .keywordSeparator) ?? ", "
        self.keywordFinalSeparator = try container.decodeIfPresent(String.self, forKey: .keywordFinalSeparator) ?? ""
    }

    var isDefault: Bool {
        self == .default
    }

    /// Canonical lookup key matching `StructuredKeywordService.canonicalKey`.
    static func normalizedPersonKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    func join(_ items: [String], separator: String, finalSeparator: String) -> String {
        switch items.count {
        case 0:
            return ""
        case 1:
            return items[0]
        case 2:
            let last = finalSeparator.isEmpty ? separator : finalSeparator
            return items[0] + last + items[1]
        default:
            let last = finalSeparator.isEmpty ? separator : finalSeparator
            return items.dropLast().joined(separator: separator) + last + items[items.count - 1]
        }
    }

    func formatPersons(_ names: [String]) -> String {
        join(names, separator: personSeparator, finalSeparator: personFinalSeparator)
    }

    func formatPersonTitles(_ names: [String], titlesByNormalizedName: [String: String]) -> String {
        let titles = names.compactMap { title(for: $0, in: titlesByNormalizedName) }
        return join(titles, separator: personSeparator, finalSeparator: personFinalSeparator)
    }

    func formatPersonsTitleFirst(_ names: [String], titlesByNormalizedName: [String: String]) -> String {
        let formatted = names.map { name -> String in
            if let personTitle = title(for: name, in: titlesByNormalizedName) {
                return "\(personTitle) \(name)"
            }
            return name
        }
        return join(formatted, separator: personSeparator, finalSeparator: personFinalSeparator)
    }

    func formatPersonsTitleAfter(_ names: [String], titlesByNormalizedName: [String: String]) -> String {
        var anyHadTitle = false
        let formatted = names.map { name -> String in
            if let personTitle = title(for: name, in: titlesByNormalizedName) {
                anyHadTitle = true
                return "\(name), \(personTitle)"
            }
            return name
        }
        if anyHadTitle || !personTitleAfterFallbackToPersonSeparator {
            return join(
                formatted,
                separator: personTitleAfterSeparator,
                finalSeparator: personTitleAfterFinalSeparator
            )
        }
        return join(formatted, separator: personSeparator, finalSeparator: personFinalSeparator)
    }

    func formatKeywords(_ keywords: [String]) -> String {
        join(keywords, separator: keywordSeparator, finalSeparator: keywordFinalSeparator)
    }

    private func title(for name: String, in map: [String: String]) -> String? {
        let key = Self.normalizedPersonKey(name)
        guard !key.isEmpty, let raw = map[key] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
