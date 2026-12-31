import Foundation
import Testing

/// Release gate for the String Catalogs: every translatable key must be translated into
/// every shipped language, and translations must keep the source's format specifiers
/// (a missing or extra `%@`/`%lld` crashes or garbles `String(format:)`-style lookup).
@Suite("Localization catalog")
struct LocalizationCatalogTests {
    static let shippedLanguages = ["nb", "de", "fr", "es", "zh-Hans"]

    private static func catalog(_ name: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Aagedal Photo Agent/Resources/\(name).xcstrings")
        let data = try Data(contentsOf: url)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["sourceLanguage"] as? String == "en")
        return try #require(root["strings"] as? [String: Any])
    }

    /// Format specifiers as Swift's string-catalog extraction emits them
    /// (`%@`, `%lld`, `%lf`, positional `%1$@` …), order-insensitive.
    static func specifiers(_ text: String) -> [String] {
        let cleaned = text.replacingOccurrences(of: "%%", with: "")
        let regex = /%(?:\d+\$)?(?:\.\d+)?((?:ll|l)?[@duf])/
        return cleaned.matches(of: regex).map { String($0.output.1) }.sorted()
    }

    private static func value(_ entry: [String: Any], _ language: String) -> String? {
        let localizations = entry["localizations"] as? [String: Any]
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    @Test("Every key is translated into every shipped language", arguments: ["Localizable", "InfoPlist"])
    func everyKeyTranslated(table: String) throws {
        let strings = try Self.catalog(table)
        var missing: [String] = []
        for (key, raw) in strings {
            guard let entry = raw as? [String: Any] else { continue }
            if entry["shouldTranslate"] as? Bool == false { continue }
            if entry["extractionState"] as? String == "stale" { continue }
            for language in Self.shippedLanguages {
                let text = Self.value(entry, language) ?? ""
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    missing.append("\(language): \(key)")
                }
            }
        }
        #expect(missing.isEmpty, "Untranslated: \(missing.prefix(20))")
    }

    @Test("Translations keep the source format specifiers")
    func specifiersPreserved() throws {
        let strings = try Self.catalog("Localizable")
        var mismatches: [String] = []
        for (key, raw) in strings {
            guard let entry = raw as? [String: Any] else { continue }
            let expected = Self.specifiers(key)
            for language in Self.shippedLanguages {
                guard let text = Self.value(entry, language) else { continue }
                if Self.specifiers(text) != expected {
                    mismatches.append("\(language): \(key) → \(text)")
                }
            }
        }
        #expect(mismatches.isEmpty, "Specifier mismatches: \(mismatches.prefix(20))")
    }

    @Test("Specifier scanner ignores literal percent signs")
    func scannerIgnoresLiteralPercent() {
        #expect(Self.specifiers("100% preview").isEmpty)
        #expect(Self.specifiers("Exported %lld of %lld to %@").count == 3)
        #expect(Self.specifiers("%2$@ – %1$lld") == ["@", "lld"])
    }
}
