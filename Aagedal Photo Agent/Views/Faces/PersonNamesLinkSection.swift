import SwiftUI

// How a Known Person links to Person Names, shown in the Known People window: a one-line
// status in the list, and a section with actions in the edit sidebar.
// Rules: docs/person-names-links-plan.md, "How a link is worked out".

/// One line under a person's name in the Known People list.
struct PersonNamesStatusLine: View {
    let personName: String
    let status: PersonNamesLinkStatus

    var body: some View {
        switch status {
        case .linked(let entry):
            Text(Self.placeLabel(entry))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .help("In Person Names: \(Self.placeLabel(entry))")
        case .linkedViaSynonym(let entry):
            tag("Listed as \(entry.name)", systemImage: "arrow.triangle.swap", color: .blue)
        case .moved:
            tag("Moved?", systemImage: "questionmark.circle", color: .orange)
        case .ambiguous:
            tag("Which \(personName)?", systemImage: "person.2", color: .orange)
        case .notFound:
            tag("Not in Person Names", systemImage: "list.bullet.indent", color: .secondary)
        }
    }

    /// "Sport › Fotball › Brann · Spiss"; "Top level" for an entry outside any category.
    static func placeLabel(_ entry: PersonNamesEntry) -> String {
        let place = entry.path.isEmpty ? String(localized: "Top level", comment: "Person Names: entry outside any category") : entry.pathLabel
        guard let title = entry.title else { return place }
        return "\(place) · \(title)"
    }

    private func tag(_ text: LocalizedStringKey, systemImage: String, color: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

/// The "Person Names" section of the Known People edit sidebar.
struct PersonNamesLinkSection: View {
    let person: KnownPerson
    /// Puts a name in the sidebar's Name field; the user saves to rename.
    let onUseName: (String) -> Void
    let onShowInPersonNames: (StructuredEditorNavigationRequest.Action) -> Void

    @State private var links = PersonNamesLinks.shared
    @State private var showingPicker = false
    @State private var busyEntry: PersonNamesEntry?
    @State private var errorMessage: String?
    @State private var pendingRenameHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let resolution = links.resolution(for: person) {
                content(for: resolution.status)
            } else {
                inactiveContent
            }
            if let pendingRenameHint {
                Text(pendingRenameHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: person.id) { _, _ in
            errorMessage = nil
            pendingRenameHint = nil
            showingPicker = false
        }
    }

    // MARK: - Content per status

    @ViewBuilder
    private func content(for status: PersonNamesLinkStatus) -> some View {
        switch status {
        case .linked(let entry):
            placeRow(entry)
            HStack {
                Button("Show in Person Names") { show(entry) }
                Button("Change…") { showingPicker = true }
                    .popover(isPresented: $showingPicker) { picker }
            }
            .controlSize(.small)

        case .linkedViaSynonym(let entry):
            Text("Listed as “\(entry.name)” in Person Names, with “\(person.name)” kept there as another name.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            placeRow(entry)
            HStack {
                Button("Use “\(entry.name)”") { useName(entry.name) }
                Button("Show in Person Names") { show(entry) }
            }
            .controlSize(.small)

        case .moved(let entry):
            Text("Now found under \(entry.path.isEmpty ? "the top level" : entry.pathLabel). Another person with this name was listed when the link was made, so check that it's the same person.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Same Person") { choose(entry) }
                    .disabled(busyEntry != nil)
                chooseEntryButton
            }
            .controlSize(.small)

        case .ambiguous(let entries):
            Text("More than one person in Person Names is called \(person.name). Which one is this?")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            entryButtons(entries)
            chooseEntryButton
                .controlSize(.small)

        case .notFound:
            Text("Not in Person Names.")
                .font(.callout)
            HStack {
                Button("Add to Person Names…") { onShowInPersonNames(.add(name: person.name)) }
                chooseEntryButton
            }
            .controlSize(.small)
            let suggestions = links.suggestions(for: person)
            if !suggestions.isEmpty {
                Text("Did you mean:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                entryButtons(suggestions)
            }
        }
    }

    @ViewBuilder
    private var inactiveContent: some View {
        Text("Titles and keywords for this person come from Person Names once they're listed there.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Button("Add to Person Names…") { onShowInPersonNames(.add(name: person.name)) }
            .controlSize(.small)
    }

    private func placeRow(_ entry: PersonNamesEntry) -> some View {
        Label(PersonNamesStatusLine.placeLabel(entry), systemImage: "list.bullet.indent")
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.head)
    }

    private func entryButtons(_ entries: [PersonNamesEntry]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(entries, id: \.self) { entry in
                Button {
                    choose(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                        Text(PersonNamesStatusLine.placeLabel(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .disabled(busyEntry != nil)
            }
        }
    }

    private var chooseEntryButton: some View {
        Button("Choose Entry…") { showingPicker = true }
            .popover(isPresented: $showingPicker) { picker }
    }

    private var picker: some View {
        PersonNamesEntryPicker(entries: links.resolver.entries) { entry in
            showingPicker = false
            choose(entry)
        }
    }

    // MARK: - Actions

    private func show(_ entry: PersonNamesEntry) {
        onShowInPersonNames(.showEntry(name: entry.name, path: entry.path))
    }

    private func useName(_ name: String) {
        onUseName(name)
        pendingRenameHint = String(localized: "Press Save to rename this person to “\(name)”.")
    }

    /// Remembers the chosen entry. If it has another name, the Name field gets that name too:
    /// links work by name, so the person has to carry the entry's name (or the entry has to list
    /// the person's name as a synonym) to stay linked.
    private func choose(_ entry: PersonNamesEntry) {
        errorMessage = nil
        busyEntry = entry
        let personID = person.id
        let currentName = person.name
        Task {
            defer { busyEntry = nil }
            do {
                try await links.confirm(entry, for: personID)
                if PersonNamesLinkResolver.key(entry.name) != PersonNamesLinkResolver.key(currentName) {
                    useName(entry.name)
                }
            } catch is CancellationError {
                // The library changed or closed meanwhile; nothing to report.
            } catch {
                errorMessage = String(localized: "Couldn't save the link: \(error.localizedDescription)")
            }
        }
    }
}

/// Searchable list of every Person Names entry.
private struct PersonNamesEntryPicker: View {
    let entries: [PersonNamesEntry]
    let onPick: (PersonNamesEntry) -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private static let displayLimit = 200

    private var matches: [PersonNamesEntry] {
        let needle = InlineMentionService.normalized(query)
        guard !needle.isEmpty else { return Array(entries.prefix(Self.displayLimit)) }
        var nameMatches: [PersonNamesEntry] = []
        var otherMatches: [PersonNamesEntry] = []
        for entry in entries {
            if InlineMentionService.normalized(entry.name).contains(needle)
                || entry.synonyms.contains(where: { InlineMentionService.normalized($0).contains(needle) }) {
                nameMatches.append(entry)
            } else if InlineMentionService.normalized(entry.pathLabel).contains(needle) {
                otherMatches.append(entry)
            }
            if nameMatches.count >= Self.displayLimit { break }
        }
        return Array((nameMatches + otherMatches).prefix(Self.displayLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search Person Names", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
            let results = matches
            if results.isEmpty {
                Text("No matching names")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(results, id: \.self) { entry in
                    Button {
                        onPick(entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.name)
                            Text(PersonNamesStatusLine.placeLabel(entry))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 320, height: 360)
        .onAppear { searchFocused = true }
    }
}
