import Foundation

extension String {
    /// A UI label (e.g. "Keywords") lowercased for use mid-sentence ("Add keywords…"),
    /// but only in languages where that is correct. German capitalises nouns and
    /// Chinese has no case, so the label is used unchanged there.
    nonisolated var inlineNounForm: String {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        if language.hasPrefix("de") || language.hasPrefix("zh") { return self }
        return lowercased(with: Locale(identifier: language))
    }
}
