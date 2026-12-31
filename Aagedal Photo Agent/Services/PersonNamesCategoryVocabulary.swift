import Foundation

// Category names used when a team is added to Person Names, in every language the app is meant
// to support. These are data, not interface text: the language of a list's categories belongs
// to the list (a Norwegian desk may run the app in English and still keep "Fotball"), so
// matching always checks every language and only new categories use one language.
// See docs/person-names-links-plan.md, "Category language".

/// A language for new Person Names categories.
nonisolated enum PersonNamesCategoryLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case norwegian = "nb"
    case swedish = "sv"
    case spanish = "es"
    case french = "fr"
    case chinese = "zh"
    case korean = "ko"

    var id: String { rawValue }

    /// The language's own name for itself, as shown in pickers.
    var displayName: String {
        switch self {
        case .english: "English"
        case .norwegian: "Norsk"
        case .swedish: "Svenska"
        case .spanish: "Español"
        case .french: "Français"
        case .chinese: "中文"
        case .korean: "한국어"
        }
    }

    /// Maps a language identifier such as "nb-NO", "no", "nn" or "zh-Hans".
    init?(languageIdentifier: String) {
        let code = languageIdentifier.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        switch code {
        case "en": self = .english
        case "nb", "no", "nn": self = .norwegian
        case "sv": self = .swedish
        case "es": self = .spanish
        case "fr": self = .french
        case "zh": self = .chinese
        case "ko": self = .korean
        default: return nil
        }
    }

    /// The app's interface language when it is one of these, else English (German, for
    /// example, has no category vocabulary). Category names are typed list content, so
    /// following the interface language is deliberate here; "New categories in" fixes it.
    static var interface: PersonNamesCategoryLanguage {
        Bundle.main.preferredLocalizations.first.flatMap { Self(languageIdentifier: $0) } ?? .english
    }
}

/// The "Language for new categories" setting: Automatic, or one fixed language.
nonisolated enum PersonNamesCategoryLanguageSetting: Hashable, Sendable {
    case automatic
    case fixed(PersonNamesCategoryLanguage)

    static let automaticStorageValue = "automatic"

    init(storageValue: String) {
        self = PersonNamesCategoryLanguage(rawValue: storageValue).map { .fixed($0) } ?? .automatic
    }

    var storageValue: String {
        switch self {
        case .automatic: Self.automaticStorageValue
        case .fixed(let language): language.rawValue
        }
    }

    /// Automatic picks the language whose names already appear most among the list's
    /// categories, then the interface language, then English.
    func resolved(
        for roots: [StructuredKeyword],
        interface: PersonNamesCategoryLanguage = .interface
    ) -> PersonNamesCategoryLanguage {
        switch self {
        case .fixed(let language): language
        case .automatic: PersonNamesCategoryVocabulary.detectLanguage(in: roots, preferring: interface) ?? interface
        }
    }
}

