import Foundation

// Adding a team's players and staff to Person Names. Pure functions over a list snapshot, so
// the preview and the write use exactly the same logic. Nothing here touches the file; the
// sheet writes the result with one `saveTree(expectedText:)`.
// See docs/person-names-links-plan.md, "Importing a team into Person Names".

nonisolated enum PersonNamesTeamImport {
    /// A roster player or staff member as the import sees it. Jersey numbers are never copied
    /// into Person Names; `detail` only labels the row.
    struct Member: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
        /// Staff get their role as the entry's `@title`; players get none.
        let title: String?
        /// "#10" for players, the role for staff.
        let detail: String
        let isStaff: Bool
    }

    enum RowState: Equatable, Sendable {
        /// Not in Person Names: will be added.
        case new
        /// Already inside the destination category: nothing to do.
        case alreadyHere
        /// The name (or a synonym) is somewhere else: a transfer, or a namesake.
        case elsewhere([PersonNamesEntry])
    }

    enum Decision: Hashable, Sendable {
        /// Leave Person Names as it is for this person.
        case skip
        /// Add a new entry in the destination (for an elsewhere row: "Add here too").
        case add
        /// Move the one existing entry, with everything under it, into the destination.
        case moveHere
    }

    struct Row: Identifiable, Equatable, Sendable {
        let member: Member
        let state: RowState
        var id: UUID { member.id }

        var availableDecisions: [Decision] {
            switch state {
            case .new: [.add, .skip]
            case .alreadyHere: []
            // Which of several entries to move would be a guess, so only adding is offered.
            case .elsewhere(let entries): entries.count == 1 ? [.skip, .moveHere, .add] : [.skip, .add]
            }
        }

        /// New names are added; a name found elsewhere is left alone until the user decides.
        var defaultDecision: Decision {
            switch state {
            case .new: .add
            case .alreadyHere, .elsewhere: .skip
            }
        }
    }

    struct Result: Equatable, Sendable {
        let roots: [StructuredKeyword]
        let added: Int
        let moved: Int
        var changesSomething: Bool { added > 0 || moved > 0 }
    }

    // MARK: - Members

    /// Roster players then staff, in editor order, without blank or repeated names.
    static func members(roster: [RosterPlayer], staff: [TeamStaffMember]) -> [Member] {
        var seen: Set<String> = []
        var members: [Member] = []
        func append(_ member: Member) {
            let key = PersonNamesLinkResolver.key(member.name)
            guard !key.isEmpty, seen.insert(key).inserted else { return }
            members.append(member)
        }
        for player in roster {
            append(Member(id: player.id, name: player.playerName.trimmingCharacters(in: .whitespacesAndNewlines),
                          title: nil, detail: "#\(player.number)", isStaff: false))
        }
        for person in staff {
            append(Member(id: person.id, name: person.trimmedName,
                          title: person.displayRole, detail: person.displayRole, isStaff: true))
        }
        return members
    }

    // MARK: - Destination

    /// Parses a destination typed as "Sport › Fotball › Brann" (">" and "/" also work).
    static func parsePath(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "›" || $0 == ">" || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func formatPath(_ path: [String]) -> String {
        path.joined(separator: " › ")
    }

    /// Where the team should go:
    /// 1. an existing category named like the team (preferring one under this sport),
    /// 2. else inside this sport's category (the remembered one, else one named like the sport
    ///    in any language),
    /// 3. else `[top level] › [sport] › [team]`, reusing an existing top level, with new names
    ///    in `language`.
    static func proposedDestination(
        teamName rawTeamName: String,
        sport: TeamSport,
        roots: [StructuredKeyword],
        language: PersonNamesCategoryLanguage,
        rememberedSportPath: [String]? = nil
    ) -> [String] {
        let teamName = rawTeamName.trimmingCharacters(in: .whitespacesAndNewlines)
        let categories = categoryPaths(in: roots)
        let teamKey = PersonNamesLinkResolver.key(teamName)

        if !teamKey.isEmpty {
            let named = categories.filter { candidate in
                ([candidate.node.name] + candidate.node.synonyms).contains { PersonNamesLinkResolver.key($0) == teamKey }
            }
            let underSport = named.filter { $0.path.dropLast().contains { PersonNamesCategoryVocabulary.isName($0, of: sport) } }
            let underSports = named.filter { $0.path.dropLast().contains(where: PersonNamesCategoryVocabulary.isSportsCategoryName) }
            if let best = underSport.first ?? underSports.first ?? (named.count == 1 ? named.first : nil) {
                return best.path
            }
        }

        let teamLevel = teamName.isEmpty ? [] : [teamName]
        if sport != .other {
            if let rememberedSportPath, !rememberedSportPath.isEmpty,
               existingDepth(of: rememberedSportPath, in: roots) == rememberedSportPath.count {
                return resolvedNames(of: rememberedSportPath, in: roots) + teamLevel
            }
            let sportCategories = categories.filter { candidate in
                ([candidate.node.name] + candidate.node.synonyms).contains { PersonNamesCategoryVocabulary.isName($0, of: sport) }
            }
            let underTop = sportCategories.filter { $0.path.dropLast().contains(where: PersonNamesCategoryVocabulary.isTopLevelName) }
            if let best = underTop.first ?? sportCategories.first {
                return best.path + teamLevel
            }
        }

        let top = roots.first { root in
            (root.isContainer || root.hasChildren)
                && ([root.name] + root.synonyms).contains(where: PersonNamesCategoryVocabulary.isTopLevelName)
        }?.name ?? PersonNamesCategoryVocabulary.topLevelName(in: language)
        let sportLevel = PersonNamesCategoryVocabulary.sportName(sport, in: language).map { [$0] } ?? []
        return [top] + sportLevel + teamLevel
    }

    /// How many leading components of `path` already exist as categories.
    static func existingDepth(of path: [String], in roots: [StructuredKeyword]) -> Int {
        var level = roots
        for (depth, component) in path.enumerated() {
            guard let index = categoryIndex(named: component, in: level) else { return depth }
            level = level[index].children
        }
        return path.count
    }

    /// Every category (a container, or an entry with entries under it) with its full path.
    static func categoryPaths(in roots: [StructuredKeyword]) -> [(path: [String], node: StructuredKeyword)] {
        var result: [(path: [String], node: StructuredKeyword)] = []
        func walk(_ node: StructuredKeyword, parent: [String]) {
            let path = parent + [node.name]
            if node.isContainer || node.hasChildren { result.append((path, node)) }
            for child in node.children { walk(child, parent: path) }
        }
        for root in roots { walk(root, parent: []) }
        return result
    }

    /// The path spelled as the existing categories spell it (a remembered path may differ in case).
    private static func resolvedNames(of path: [String], in roots: [StructuredKeyword]) -> [String] {
        var level = roots
        var names: [String] = []
        for component in path {
            guard let index = categoryIndex(named: component, in: level) else { return names + path.dropFirst(names.count) }
            names.append(level[index].name)
            level = level[index].children
        }
        return names
    }

    /// The category to descend into for a path component: a `[Container]` first, then an entry
    /// that already has entries under it. A plain entry (a person) is never used as a category.
    private static func categoryIndex(named name: String, in level: [StructuredKeyword]) -> Int? {
        let key = PersonNamesLinkResolver.key(name)
        guard !key.isEmpty else { return nil }
        if let index = level.firstIndex(where: { $0.isContainer && PersonNamesLinkResolver.key($0.name) == key }) {
            return index
        }
        return level.firstIndex { $0.hasChildren && PersonNamesLinkResolver.key($0.name) == key }
    }

    // MARK: - Rows

    static func rows(members: [Member], roots: [StructuredKeyword], destination: [String]) -> [Row] {
        let entries = PersonNamesLinkResolver(roots: roots).entries
        let destinationKeys = destination.map(PersonNamesLinkResolver.key)
        return members.map { member in
            let key = PersonNamesLinkResolver.key(member.name)
            let matches = entries.filter { entry in
                PersonNamesLinkResolver.key(entry.name) == key
                    || entry.synonyms.contains { PersonNamesLinkResolver.key($0) == key }
            }
            let here = matches.contains { entry in
                entry.path.count >= destinationKeys.count
                    && zip(entry.path, destinationKeys).allSatisfy { PersonNamesLinkResolver.key($0) == $1 }
            }
            let state: RowState = here ? .alreadyHere : (matches.isEmpty ? .new : .elsewhere(matches))
            return Row(member: member, state: state)
        }
    }

    // MARK: - Applying

    /// The list with the chosen rows added or moved into `destination`, creating any missing
    /// categories as `[Container]`s. Rows land in member order after what's already there.
    /// Players removed from a roster are never deleted from Person Names.
    static func apply(
        rows: [Row],
        decisions: [UUID: Decision],
        to roots: [StructuredKeyword],
        destination: [String]
    ) -> Result {
        guard !destination.isEmpty else { return Result(roots: roots, added: 0, moved: 0) }
        func decision(for row: Row) -> Decision {
            let chosen = decisions[row.id] ?? row.defaultDecision
            return row.availableDecisions.contains(chosen) ? chosen : .skip
        }

        // Pull out the entries being moved, by their position in tree order (the order
        // `PersonNamesLinkResolver` numbers entries in).
        var moveOrders: [Int: Member] = [:]
        for row in rows where decision(for: row) == .moveHere {
            if case .elsewhere(let entries) = row.state, entries.count == 1 {
                moveOrders[entries[0].order] = row.member
            }
        }
        var removed: [Int: StructuredKeyword] = [:]
        var counter = 0
        func prune(_ nodes: [StructuredKeyword]) -> [StructuredKeyword] {
            nodes.compactMap { node in
                let isEntry = node.isKeyword && !node.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let order = isEntry ? counter : nil
                if isEntry { counter += 1 }
                if let order, moveOrders[order] != nil {
                    removed[order] = node
                    // Skip the subtree's entries in the numbering, as the resolver counted them.
                    counter += entryCount(in: node.children)
                    return nil
                }
                return node.replacingChildren(prune(node.children))
            }
        }
        var tree = moveOrders.isEmpty ? roots : prune(roots)

        var incoming: [StructuredKeyword] = []
        var added = 0
        var moved = 0
        for row in rows {
            switch decision(for: row) {
            case .skip:
                continue
            case .add:
                incoming.append(StructuredKeyword(name: row.member.name, kind: .keyword, title: row.member.title))
                added += 1
            case .moveHere:
                guard case .elsewhere(let entries) = row.state, entries.count == 1,
                      let node = removed[entries[0].order] else { continue }
                incoming.append(node.title == nil && row.member.title != nil ? node.replacingTitle(row.member.title) : node)
                moved += 1
            }
        }
        guard !incoming.isEmpty else { return Result(roots: roots, added: 0, moved: 0) }
        tree = insert(incoming, at: destination[...], into: tree)
        return Result(roots: tree, added: added, moved: moved)
    }

    private static func entryCount(in nodes: [StructuredKeyword]) -> Int {
        nodes.reduce(0) { total, node in
            let isEntry = node.isKeyword && !node.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return total + (isEntry ? 1 : 0) + entryCount(in: node.children)
        }
    }

    private static func insert(
        _ incoming: [StructuredKeyword],
        at path: ArraySlice<String>,
        into level: [StructuredKeyword]
    ) -> [StructuredKeyword] {
        guard let component = path.first else { return level + incoming }
        var level = level
        if let index = categoryIndex(named: component, in: level) {
            let node = level[index]
            level[index] = node.replacingChildren(insert(incoming, at: path.dropFirst(), into: node.children))
        } else {
            level.append(StructuredKeyword(
                name: component, kind: .container,
                children: insert(incoming, at: path.dropFirst(), into: [])
            ))
        }
        return level
    }
}

private extension StructuredKeyword {
    nonisolated func replacingChildren(_ children: [StructuredKeyword]) -> StructuredKeyword {
        StructuredKeyword(id: id, name: name, kind: kind, title: title, synonyms: synonyms,
                          relatedKeywords: relatedKeywords, children: children)
    }

    nonisolated func replacingTitle(_ title: String?) -> StructuredKeyword {
        StructuredKeyword(id: id, name: name, kind: kind, title: title, synonyms: synonyms,
                          relatedKeywords: relatedKeywords, children: children)
    }
}
