import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// In-app drag of guests from one event's table onto another event in the list.
    nonisolated static let photoAgentEventGuests = UTType(
        exportedAs: "com.aagedal.photo-agent.event-guests",
        conformingTo: .data
    )
}

/// What a guest drag carries: the guests themselves (so the drop never depends on the source
/// event's unsaved editor state) and where they came from.
nonisolated struct EventGuestDragPayload: Codable, Sendable {
    let sourceEventID: UUID
    let guests: [EventGuest]
}

/// A one-shot instruction from the library to the editor of the selected event.
struct EventEditorCommand: Equatable {
    enum Action: Equatable {
        /// Guests moved to another event: drop them from this one.
        case removeGuests(Set<UUID>)
        case duplicateAsNextEdition
    }

    let id = UUID()
    let eventID: UUID
    let action: Action
}

/// Guests being copied or moved onto another event whose preview needs a decision.
struct EventGuestTransferRequest: Identifiable {
    let id = UUID()
    let sourceEventID: UUID
    let targetEventID: UUID
    let guests: [EventGuest]
    let move: Bool
}

nonisolated enum EventTimeFilter: String, CaseIterable, Hashable {
    case all, upcoming, past

    var displayName: String {
        switch self {
        case .all: String(localized: "All", comment: "Events filter: every event")
        case .upcoming: String(localized: "Upcoming", comment: "Events filter")
        case .past: String(localized: "Past", comment: "Events filter")
        }
    }
}

/// Filtering and year grouping for the events list, kept out of the view so it can be tested.
nonisolated enum EventLibraryFilter {
    struct YearGroup: Hashable {
        /// nil for events without a date.
        let year: Int?
        let events: [PhotoEvent]
    }

    static func filter(
        _ events: [PhotoEvent],
        query: String,
        time: EventTimeFilter,
        year: Int?,
        kind: EventKind?,
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> [PhotoEvent] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return events.filter { event in
            switch time {
            case .all: break
            case .upcoming: guard event.isUpcoming(today: today, calendar: calendar) == true else { return false }
            case .past: guard event.isUpcoming(today: today, calendar: calendar) == false else { return false }
            }
            if let year, event.year(calendar: calendar) != year { return false }
            if let kind, event.kind != kind { return false }
            guard !needle.isEmpty else { return true }
            let haystack = [event.name, event.venue ?? "", event.city ?? "", event.kind.displayName]
                + event.guests.map(\.name)
            return haystack.contains { $0.localizedStandardContains(needle) }
        }
    }

    /// Newest year first, undated last. Upcoming lists read soonest-first within a year.
    static func groupedByYear(
        _ events: [PhotoEvent],
        soonestFirst: Bool,
        calendar: Calendar = .current
    ) -> [YearGroup] {
        let byYear = Dictionary(grouping: events) { $0.year(calendar: calendar) }
        let years = byYear.keys.sorted { lhs, rhs in
            switch (lhs, rhs) {
            case let (l?, r?): return soonestFirst ? l < r : l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return false
            }
        }
        return years.map { year in
            var events = byYear[year] ?? []
            if soonestFirst { events.reverse() }
            return YearGroup(year: year, events: events)
        }
    }
}

/// The events list + editor split. Embedded in the library sheet ("Teams | Events") and in
/// Settings ▸ People and Groups ▸ Events, like `TeamsLibraryContent`.
struct EventsLibraryContent: View {
    @State private var store = EventStore.shared
    @State private var selection: UUID?
    @State private var searchText = ""
    @State private var timeFilter: EventTimeFilter = .all
    @State private var yearFilter: Int?
    @State private var kindFilter: EventKind?
    @State private var showDeleteAlert = false
    @State private var deletionErrorMessage: String?
    /// Autosave has no Save button, so a failed write must say so or the edit is lost on relaunch.
    @State private var saveErrorMessage: String?
    @State private var editorCommand: EventEditorCommand?
    @State private var dropTargetID: UUID?
    @State private var transferRequest: EventGuestTransferRequest?
    @State private var transferStatus: String?
    @State private var transferStatusTask: Task<Void, Never>?
    /// Changes from AI clients waiting for review (only queued while Events iCloud sync is on).
    @State private var pendingImportCount = 0
    @State private var showImportReview = false

    private var filteredEvents: [PhotoEvent] {
        EventLibraryFilter.filter(
            store.allEvents(),
            query: searchText,
            time: timeFilter,
            year: yearFilter,
            kind: kindFilter
        )
    }

    private var presentYears: [Int] {
        Set(store.allEvents().compactMap { $0.year() }).sorted(by: >)
    }

    private var presentKinds: [EventKind] {
        let used = Set(store.allEvents().map(\.kind))
        let builtIns = EventKind.builtIns.filter { used.contains($0) }
        let custom = used.filter(\.isCustom).sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        return builtIns + custom
    }

