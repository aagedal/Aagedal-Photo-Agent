import Foundation

/// Time-bounded evaluation for user-supplied regular expressions: validation-profile pattern rules
/// and batch-rename substitutions, both of which can arrive in an imported file and both of which
/// run synchronously on the main actor. ICU backtracks exponentially on patterns such as `(a+)+b`
/// (≈12 s for 28 characters, doubling per character), so an unbounded match freezes the app.
///
/// `.reportProgress` makes ICU call the enumeration block periodically *inside* a single match
/// attempt, not just between matches, so setting `stop` at the deadline really does abort the
/// runaway search. Well-behaved patterns never get near the budget.
nonisolated enum BoundedRegularExpression {
    static let defaultBudget: Duration = .milliseconds(50)

    enum Outcome<Value> {
        case completed(Value)
        case timedOut
    }

    /// Equivalent to `regex.firstMatch(in:options:range:)`, or `.timedOut` past `budget`.
    static func firstMatch(
        _ regex: NSRegularExpression,
        in string: String,
        range: NSRange? = nil,
        budget: Duration = defaultBudget
    ) -> Outcome<NSTextCheckingResult?> {
        var first: NSTextCheckingResult?
        let finished = enumerate(regex, in: string, range: range, budget: budget) { result in
            first = result
            return false
        }
        return finished ? .completed(first) : .timedOut
    }

    /// Equivalent to `regex.stringByReplacingMatches(in:range:withTemplate:)` over the whole
    /// string, or `.timedOut` past `budget`.
    static func replacingMatches(
        _ regex: NSRegularExpression,
        in string: String,
        template: String,
        budget: Duration = defaultBudget
    ) -> Outcome<String> {
        var matches: [NSTextCheckingResult] = []
        let finished = enumerate(regex, in: string, range: nil, budget: budget) { result in
            matches.append(result)
            return true
        }
        guard finished else { return .timedOut }
        let source = string as NSString
        var output = ""
        var cursor = 0
        for match in matches {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += regex.replacementString(for: match, in: string, offset: 0, template: template)
            cursor = NSMaxRange(match.range)
        }
        output += source.substring(from: cursor)
        return .completed(output)
    }

    /// Enumerates matches until `onMatch` returns false or the search ends (true), or the
    /// deadline passes (false).
    private static func enumerate(
        _ regex: NSRegularExpression,
        in string: String,
        range: NSRange?,
        budget: Duration,
        onMatch: (NSTextCheckingResult) -> Bool
    ) -> Bool {
        let deadline = ContinuousClock.now + budget
        let searchRange = range ?? NSRange(location: 0, length: (string as NSString).length)
        var timedOut = false
        regex.enumerateMatches(in: string, options: [.reportProgress], range: searchRange) { result, _, stop in
            if let result {
                if !onMatch(result) {
                    stop.pointee = true
                    return
                }
            }
            if ContinuousClock.now >= deadline {
                timedOut = true
                stop.pointee = true
            }
        }
        return !timedOut
    }
}
