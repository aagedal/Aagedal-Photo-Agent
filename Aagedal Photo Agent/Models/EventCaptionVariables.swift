import Foundation

/// Values for the event metadata variables, taken from the folder's guest list:
///
/// - `{event}`: the event's name.
/// - `{eventVenue}`: the venue, with the city after a comma when both are set.
/// - `{guestRole}` / `{guestAffiliation}`: the role or affiliation of the guests named in this
///   photo's Person Shown, in Person Shown order, joined with ", " (repeats and blanks dropped).
///
/// Folder facts like the match variables, resolved per image before ordinary interpolation. They
/// travel inside `SportsMatchVariables` so every place that resolves those resolves these too.
nonisolated struct EventCaptionVariables: Sendable, Equatable {
    var eventName: String
    var venue: String
    var guestRoles: [String]
    var guestAffiliations: [String]

    static let empty = EventCaptionVariables(eventName: "", venue: "", guestRoles: [], guestAffiliations: [])

    init(eventName: String, venue: String, guestRoles: [String], guestAffiliations: [String]) {
        self.eventName = eventName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.venue = venue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.guestRoles = Self.cleanedList(guestRoles)
        self.guestAffiliations = Self.cleanedList(guestAffiliations)
    }

    /// `personShown` is the photo's Person Shown list; guests match by the guest identity key
    /// (case, accents and spacing ignored).
    init(event: PhotoEvent?, personShown: [String]) {
        guard let event else {
            self = .empty
            return
        }
        let venueParts = [event.venue, event.city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var guestsByKey: [String: EventGuest] = [:]
        for guest in event.guests {
            let key = EventGuestNameMatching.identityKey(guest.name)
            if !key.isEmpty, guestsByKey[key] == nil { guestsByKey[key] = guest }
        }
        let shownGuests = personShown.compactMap { guestsByKey[EventGuestNameMatching.identityKey($0)] }
        self.init(
            eventName: event.name,
            venue: venueParts.joined(separator: ", "),
            guestRoles: shownGuests.compactMap(\.role),
            guestAffiliations: shownGuests.compactMap(\.affiliation)
        )
    }

    private static func cleanedList(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value.lowercased()).inserted else { return nil }
            return value
        }
    }

    // MARK: - Tokens

    static let eventToken = "{event}"
    static let venueToken = "{eventVenue}"
    static let guestRoleToken = "{guestRole}"
    static let guestAffiliationToken = "{guestAffiliation}"
    static let allTokens = [eventToken, venueToken, guestRoleToken, guestAffiliationToken]

    /// Regex alternation (inside `{…}`) for every event token.
    static let tokenAlternation = #"event|eventVenue|guestRole|guestAffiliation"#

    static func isEventToken(_ token: String) -> Bool {
        allTokens.contains(token)
    }

    /// The value for an event token, or nil when `token` is not one.
    func value(for token: String) -> String? {
        switch token {
        case Self.eventToken: return eventName
        case Self.venueToken: return venue
        case Self.guestRoleToken: return guestRoles.joined(separator: ", ")
        case Self.guestAffiliationToken: return guestAffiliations.joined(separator: ", ")
        default: return nil
        }
    }
}