    var body: some View {
        HStack(spacing: 0) {
            eventList
                .frame(width: 256)
            Divider()
            editor
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            await store.loadIfNeeded()
        }
        .sheet(item: $transferRequest) { request in
            transferSheet(for: request)
        }
        .sheet(isPresented: $showImportReview, onDismiss: { Task { await refreshPendingImportCount() } }) {
            EventImportReviewView()
        }
        .task {
            while !Task.isCancelled {
                await refreshPendingImportCount()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .alert("Delete this event?", isPresented: $showDeleteAlert) {
            Button("Delete", role: .destructive) { deleteSelectedEvent() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the event and its guest list from the library on all your devices.")
        }
        .alert(
            "Deletion Not Completed",
            isPresented: Binding(
                get: { deletionErrorMessage != nil },
                set: { if !$0 { deletionErrorMessage = nil } }
            )
        ) {
            Button("OK") { deletionErrorMessage = nil }
        } message: {
            Text(deletionErrorMessage ?? "")
        }
        .alert(
            "Event Not Saved",
            isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { if !$0 { saveErrorMessage = nil } }
            )
        ) {
            Button("OK") { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
        .onDisappear { transferStatusTask?.cancel() }
    }

    // MARK: List

    private func refreshPendingImportCount() async {
        let count = await Task.detached(priority: .utility) { EventStore.pendingAgentProposalCount() }.value
        if count != pendingImportCount { pendingImportCount = count }
    }

    /// Only while something waits: events and guest lists from AI clients to review.
    @ViewBuilder
    private var pendingImportsBanner: some View {
        if pendingImportCount > 0 {
            Button { showImportReview = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(pendingImportCount == 1
                         ? String(localized: "1 event change to review")
                         : String(localized: "\(pendingImportCount) event changes to review"))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Review Changes")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Events and guests submitted by your AI client wait here until you apply or reject them."))
            Divider()
        }
    }

    private var eventList: some View {
        VStack(spacing: 0) {
            pendingImportsBanner
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search events and guests", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                            .foregroundStyle(.secondary)
                    }
                }
                Picker("When", selection: $timeFilter) {
                    ForEach(EventTimeFilter.allCases, id: \.self) { filter in
                        Text(filter.displayName).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                HStack(spacing: 6) {
                    yearMenu
                    Spacer(minLength: 4)
                    kindMenu
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            let groups = EventLibraryFilter.groupedByYear(filteredEvents, soonestFirst: timeFilter == .upcoming)
            List(selection: $selection) {
                ForEach(groups, id: \.year) { group in
                    Section {
                        ForEach(group.events) { event in
                            eventRow(event)
                                .tag(event.id)
                        }
                    } header: {
                        Text(yearHeader(group))
                            .font(.caption.weight(.semibold))
                    }
                }
            }
            .overlay {
                if groups.isEmpty {
                    Text(store.allEvents().isEmpty ? "No events yet" : "No matching events")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let transferStatus {
                Text(transferStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .transition(.opacity)
            }

            Divider()

            HStack(spacing: 4) {
                Button(action: addEvent) {
                    Image(systemName: "plus")
                }
                .help("Add an event")
                .accessibilityLabel("Add an event")

                Button { showDeleteAlert = true } label: {
                    Image(systemName: "trash")
                }
                .help("Delete the selected event")
                .accessibilityLabel("Delete the selected event")
                .disabled(selection == nil)

                Spacer()

                Button {
                    if let id = selection { duplicateAsNextEdition(eventID: id) }
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .help("Duplicate as Next Edition: same guests and type, dates one year later")
                .accessibilityLabel("Duplicate as Next Edition")
                .disabled(selection == nil)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private var yearMenu: some View {
        Menu {
            Button { yearFilter = nil } label: {
                Label("All years", systemImage: yearFilter == nil ? "checkmark" : "calendar")
            }
            if !presentYears.isEmpty {
                Divider()
                ForEach(presentYears, id: \.self) { year in
                    Button { yearFilter = year } label: {
                        if yearFilter == year {
                            Label(String(year), systemImage: "checkmark")
                        } else {
                            Text(String(year))
                        }
                    }
                }
            }
        } label: {
            Label(yearFilter.map(String.init) ?? String(localized: "All years"), systemImage: "calendar")
                .font(.caption)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var kindMenu: some View {
        Menu {
            Button { kindFilter = nil } label: {
                Label("All types", systemImage: kindFilter == nil ? "checkmark" : "line.3.horizontal.decrease.circle")
            }
            if !presentKinds.isEmpty {
                Divider()
                ForEach(presentKinds, id: \.self) { kind in
                    Button { kindFilter = kind } label: {
                        Label(kind.displayName, systemImage: kindFilter == kind ? "checkmark" : kind.symbolName)
                    }
                }
            }
        } label: {
            Label(
                kindFilter?.displayName ?? String(localized: "All types"),
                systemImage: kindFilter?.symbolName ?? "line.3.horizontal.decrease.circle"
            )
            .font(.caption)
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func yearHeader(_ group: EventLibraryFilter.YearGroup) -> String {
        guard let year = group.year else {
            return String(localized: "No Date (\(group.events.count))")
        }
        return "\(String(year)) (\(group.events.count))"
    }

    private func eventRow(_ event: PhotoEvent) -> some View {
        HStack(spacing: 8) {
            Image(systemName: event.kind.symbolName)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
                .help(event.kind.displayName)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.displayName)
                    .lineLimit(1)
                Text(EventLibraryFormatting.subtitle(for: event))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if event.guestsNeedingReview > 0 {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                    .help("Some guests need review")
                    .accessibilityLabel("Some guests need review")
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .opacity(dropTargetID == event.id ? 1 : 0)
        )
        .onDrop(
            of: [.photoAgentEventGuests],
            isTargeted: Binding(
                get: { dropTargetID == event.id },
                set: { targeted in
                    if targeted { dropTargetID = event.id } else if dropTargetID == event.id { dropTargetID = nil }
                }
            )
        ) { providers in
            handleGuestDrop(providers, onto: event.id)
        }
        .contextMenu {
            Button("Duplicate as Next Edition") { duplicateAsNextEdition(eventID: event.id) }
            Divider()
            Button("Delete…", role: .destructive) {
                selection = event.id
                showDeleteAlert = true
            }
        }
    }

    // MARK: Editor

    @ViewBuilder
    private var editor: some View {
        if let id = selection, let event = store.event(byID: id) {
            EventEditorView(
                event: event,
                store: store,
                otherEvents: store.allEvents().filter { $0.id != id },
                command: editorCommand,
                onSaveFailure: reportSaveFailure,
                onDuplicate: saveNextEdition,
                onTransfer: beginTransfer
            )
        } else {
            ContentUnavailableView("No Event Selected", systemImage: "ticket",
                                   description: Text("Select an event, or add one with +."))
        }
    }

    private func reportSaveFailure(_ error: Error) {
        // A superseded debounced save is replaced by the next one, not lost.
        guard !(error is CancellationError) else { return }
        saveErrorMessage = String(localized: "Your latest event changes couldn't be saved. \(UserFacingErrorCause.sentence(for: error)) Edit the event again to retry.")
    }

    private func addEvent() {
        // Clear filters so the new event is visible in the list.
        searchText = ""
        timeFilter = .all
        yearFilter = nil
        kindFilter = nil
        let event = PhotoEvent(name: "", kind: .other, startDate: Calendar.current.startOfDay(for: Date()))
        Task { @MainActor in
            do {
                if let saved = try await store.upsert(event) {
                    selection = saved.id
                }
            } catch {
                reportSaveFailure(error)
            }
        }
    }

    private func deleteSelectedEvent() {
        guard let id = selection else { return }
        Task { @MainActor in
            do {
                try await store.delete(id: id)
                selection = nil
            } catch {
                deletionErrorMessage = error.localizedDescription
            }
        }
    }

    /// The selected event may have edits still waiting for autosave, so its editor builds the copy.
    private func duplicateAsNextEdition(eventID: UUID) {
        if eventID == selection {
            editorCommand = EventEditorCommand(eventID: eventID, action: .duplicateAsNextEdition)
        } else if let event = store.event(byID: eventID) {
            saveNextEdition(of: event)
        }
    }

    private func saveNextEdition(of event: PhotoEvent) {
        let edition = EventEdition.nextEdition(of: event)
        searchText = ""
        timeFilter = .all
        yearFilter = nil
        kindFilter = nil
        Task { @MainActor in
            do {
                if let saved = try await store.upsert(edition) {
                    selection = saved.id
                }
            } catch {
                reportSaveFailure(error)
            }
        }
    }

    // MARK: Guest transfer

    private func handleGuestDrop(_ providers: [NSItemProvider], onto targetID: UUID) -> Bool {
        dropTargetID = nil
        // Option-drag moves, a plain drag copies (as in Finder).
        let move = NSEvent.modifierFlags.contains(.option)
        let typeID = UTType.photoAgentEventGuests.identifier
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeID) }
        guard !matching.isEmpty else { return false }
        for provider in matching {
            provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                guard let data,
                      let payload = try? JSONDecoder().decode(EventGuestDragPayload.self, from: data) else { return }
                Task { @MainActor in
                    beginTransfer(payload.guests, from: payload.sourceEventID, to: targetID, move: move)
                }
            }
        }
        return true
    }

    /// Copies (or moves) guests onto another event through the shared bulk-add path. Without
    /// possible duplicates it commits at once; otherwise the preview asks first.
    private func beginTransfer(_ guests: [EventGuest], from sourceID: UUID, to targetID: UUID, move: Bool) {
        guard sourceID != targetID, !guests.isEmpty, let target = store.event(byID: targetID) else { return }
        // A multi-row drag can hand over one payload per row; keep each guest once.
        var seen = Set<UUID>()
        let unique = guests.filter { seen.insert($0.id).inserted }
        let plan = EventGuestBulkAdd.plan(unique.map(EventGuestCandidate.init(copying:)), existing: target.guests)
        if plan.possibleDuplicateCount > 0 {
            transferRequest = EventGuestTransferRequest(
                sourceEventID: sourceID, targetEventID: targetID, guests: unique, move: move
            )
        } else {
            commitTransfer(unique, from: sourceID, to: targetID, move: move, resolutions: [:])
        }
    }

    private func commitTransfer(
        _ guests: [EventGuest],
        from sourceID: UUID,
        to targetID: UUID,
        move: Bool,
        resolutions: [Int: EventGuestBulkAdd.Resolution]
    ) {
        guard let target = store.event(byID: targetID) else { return }
        let candidates = guests.map(EventGuestCandidate.init(copying:))
        Task { @MainActor in
            do {
                let result = try await store.addGuests(
                    candidates,
                    toEventID: targetID,
                    expectedRevision: target.revision,
                    provenance: .copied(fromEventID: sourceID),
                    needsReview: false,
                    resolutions: resolutions
                )
                if move {
                    // Everything that is now on the target leaves the source; a possible duplicate
                    // the user chose to skip stays where it was.
                    let skippedByChoice = Set(result.possibleDuplicates.filter { $0.resolution == .skip }.map(\.row))
                    let moved = Set(guests.enumerated().filter { !skippedByChoice.contains($0.offset) }.map(\.element.id))
                    if !moved.isEmpty {
                        editorCommand = EventEditorCommand(eventID: sourceID, action: .removeGuests(moved))
                    }
                }
                showTransferStatus(EventLibraryFormatting.transferSummary(
                    result, targetName: target.displayName, moved: move
                ))
            } catch {
                showTransferStatus(String(localized: "Guests not copied: \(error.localizedDescription)"))
            }
        }
    }

    private func showTransferStatus(_ text: String) {
        transferStatusTask?.cancel()
        withAnimation { transferStatus = text }
        transferStatusTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation { transferStatus = nil }
        }
    }

    @ViewBuilder
    private func transferSheet(for request: EventGuestTransferRequest) -> some View {
        if let target = store.event(byID: request.targetEventID) {
            EventGuestImportSheet(
                mode: .transfer(
                    candidates: request.guests.map(EventGuestCandidate.init(copying:)),
                    move: request.move
                ),
                targetName: target.displayName,
                existingGuests: target.guests,
                onCancel: { transferRequest = nil },
                onCommit: { _, resolutions in
                    transferRequest = nil
                    commitTransfer(
                        request.guests,
                        from: request.sourceEventID,
                        to: request.targetEventID,
                        move: request.move,
                        resolutions: resolutions
                    )
                }
            )
        }
    }
}

/// Display strings shared by the events list and editor.
enum EventLibraryFormatting {
    static func dateRange(for event: PhotoEvent) -> String? {
        guard let start = event.startDate else { return nil }
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        if let end = event.endDate, end > start {
            return formatter.string(from: start, to: end)
        }
        return start.formatted(date: .abbreviated, time: .omitted)
    }

    static func guestCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 guest") : String(localized: "\(count) guests")
    }

    static func subtitle(for event: PhotoEvent) -> String {
        let guests = guestCount(event.guests.count)
        if let dates = dateRange(for: event) {
            return "\(dates) · \(guests)"
        }
        return guests
    }

    static func transferSummary(_ result: EventGuestBulkAdd.Result, targetName: String, moved: Bool) -> String {
        let added = result.addedGuestIDs.count
        let merged = result.mergedGuestIDs.count
        if added == 0, merged == 0 {
            return moved
                ? String(localized: "Moved to “\(targetName)”: every guest was already there.")
                : String(localized: "Every guest is already on “\(targetName)”.")
        }
        var sentences: [String] = []
        if added > 0 {
            sentences.append(added == 1
                ? String(localized: "Added 1 guest to “\(targetName)”.")
                : String(localized: "Added \(added) guests to “\(targetName)”."))
        }
        if merged > 0 {
            sentences.append(merged == 1
                ? String(localized: "Merged 1 guest with an existing one on “\(targetName)”.")
                : String(localized: "Merged \(merged) guests with existing ones on “\(targetName)”."))
        }
        return sentences.joined(separator: " ")
    }
}
