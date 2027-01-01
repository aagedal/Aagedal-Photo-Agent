import Foundation

/// Suggests library events for a folder from its photos' capture days: an event whose start–end
/// days cover a capture day is offered, the one covering the most photos first. Like the mission
/// suggestions, this only offers; nothing is set up without the user picking it.
nonisolated enum EventDateSuggestion {
    struct Suggestion: Equatable, Sendable {
        let event: PhotoEvent
        /// Photos whose capture day falls within the event's days.
        let matchingPhotoCount: Int
    }

    /// Parses the `YYYY-MM-DD…` / `YYYY:MM:DD…` capture-date strings the browser keeps into the
    /// start of that calendar day. nil when the string has no usable date.
    static func captureDay(from value: String, calendar: Calendar = .current) -> Date? {
        let prefix = String(value.trimmingCharacters(in: .whitespaces).prefix(10))
        let parts = prefix.split { $0 == "-" || $0 == ":" }
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = DateComponents(year: year, month: month, day: day)
        components.calendar = calendar
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }

    /// Events that cover any of `captureDays`, most matching photos first, then the nearest
    /// start date. Undated events never match.
    static func suggestions(
        captureDays: [Date],
        events: [PhotoEvent],
        calendar: Calendar = .current,
        limit: Int = 3
    ) -> [Suggestion] {
        guard !captureDays.isEmpty, limit > 0 else { return [] }
        var dayCounts: [Date: Int] = [:]
        for day in captureDays {
            dayCounts[calendar.startOfDay(for: day), default: 0] += 1
        }
        var result: [Suggestion] = []
        for event in events {
            guard let start = event.startDate else { continue }
            let firstDay = calendar.startOfDay(for: start)
            let lastDay = calendar.startOfDay(for: max(event.endDate ?? start, start))
            let count = dayCounts.reduce(0) { sum, entry in
                (entry.key >= firstDay && entry.key <= lastDay) ? sum + entry.value : sum
            }
            if count > 0 {
                result.append(Suggestion(event: event, matchingPhotoCount: count))
            }
        }
        return result
            .sorted { lhs, rhs in
                if lhs.matchingPhotoCount != rhs.matchingPhotoCount {
                    return lhs.matchingPhotoCount > rhs.matchingPhotoCount
                }
                let l = lhs.event.startDate ?? .distantPast
                let r = rhs.event.startDate ?? .distantPast
                if l != r { return l > r }
                return lhs.event.displayName.localizedStandardCompare(rhs.event.displayName) == .orderedAscending
            }
            .prefix(limit)
            .map { $0 }
    }
}
