import Foundation
import NaturalLanguage
import Translation

/// The query language used for content search. MobileCLIP only understands English, so every
/// other language is translated on-device with Apple's Translation framework before encoding.
nonisolated enum ContentSearchQueryLanguage: Hashable, Sendable {
    case automatic
    /// A language identifier as offered in Settings (e.g. "nb", "zh-Hans").
    case fixed(String)

    static let storageAutomatic = "auto"

    init(storageValue: String?) {
        guard let storageValue, !storageValue.isEmpty, storageValue != Self.storageAutomatic else {
            self = .automatic
            return
        }
        self = .fixed(storageValue)
    }

    var storageValue: String {
        switch self {
        case .automatic: return Self.storageAutomatic
        case .fixed(let identifier): return identifier
        }
    }

    static var current: ContentSearchQueryLanguage {
        ContentSearchQueryLanguage(
            storageValue: AppDefaults.store.string(forKey: UserDefaultsKeys.contentSearchQueryLanguage)
        )
    }
}

/// A query ready for the text encoder, plus what the user should be told about it.
nonisolated struct ContentSearchPreparedQuery: Equatable, Sendable {
    let original: String
    /// English text actually encoded.
    let english: String
    /// Source language when the query was translated; nil for English queries.
    let translatedFrom: Locale.Language?

    var wasTranslated: Bool { translatedFrom != nil }
}

nonisolated enum ContentSearchTranslationError: LocalizedError, Equatable {
    /// Apple supports the language, but its on-device translation pack isn't downloaded yet.
    case languagePackNeeded(Locale.Language)
    case unsupportedLanguage(Locale.Language)
    case translationFailed(String)

    var errorDescription: String? {
        switch self {
        case .languagePackNeeded(let language):
            return String(localized: "Content search needs the \(ContentSearchQueryTranslator.displayName(for: language)) translation language to understand this query.")
        case .unsupportedLanguage(let language):
            return String(localized: "Content search can't translate \(ContentSearchQueryTranslator.displayName(for: language)). Search in English, or choose another query language in Settings.")
        case .translationFailed(let message):
            return String(localized: "The search couldn't be translated to English. \(message)")
        }
    }
}

/// Detects the query language and translates it to English on-device.
nonisolated enum ContentSearchQueryTranslator {
    static let english = Locale.Language(identifier: "en")

    /// Base languages Apple Translation supports, as recognizer constraints. Restricting the
    /// recognizer keeps one-word queries ("bil", "hund") from landing on a language we can't
    /// translate anyway.
    static let recognizableLanguages: [NLLanguage] = [
        .english, .norwegian, .swedish, .danish, .finnish, .german, .dutch, .french, .spanish,
        .portuguese, .italian, .polish, .russian, .ukrainian, .turkish, .arabic, .hebrew, .hindi,
        .indonesian, .malay, .thai, .vietnamese, .japanese, .korean, .simplifiedChinese,
        .traditionalChinese,
    ]

    /// Language identifiers offered in Settings: the app's UI languages first, then the rest
    /// alphabetically by name.
    static var selectableLanguageIdentifiers: [String] {
        let appLanguages = ["en", "nb", "de", "fr", "es", "zh-Hans"]
        let rest = recognizableLanguages.map(\.rawValue).filter { !appLanguages.contains($0) }
            .sorted { displayName(forIdentifier: $0).localizedStandardCompare(displayName(forIdentifier: $1)) == .orderedAscending }
        return appLanguages + rest
    }

    static func displayName(forIdentifier identifier: String) -> String {
        displayName(for: Locale.Language(identifier: identifier))
    }

    /// Language name, plus the script for Chinese ("Chinese (Simplified)").
    static func displayName(for language: Locale.Language) -> String {
        let code = language.languageCode?.identifier ?? language.minimalIdentifier
        var name = Locale.current.localizedString(forLanguageCode: code) ?? code
        if code == "zh", let script = language.script?.identifier,
           let scriptName = Locale.current.localizedString(forScriptCode: script) {
            name += " (\(scriptName))"
        }
        return name
    }

    /// Detected language of `query`, biased toward the user's own languages so short queries
    /// that are valid in several languages resolve to the one the user most likely typed in.
    static func detectLanguage(of query: String, preferredLanguages: [String] = Locale.preferredLanguages) -> Locale.Language {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = recognizableLanguages
        var hints: [NLLanguage: Double] = [:]
        for language in recognizableLanguages { hints[language] = 0.01 }
        hints[.english] = 0.2
        for (rank, identifier) in preferredLanguages.prefix(3).enumerated() {
            let language = nlLanguage(for: Locale.Language(identifier: identifier))
            if let language, recognizableLanguages.contains(language) {
                hints[language] = max(hints[language] ?? 0, 0.5 - Double(rank) * 0.1)
            }
        }
        recognizer.languageHints = hints
        recognizer.processString(query)
        guard let dominant = recognizer.dominantLanguage else { return english }
        return Locale.Language(identifier: dominant.rawValue)
    }

    static func nlLanguage(for language: Locale.Language) -> NLLanguage? {
        let code = language.languageCode?.identifier ?? language.minimalIdentifier
        switch code {
        case "nb", "nn", "no": return .norwegian
        case "zh":
            return language.script?.identifier == "Hant" ? .traditionalChinese : .simplifiedChinese
        default:
            return NLLanguage(rawValue: code)
        }
    }

    static func isEnglish(_ language: Locale.Language) -> Bool {
        language.languageCode?.identifier == "en" || language.minimalIdentifier.hasPrefix("en")
    }

    /// Normalizes recognizer output to identifiers the Translation framework accepts.
    static func translationSource(for language: Locale.Language) -> Locale.Language {
        switch language.minimalIdentifier {
        case "no", "nn": return Locale.Language(identifier: "nb")
        default: return language
        }
    }

    static func prepare(_ query: String, language setting: ContentSearchQueryLanguage = .current) async throws -> ContentSearchPreparedQuery {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let language: Locale.Language
        switch setting {
        case .automatic: language = detectLanguage(of: trimmed)
        case .fixed(let identifier): language = Locale.Language(identifier: identifier)
        }
        guard !isEnglish(language) else {
            return ContentSearchPreparedQuery(original: trimmed, english: trimmed, translatedFrom: nil)
        }
        let source = translationSource(for: language)
        let status = await LanguageAvailability().status(from: source, to: english)
        switch status {
        case .installed:
            break
        case .supported:
            throw ContentSearchTranslationError.languagePackNeeded(source)
        case .unsupported:
            throw ContentSearchTranslationError.unsupportedLanguage(source)
        @unknown default:
            throw ContentSearchTranslationError.unsupportedLanguage(source)
        }
        do {
            let session = TranslationSession(installedSource: source, target: english)
            let response = try await session.translate(trimmed)
            let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            return ContentSearchPreparedQuery(
                original: trimmed,
                english: translated.isEmpty ? trimmed : translated,
                translatedFrom: source
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ContentSearchTranslationError.translationFailed(error.localizedDescription)
        }
    }
}
