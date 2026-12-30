import Foundation
import Observation

/// App-wide view of how Known People and team players link to Person Names. The resolver is
/// rebuilt whenever the list changes; views read statuses through this object so they update
/// with the list.
@MainActor
@Observable
final class PersonNamesLinks {
    static let shared = PersonNamesLinks(service: .personShown)

    @ObservationIgnored private let service: StructuredKeywordService
    @ObservationIgnored private var cache: (version: Int, resolver: PersonNamesLinkResolver)?
    @ObservationIgnored private var pendingNotes: [UUID: PersonNamesLinkNote] = [:]
    @ObservationIgnored private var drainTask: Task<Void, Never>?

    init(service: StructuredKeywordService) {
        self.service = service
    }

    /// Lookup over the current list. Reading it makes a view follow list changes.
    var resolver: PersonNamesLinkResolver {
        let version = service.version
        if let cache, cache.version == version { return cache.resolver }
        let built = PersonNamesLinkResolver(roots: service.roots)
        cache = (version, built)
        return built
    }

    /// Statuses are shown only when the list loaded from where it really lives and has people in
    /// it. An unused list, a failed read or an unreachable iCloud copy would otherwise mark
    /// everyone as "Not in Person Names".
    var isActive: Bool {
        !service.isLoading && !service.hasReadFailure && !service.isCloudStorageUnavailable
            && !resolver.entries.isEmpty
    }

    /// Whether names can be added right now: the list loaded from where it really lives. Unlike
    /// `isActive`, an empty list counts, so the first team can fill it.
    var canAddNames: Bool {
        !service.isLoading && !service.hasReadFailure && !service.isCloudStorageUnavailable
    }

    func resolution(for person: KnownPerson) -> PersonNamesLinkResolution? {
        guard isActive else { return nil }
        return resolver.resolve(name: person.name, note: person.personNamesLink)
    }

    /// For a team player or staff member; prefers an entry inside the team's own category.
    func status(forTeamMember name: String, teamName: String?) -> PersonNamesLinkStatus? {
        guard isActive, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return resolver.resolve(name: name, teamName: teamName)
    }

    func suggestions(for person: KnownPerson) -> [PersonNamesEntry] {
        guard isActive else { return [] }
        return resolver.suggestions(for: person.name, note: person.personNamesLink, title: person.role)
    }

    /// Saves notes that changed on their own: a first match, an unshared name that moved, or a
    /// name that has become shared. Written one at a time in the background, and only when they
    /// differ from what's stored, so repeated calls are cheap.
    func rememberQuietUpdates(for people: [KnownPerson]) {
        guard isActive else { return }
        let resolver = resolver
        for person in people {
            if let note = resolver.resolve(name: person.name, note: person.personNamesLink).updatedNote {
                pendingNotes[person.id] = note
            }
        }
        drainPendingNotes()
    }

    /// Records the user's choice of entry for a person ("Which Ole Olsen?", "Moved?",
    /// "Choose entry…"). Counts as an edit of the person.
    func confirm(_ entry: PersonNamesEntry, for personID: UUID) async throws {
        pendingNotes[personID] = nil
        let note = resolver.confirmedNote(for: entry)
        try await KnownPeopleService.shared.updatePersonNamesLinkInBackground(note, for: personID, userConfirmed: true)
    }

    private func drainPendingNotes() {
        guard drainTask == nil, !pendingNotes.isEmpty else { return }
        drainTask = Task { [weak self] in
            while let self, let (personID, note) = self.pendingNotes.first {
                self.pendingNotes[personID] = nil
                // A person deleted meanwhile, or a busy store, just skips this round; the next
                // list or people change computes the note again.
                try? await KnownPeopleService.shared.updatePersonNamesLinkInBackground(
                    note, for: personID, userConfirmed: false)
            }
            self?.drainTask = nil
        }
    }
}