nonisolated enum PersonNamesCategoryVocabulary {
    /// The top-level sports category. The first name in each language is the one new
    /// categories get; the others are also recognised.
    static let sportsTopLevel: [PersonNamesCategoryLanguage: [String]] = [
        .english: ["Sport", "Sports"],
        .norwegian: ["Sport", "Idrett"],
        .swedish: ["Sport", "Idrott"],
        .spanish: ["Deportes", "Deporte"],
        .french: ["Sport", "Sports"],
        .chinese: ["体育", "體育", "运动"],
        .korean: ["스포츠", "체육"],
    ]

    /// Names of each sport. `.other` has none: those teams go straight under the top level.
    static func names(for sport: TeamSport) -> [PersonNamesCategoryLanguage: [String]] {
        switch sport {
        case .football:
            [.english: ["Football", "Soccer"], .norwegian: ["Fotball"], .swedish: ["Fotboll"],
             .spanish: ["Fútbol"], .french: ["Football"], .chinese: ["足球"], .korean: ["축구"]]
        case .handball:
            [.english: ["Handball"], .norwegian: ["Håndball"], .swedish: ["Handboll"],
             .spanish: ["Balonmano"], .french: ["Handball"], .chinese: ["手球"], .korean: ["핸드볼"]]
        case .basketball:
            [.english: ["Basketball"], .norwegian: ["Basketball", "Basket"], .swedish: ["Basket", "Basketboll"],
             .spanish: ["Baloncesto"], .french: ["Basket-ball", "Basket"], .chinese: ["篮球", "籃球"],
             .korean: ["농구"]]
        case .iceHockey:
            [.english: ["Ice hockey"], .norwegian: ["Ishockey"], .swedish: ["Ishockey"],
             .spanish: ["Hockey sobre hielo"], .french: ["Hockey sur glace"], .chinese: ["冰球"],
             .korean: ["아이스하키"]]
        case .volleyball:
            [.english: ["Volleyball"], .norwegian: ["Volleyball"], .swedish: ["Volleyboll"],
             .spanish: ["Voleibol"], .french: ["Volley-ball"], .chinese: ["排球"], .korean: ["배구"]]
        case .rugby:
            [.english: ["Rugby"], .norwegian: ["Rugby"], .swedish: ["Rugby"], .spanish: ["Rugby"],
             .french: ["Rugby"], .chinese: ["橄榄球", "欖球"], .korean: ["럭비"]]
        case .americanFootball:
            [.english: ["American football"], .norwegian: ["Amerikansk fotball"],
             .swedish: ["Amerikansk fotboll"], .spanish: ["Fútbol americano"],
             .french: ["Football américain"], .chinese: ["美式足球"], .korean: ["미식축구"]]
        case .athletics:
            [.english: ["Athletics", "Track and field"], .norwegian: ["Friidrett"], .swedish: ["Friidrott"],
             .spanish: ["Atletismo"], .french: ["Athlétisme"], .chinese: ["田径", "田徑"], .korean: ["육상"]]
        case .cycling:
            [.english: ["Cycling"], .norwegian: ["Sykling"], .swedish: ["Cykling"],
             .spanish: ["Ciclismo"], .french: ["Cyclisme"], .chinese: ["自行车", "自行車"],
             .korean: ["사이클", "자전거"]]
        case .other:
            [:]
        }
    }

    static func topLevelName(in language: PersonNamesCategoryLanguage) -> String {
        sportsTopLevel[language]?.first ?? "Sport"
    }

    static func sportName(_ sport: TeamSport, in language: PersonNamesCategoryLanguage) -> String? {
        names(for: sport)[language]?.first ?? names(for: sport)[.english]?.first
    }

    /// Loose key for recognising a category in any language: case, accents, width, spaces and
    /// hyphens ignored, so "Basket-ball", "basketball" and "Fútbol"/"Futbol" match.
    static func matchKey(_ raw: String) -> String {
        raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Strict key for telling languages apart: accents kept, so "Håndball" counts as Norwegian
    /// and not as English "Handball".
    private static func detectionKey(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func isTopLevelName(_ name: String) -> Bool {
        let key = matchKey(name)
        return sportsTopLevel.values.contains { $0.contains { matchKey($0) == key } }
    }

    static func isName(_ name: String, of sport: TeamSport) -> Bool {
        let key = matchKey(name)
        return names(for: sport).values.contains { $0.contains { matchKey($0) == key } }
    }

    /// Whether a category name is the sports top level or any sport, in any language.
    static func isSportsCategoryName(_ name: String) -> Bool {
        isTopLevelName(name) || TeamSport.allCases.contains { isName(name, of: $0) }
    }

    /// The language whose category names appear most in the list. Ties go to `preferring` when
    /// it is among them, else to the first in `allCases` order. Nil when none appear.
    static func detectLanguage(
        in roots: [StructuredKeyword],
        preferring: PersonNamesCategoryLanguage
    ) -> PersonNamesCategoryLanguage? {
        var present: Set<String> = []
        func walk(_ node: StructuredKeyword) {
            if node.isContainer || node.hasChildren {
                present.insert(detectionKey(node.name))
                for synonym in node.synonyms { present.insert(detectionKey(synonym)) }
            }
            node.children.forEach(walk)
        }
        roots.forEach(walk)
        guard !present.isEmpty else { return nil }

        var scores: [PersonNamesCategoryLanguage: Int] = [:]
        for language in PersonNamesCategoryLanguage.allCases {
            var vocabulary = Set((sportsTopLevel[language] ?? []).map(detectionKey))
            for sport in TeamSport.allCases {
                vocabulary.formUnion((names(for: sport)[language] ?? []).map(detectionKey))
            }
            scores[language] = vocabulary.intersection(present).count
        }
        guard let best = scores.values.max(), best > 0 else { return nil }
        let leaders = PersonNamesCategoryLanguage.allCases.filter { scores[$0] == best }
        return leaders.contains(preferring) ? preferring : leaders.first
    }
}
