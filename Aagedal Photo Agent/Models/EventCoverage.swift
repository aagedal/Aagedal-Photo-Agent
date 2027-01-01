import Foundation

/// Which guests have been photographed in a folder, worked out from **Person Shown** (not faces),
/// so it also counts photos tagged by hand or in another app. Names match by the guest identity
/// key (case, diacritics and spacing ignored), the same rule the guest list uses for duplicates
/// and the grid uses for "show photos of this guest".
nonisolated enum EventCoverage {
    struct Entry: Identifiable, Equatable, Sendable {
        let guest: EventGuest
        let photoCount: Int
        var id: UUID { guest.id }
        var isPhotographed: Bool { photoCount > 0 }
    }

    struct Summary: Equatable, Sendable {
        /// Not yet photographed first (in guest-list order), then photographed, fewest photos
        /// first so the thinly covered stand out.
        let entries: [Entry]
        let photographedCount: Int
        var guestCount: Int { entries.count }
        var notYetPhotographed: [Entry] { entries.filter { !$0.isPhotographed } }
        var photographed: [Entry] { entries.filter(\.isPhotographed) }
    }

    static func key(_ name: String) -> String {
        EventGuestNameMatching.identityKey(name)
    }

    /// `personShownPerPhoto` holds one Person Shown list per photo; a name repeated within one
    /// photo counts once.
    static func summary(guests: [EventGuest], personShownPerPhoto: [[String]]) -> Summary {
        var photosByKey: [String: Int] = [:]
        for names in personShownPerPhoto {
            var seen = Set<String>()
            for name in names {
                let k = key(name)
                guard !k.isEmpty, seen.insert(k).inserted else { continue }
                photosByKey[k, default: 0] += 1
            }
        }
        let entries = guests.map { guest in
            Entry(guest: guest, photoCount: photosByKey[key(guest.name)] ?? 0)
        }
        let missing = entries.filter { !$0.isPhotographed }
        let covered = entries.enumerated()
            .filter { $0.element.isPhotographed }
            .sorted { lhs, rhs in
                if lhs.element.photoCount != rhs.element.photoCount {
                    return lhs.element.photoCount < rhs.element.photoCount
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        return Summary(entries: missing + covered, photographedCount: covered.count)
    }

    /// True when `personShown` names the guest (by identity key).
    static func photo(_ personShown: [String], shows name: String) -> Bool {
        let wanted = key(name)
        guard !wanted.isEmpty else { return false }
        return personShown.contains { key($0) == wanted }
    }
}
