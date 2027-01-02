import Foundation

/// A face group named one letter off a guest on the folder's guest list ("Erika Norwich" and the
/// guest "Erica Norwich"). Maybe a typo, maybe two people: the face tools point it out, and the
/// photographer renames one side or says they are different people.
nonisolated struct GuestSpellingMismatch: Identifiable, Equatable, Sendable {
    let groupID: UUID
    let groupName: String
    let guestID: UUID
    let guestName: String

    var id: String { pairKey }

    /// The pair by names, for remembering "different people" in the folder's preferences.
    var pairKey: String { Self.pairKey(groupName: groupName, guestName: guestName) }

    static func pairKey(groupName: String, guestName: String) -> String {
        "\(EventGuestNameMatching.identityKey(groupName))|\(EventGuestNameMatching.identityKey(guestName))"
    }

    /// Name combinations above this are too many to compare on every change (a guest list of
    /// thousands against hundreds of named groups); the check then stays quiet.
    static let maxComparisons = 50_000

    /// Every named group and guest whose names are near but not equal (the guest-list
    /// possible-duplicate rule), skipping pairs marked as different people. A guest some group is
    /// named exactly after is found, and a group named exactly after a guest is that guest, so
    /// neither is compared further.
    static func find(
        guests: [EventGuest],
        groups: [(id: UUID, name: String)],
        differentPeople: Set<String> = []
    ) -> [GuestSpellingMismatch] {
        let groupKeys = Set(groups.map { EventGuestNameMatching.identityKey($0.name) })
        let guestKeys = Set(guests.map { EventGuestNameMatching.identityKey($0.name) })
        let openGuests = guests.filter { !groupKeys.contains(EventGuestNameMatching.identityKey($0.name)) }
        let openGroups = groups.filter { !guestKeys.contains(EventGuestNameMatching.identityKey($0.name)) }
        guard !openGuests.isEmpty, !openGroups.isEmpty,
              openGuests.count * openGroups.count <= maxComparisons else { return [] }

        var result: [GuestSpellingMismatch] = []
        var seen = Set<String>()
        for group in openGroups {
            for guest in openGuests where EventGuestNameMatching.isPossibleDuplicate(group.name, guest.name) {
                let mismatch = GuestSpellingMismatch(
                    groupID: group.id, groupName: group.name, guestID: guest.id, guestName: guest.name
                )
                guard !differentPeople.contains(mismatch.pairKey), seen.insert(mismatch.pairKey).inserted else { continue }
                result.append(mismatch)
            }
        }
        return result
    }
}
