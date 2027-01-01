import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Non-optional sort keys for the guest table's columns.
private extension EventGuest {
    var sortRole: String { role ?? "" }
    var sortAffiliation: String { affiliation ?? "" }
    var sortCategory: String { category ?? "" }
    var sortReview: Int { needsReview ? 0 : 1 }
}

/// Editor for one event: a header (name, type, dates, venue, city) and its guest table.
/// Changes save automatically (debounced) only when the user actually edits the event,
/// following `TeamEditorView`.
struct EventEditorView: View {
    let event: PhotoEvent
    let store: EventStore
    let otherEvents: [PhotoEvent]
    let command: EventEditorCommand?
    let onSaveFailure: (Error) -> Void
    let onDuplicate: (PhotoEvent) -> Void
    let onTransfer: (_ guests: [EventGuest], _ from: UUID, _ to: UUID, _ move: Bool) -> Void

    private static let customKindTag = "__custom__"

    private struct EditorSnapshot: Equatable {
        let id: UUID
        let name: String
        let kind: EventKind
        let startDate: Date?
        let endDate: Date?
        let venue: String?
        let city: String?
        let guests: [EventGuest]
    }

    @State private var loadedEventID: UUID
    @State private var name: String
    @State private var kind: EventKind
    @State private var showsCustomKindField: Bool
    @State private var customKindText: String
    @State private var hasDate: Bool
    @State private var startDate: Date
    @State private var isMultiDay: Bool
    @State private var endDate: Date
    @State private var venue: String
    @State private var city: String
    @State private var guests: [EventGuest]
    @State private var baselineSnapshot: EditorSnapshot
    @State private var isDirty = false
    @State private var saveTask: Task<Void, Never>?
    @State private var guestSelection = Set<UUID>()
    @State private var sortOrder: [KeyPathComparator<EventGuest>] = []
    @State private var showPasteImport = false
    @State private var guestEditor: EventGuestEditorRequest?
    @State private var handledCommandID: UUID?
    @State private var showGuestPicker = false
    @State private var pendingCopiedGuests: PendingCopiedGuests?
    @State private var linkingGuest: EventGuest?
    @State private var knownPeopleOptions: [KnownPersonOption] = []
    @State private var personNamesRequest: EventPersonNamesRequest?
    @State private var personNames = PersonNamesLinks.shared

    /// Guests picked in "Add Guests From…" that need a possible-duplicate decision first.
    private struct PendingCopiedGuests: Identifiable {
        let id = UUID()
        let sourceEventID: UUID
        let candidates: [EventGuestCandidate]
    }

    /// Guests to offer to Person Names.
    private struct EventPersonNamesRequest: Identifiable {
        let id = UUID()
        let members: [PersonNamesTeamImport.Member]
    }

    init(
        event: PhotoEvent,
        store: EventStore,
        otherEvents: [PhotoEvent],
        command: EventEditorCommand?,
        onSaveFailure: @escaping (Error) -> Void,
        onDuplicate: @escaping (PhotoEvent) -> Void,
        onTransfer: @escaping (_ guests: [EventGuest], _ from: UUID, _ to: UUID, _ move: Bool) -> Void
    ) {
        self.event = event
        self.store = store
        self.otherEvents = otherEvents
        self.command = command
        self.onSaveFailure = onSaveFailure
        self.onDuplicate = onDuplicate
        self.onTransfer = onTransfer
        let fields = Self.fields(from: event)
        _loadedEventID = State(initialValue: event.id)
        _name = State(initialValue: fields.name)
        _kind = State(initialValue: fields.kind)
        _showsCustomKindField = State(initialValue: fields.kind.isCustom)
        _customKindText = State(initialValue: fields.kind.isCustom ? fields.kind.rawValue : "")
        _hasDate = State(initialValue: fields.hasDate)
        _startDate = State(initialValue: fields.startDate)
        _isMultiDay = State(initialValue: fields.isMultiDay)
        _endDate = State(initialValue: fields.endDate)
        _venue = State(initialValue: fields.venue)
        _city = State(initialValue: fields.city)
        _guests = State(initialValue: event.guests)
        _baselineSnapshot = State(initialValue: Self.snapshot(of: event))
        // A command issued before this editor existed (e.g. a move finishing as the list
        // re-selects) is stale for it.
        _handledCommandID = State(initialValue: command?.id)
    }

    private struct Fields {
        let name: String
        let kind: EventKind
        let hasDate: Bool
        let startDate: Date
        let isMultiDay: Bool
        let endDate: Date
        let venue: String
        let city: String
    }

    private static func fields(from event: PhotoEvent) -> Fields {
        let today = Calendar.current.startOfDay(for: Date())
        let start = event.startDate ?? today
        let end = event.endDate.map { max($0, start) } ?? start
        return Fields(
            name: event.name,
            kind: event.kind,
            hasDate: event.startDate != nil,
            startDate: start,
            isMultiDay: event.endDate.map { $0 > start } ?? false,
            endDate: end,
            venue: event.venue ?? "",
            city: event.city ?? ""
        )
    }

    private static func snapshot(of event: PhotoEvent) -> EditorSnapshot {
        EditorSnapshot(
            id: event.id,
            name: event.name,
            kind: event.kind,
            startDate: event.startDate,
            endDate: event.endDate,
            venue: event.venue,
            city: event.city,
            guests: event.guests
        )
    }

    private var sortedGuests: [EventGuest] {
        sortOrder.isEmpty ? guests : guests.sorted(using: sortOrder)
    }

    private var guestsNeedingReview: [EventGuest] { guests.filter(\.needsReview) }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Divider()
            guestToolbar
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            if !guestsNeedingReview.isEmpty {
                reviewBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            guestTable
        }
        .onChange(of: event.id) { _, _ in
            switchToEvent(event)
        }
        .onChange(of: event.modifiedAt) { _, _ in
            guard event.id == loadedEventID, !isDirty else { return }
            applyExternalRefresh(event)
        }
        .onChange(of: command) { _, newCommand in
            handle(newCommand)
        }
        .onChange(of: name) { markDirtyAndScheduleSave() }
        .onChange(of: kind) { markDirtyAndScheduleSave() }
        .onChange(of: hasDate) { markDirtyAndScheduleSave() }
        .onChange(of: startDate) {
            if endDate < startDate { endDate = startDate }
            markDirtyAndScheduleSave()
        }
        .onChange(of: isMultiDay) { markDirtyAndScheduleSave() }
        .onChange(of: endDate) { markDirtyAndScheduleSave() }
        .onChange(of: venue) { markDirtyAndScheduleSave() }
        .onChange(of: city) { markDirtyAndScheduleSave() }
        .onChange(of: guests) { markDirtyAndScheduleSave() }
        .onDisappear {
            saveTask?.cancel()
            flushSaveIfDirty()
        }
        .sheet(isPresented: $showPasteImport) {
            EventGuestImportSheet(
                mode: .paste,
                targetName: name.isEmpty ? String(localized: "Untitled Event") : name,
                existingGuests: guests,
                onCancel: { showPasteImport = false },
                onCommit: { candidates, resolutions in
                    showPasteImport = false
                    let result = EventGuestBulkAdd.apply(
                        candidates,
                        to: guests,
                        provenance: .paste(batchID: UUID()),
                        needsReview: true,
                        resolutions: resolutions
                    )
                    if result.changed { guests = result.guests }
                },
                adjustCandidates: { candidates in personNamesAdjusted(candidates) }
            )
        }
        .sheet(isPresented: $showGuestPicker) {
            EventGuestPickerSheet(
                targetName: name.isEmpty ? String(localized: "Untitled Event") : name,
                targetGuests: guests,
                sourceEvents: guestSourceEvents,
                onCancel: { showGuestPicker = false },
                onAdd: { picked, sourceID in
                    showGuestPicker = false
                    addCopiedGuests(picked.map(EventGuestCandidate.init(copying:)), from: sourceID)
                }
            )
        }
        .sheet(item: $pendingCopiedGuests) { pending in
            EventGuestImportSheet(
                mode: .transfer(candidates: pending.candidates, move: false),
                targetName: name.isEmpty ? String(localized: "Untitled Event") : name,
                existingGuests: guests,
                onCancel: { pendingCopiedGuests = nil },
                onCommit: { candidates, resolutions in
                    pendingCopiedGuests = nil
                    applyCopiedGuests(candidates, from: pending.sourceEventID, resolutions: resolutions)
                }
            )
        }
        .sheet(item: $linkingGuest) { guest in
            VStack(alignment: .leading, spacing: 0) {
                Text("Link “\(guest.name)” to a Known Person")
                    .font(.headline)
                    .padding(12)
                Divider()
                KnownPersonPickerPopover(
                    playerName: guest.name,
                    linkedPersonID: guest.knownPersonID,
                    knownPeople: knownPeopleOptions,
                    onSelect: { option in
                        setKnownPerson(option.id, forGuest: guest.id)
                        linkingGuest = nil
                    },
                    onUnlink: {
                        setKnownPerson(nil, forGuest: guest.id)
                        linkingGuest = nil
                    }
                )
                Divider()
                HStack {
                    Text("Optional. A linked guest is preferred when Known People recognises faces.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Cancel")) { linkingGuest = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(12)
            }
            .frame(width: 380, height: 460)
        }
        .sheet(item: $personNamesRequest) { request in
            PersonNamesTeamImportSheet(
                teamName: name,
                sport: .other,
                members: request.members,
                preselectedMemberID: nil,
                onClose: { personNamesRequest = nil },
                isEventGuestList: true
            )
        }
        .sheet(item: $guestEditor) { request in
            EventGuestEditorSheet(
                request: request,
                existingGuests: guests,
                onCancel: { guestEditor = nil },
                onSave: { saved in
                    guestEditor = nil
                    if let index = guests.firstIndex(where: { $0.id == saved.id }) {
                        guests[index] = saved
                    } else {
                        guests.append(saved)
                    }
                }
            )
        }
    }

    // MARK: Header

    private var header: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Name")
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.trailing)
                HStack(spacing: 8) {
                    TextField("Name", text: $name, prompt: Text("e.g. Amanda Awards 2027"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                    Button {
                        onDuplicate(currentEvent())
                    } label: {
                        Label("Duplicate as Next Edition", systemImage: "plus.square.on.square")
                    }
                    .help("Same guests, roles and type, with the dates moved one year forward")
                }
            }
            GridRow {
                Text("Type")
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Picker("Type", selection: kindTag) {
                        ForEach(EventKind.builtIns, id: \.self) { kind in
                            Label(kind.displayName, systemImage: kind.symbolName).tag(kind.rawValue)
                        }
                        let customs = customKindsInLibrary
                        if !customs.isEmpty {
                            Divider()
                            ForEach(customs, id: \.self) { kind in
                                Text(kind.displayName).tag(kind.rawValue)
                            }
                        }
                        Divider()
                        Text("Custom…").tag(Self.customKindTag)
                    }
                    .labelsHidden()
                    .fixedSize()
                    if showsCustomKindField {
                        TextField("Custom type", text: $customKindText, prompt: Text("e.g. Book launch"))
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                            .onChange(of: customKindText) { _, text in
                                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { kind = .custom(trimmed) }
                            }
                            .onSubmit { normalizeCustomKind() }
                    }
                    Spacer(minLength: 0)
                }
            }
            GridRow {
                Text("Date")
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Toggle("Date", isOn: $hasDate)
                        .labelsHidden()
                    if hasDate {
                        DatePicker("Starts", selection: $startDate, displayedComponents: .date)
                            .labelsHidden()
                            .fixedSize()
                        Toggle("Several days", isOn: $isMultiDay)
                            .help("For festivals and other events over more than one day")
                        if isMultiDay {
                            Text("to")
                                .foregroundStyle(.secondary)
                            DatePicker("Ends", selection: $endDate, in: startDate..., displayedComponents: .date)
                                .labelsHidden()
                                .fixedSize()
                        }
                    } else {
                        Text("No date")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
            GridRow {
                Text("Venue")
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("Venue", text: $venue, prompt: Text("e.g. Oslo Concert Hall"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                    Text("City")
                        .foregroundStyle(.secondary)
                    TextField("City", text: $city, prompt: Text("e.g. Oslo"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .frame(maxWidth: 180)
                }
            }
        }
    }

    /// Custom kinds other events already use, plus this event's own, so they can be picked again.
    private var customKindsInLibrary: [EventKind] {
        var kinds = Set(otherEvents.map(\.kind).filter(\.isCustom))
        if kind.isCustom, !showsCustomKindField { kinds.insert(kind) }
        return kinds.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var kindTag: Binding<String> {
        Binding(
            get: { showsCustomKindField ? Self.customKindTag : kind.rawValue },
            set: { tag in
                if tag == Self.customKindTag {
                    customKindText = kind.isCustom ? kind.rawValue : ""
                    showsCustomKindField = true
                } else {
                    showsCustomKindField = false
                    kind = EventKind(rawValue: tag)
                }
            }
        )
    }

    /// Typed text that names a built-in kind ("gala", "Gala") selects the built-in instead.
    private func normalizeCustomKind() {
        let trimmed = customKindText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = EventKind(userText: trimmed)
        kind = normalized
        if !normalized.isCustom { showsCustomKindField = false }
    }

    // MARK: Guests

    private var guestToolbar: some View {
        HStack(spacing: 8) {
            Text(EventLibraryFormatting.guestCount(guests.count))
                .font(.headline)
            Spacer()
            Button {
                guestEditor = EventGuestEditorRequest(guest: nil)
            } label: {
                Label("Add Guest", systemImage: "plus")
            }
            Button {
                showPasteImport = true
            } label: {
                Label("Paste Guests…", systemImage: "doc.on.clipboard")
            }
            .help("Paste a guest list, one guest per line: Name — Role — Affiliation")
            Button {
                showGuestPicker = true
            } label: {
                Label("Add Guests From…", systemImage: "person.2.badge.plus")
            }
            .disabled(guestSourceEvents.isEmpty)
            .help("Pick guests from another event, for example last year’s edition")
            Menu {
                copyMenuItems(for: guestSelection, move: false)
            } label: {
                Label("Copy to Event", systemImage: "arrow.right.doc.on.clipboard")
            }
            .fixedSize()
            .disabled(guestSelection.isEmpty || otherEvents.isEmpty)
            .help("Copy the selected guests to another event. You can also drag them onto an event in the list (hold Option to move).")
        }
        .controlSize(.small)
    }

    private var reviewBar: some View {
        let pending = guestsNeedingReview
        let batches = Dictionary(grouping: pending.compactMap(\.provenance.batchID), by: { $0 })
        return HStack(spacing: 8) {
            Image(systemName: "checkmark.seal")
                .foregroundStyle(.orange)
            Text(Self.reviewSummary(pending))
                .font(.callout)
            Spacer(minLength: 4)
            Button("Accept All") {
                for index in guests.indices where guests[index].needsReview {
                    guests[index].needsReview = false
                }
            }
            if batches.count == 1, let batchID = batches.keys.first {
                Button("Remove This Batch", role: .destructive) { removeBatch(batchID) }
            } else if batches.count > 1 {
                Menu("Remove a Batch") {
                    ForEach(batchSummaries(), id: \.id) { summary in
                        Button(summary.title, role: .destructive) { removeBatch(summary.id) }
                    }
                }
                .fixedSize()
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
    }

    private struct BatchSummary {
        let id: UUID
        let title: String
    }

    /// "3 pasted guests need review." / "12 guests added by an agent need review." / mixed.
    static func reviewSummary(_ pending: [EventGuest]) -> String {
        let agentCount = pending.filter { if case .agent = $0.provenance { true } else { false } }.count
        if agentCount == pending.count {
            return pending.count == 1
                ? String(localized: "1 guest added by an agent needs review.")
                : String(localized: "\(pending.count) guests added by an agent need review.")
        }
        if agentCount == 0 {
            return pending.count == 1
                ? String(localized: "1 pasted guest needs review.")
                : String(localized: "\(pending.count) pasted guests need review.")
        }
        return String(localized: "\(pending.count) new guests need review.")
    }

    private func batchSummaries() -> [BatchSummary] {
        var order: [UUID] = []
        var members: [UUID: [EventGuest]] = [:]
        for guest in guests where guest.needsReview {
            guard let id = guest.provenance.batchID else { continue }
            if members[id] == nil { order.append(id) }
            members[id, default: []].append(guest)
        }
        return order.map { id in
            let batch = members[id] ?? []
            let added = batch.map(\.addedAt).min() ?? Date()
            let time = added.formatted(date: .abbreviated, time: .shortened)
            let byAgent = batch.first.map { if case .agent = $0.provenance { true } else { false } } ?? false
            let title: String
            if byAgent {
                title = batch.count == 1
                    ? String(localized: "1 guest added by an agent \(time)")
                    : String(localized: "\(batch.count) guests added by an agent \(time)")
            } else {
                title = batch.count == 1
                    ? String(localized: "1 guest pasted \(time)")
                    : String(localized: "\(batch.count) guests pasted \(time)")
            }
            return BatchSummary(id: id, title: title)
        }
    }

    /// Removes the guests of one batch that are still waiting for review; accepted ones stay.
    private func removeBatch(_ batchID: UUID) {
        guests.removeAll { $0.needsReview && $0.provenance.batchID == batchID }
        guestSelection = guestSelection.filter { id in guests.contains { $0.id == id } }
    }

    private var guestTable: some View {
        Table(of: EventGuest.self, selection: $guestSelection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \EventGuest.name) { guest in
                HStack(spacing: 4) {
                    Text(guest.name)
                    if guest.knownPersonID != nil {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .foregroundStyle(.secondary)
                            .help("Linked to Known People")
                    }
                }
            }
            .width(min: 140, ideal: 200)
            TableColumn("Role", value: \EventGuest.sortRole) { guest in
                Text(guest.role ?? "").foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 140)
            TableColumn("Affiliation", value: \EventGuest.sortAffiliation) { guest in
                Text(guest.affiliation ?? "").foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 140)
            TableColumn("Category", value: \EventGuest.sortCategory) { guest in
                Text(guest.category ?? "").foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 100)
            TableColumn("Review", value: \EventGuest.sortReview) { guest in
                if guest.needsReview {
                    Text("New")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .help("Added from a paste or by an agent. Check the name, then accept it.")
                }
            }
            .width(min: 44, ideal: 56, max: 70)
        } rows: {
            ForEach(sortedGuests) { guest in
                TableRow(guest)
                    .itemProvider { dragProvider(startingAt: guest.id) }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            guestContextMenu(for: ids)
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first, let guest = guests.first(where: { $0.id == id }) {
                guestEditor = EventGuestEditorRequest(guest: guest)
            }
        }
        .onDeleteCommand {
            removeGuests(guestSelection)
        }
        .overlay {
            if guests.isEmpty {
                VStack(spacing: 6) {
                    Text("No guests yet")
                        .font(.callout)
                    Text("Add guests one by one, or paste a whole list.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func guestContextMenu(for ids: Set<UUID>) -> some View {
        if ids.count == 1, let id = ids.first, let guest = guests.first(where: { $0.id == id }) {
            Button("Edit…") { guestEditor = EventGuestEditorRequest(guest: guest) }
        }
        if ids.contains(where: { id in guests.contains { $0.id == id && $0.needsReview } }) {
            Button("Mark as Reviewed") {
                for index in guests.indices where ids.contains(guests[index].id) {
                    guests[index].needsReview = false
                }
            }
        }
        if !ids.isEmpty, !otherEvents.isEmpty {
            Menu("Copy to Event") { copyMenuItems(for: ids, move: false) }
            Menu("Move to Event") { copyMenuItems(for: ids, move: true) }
        }
        if ids.count == 1, let id = ids.first, let guest = guests.first(where: { $0.id == id }) {
            Divider()
            Button(guest.knownPersonID == nil ? "Link to Known Person…" : "Change Known Person Link…") {
                openKnownPersonLink(for: guest)
            }
        }
        if !ids.isEmpty {
            Button(ids.count == 1 ? "Add to Person Names…" : "Add \(ids.count) to Person Names…") {
                openPersonNames(for: ids)
            }
            .disabled(!personNames.canAddNames || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if !ids.isEmpty {
            Divider()
            Button(ids.count == 1 ? "Remove Guest" : "Remove \(ids.count) Guests", role: .destructive) {
                removeGuests(ids)
            }
        }
    }

    @ViewBuilder
    private func copyMenuItems(for ids: Set<UUID>, move: Bool) -> some View {
        ForEach(otherEvents) { other in
            Button {
                let selected = guests.filter { ids.contains($0.id) }
                onTransfer(selected, loadedEventID, other.id, move)
            } label: {
                if let dates = EventLibraryFormatting.dateRange(for: other) {
                    Text("\(other.displayName) (\(dates))")
                } else {
                    Text(other.displayName)
                }
            }
        }
    }

    /// Dragging a selected row carries the whole selection; an unselected row carries itself.
    private func dragProvider(startingAt id: UUID) -> NSItemProvider {
        let ids = guestSelection.contains(id) ? guestSelection : [id]
        let dragged = guests.filter { ids.contains($0.id) }
        let payload = EventGuestDragPayload(sourceEventID: loadedEventID, guests: dragged)
        let provider = NSItemProvider()
        guard let data = try? JSONEncoder().encode(payload) else { return provider }
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.photoAgentEventGuests.identifier,
            visibility: .ownProcess
        ) { completion in
            completion(data, nil)
            return nil
        }
        // Readable elsewhere (Notes, Mail) as the plain list of names.
        provider.registerObject(dragged.map(\.name).joined(separator: "\n") as NSString, visibility: .all)
        return provider
    }

    private func removeGuests(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        guests.removeAll { ids.contains($0.id) }
        guestSelection.subtract(ids)
    }

    // MARK: Other events, Known People, Person Names

    /// Events to copy guests from: the one this edition was duplicated from first, then newest.
    private var guestSourceEvents: [PhotoEvent] {
        let withGuests = otherEvents.filter { !$0.guests.isEmpty }
        guard let previous = store.event(byID: loadedEventID)?.editionOf,
              let index = withGuests.firstIndex(where: { $0.id == previous }) else { return withGuests }
        var ordered = withGuests
        let first = ordered.remove(at: index)
        return [first] + ordered
    }

    private func addCopiedGuests(_ candidates: [EventGuestCandidate], from sourceID: UUID) {
        guard !candidates.isEmpty else { return }
        let plan = EventGuestBulkAdd.plan(candidates, existing: guests)
        if plan.possibleDuplicateCount > 0 {
            pendingCopiedGuests = PendingCopiedGuests(sourceEventID: sourceID, candidates: candidates)
        } else {
            applyCopiedGuests(candidates, from: sourceID, resolutions: [:])
        }
    }

    private func applyCopiedGuests(
        _ candidates: [EventGuestCandidate],
        from sourceID: UUID,
        resolutions: [Int: EventGuestBulkAdd.Resolution]
    ) {
        let result = EventGuestBulkAdd.apply(
            candidates,
            to: guests,
            provenance: .copied(fromEventID: sourceID),
            needsReview: false,
            resolutions: resolutions
        )
        if result.changed { guests = result.guests }
    }

    private func openKnownPersonLink(for guest: EventGuest) {
        Task { @MainActor in
            knownPeopleOptions = await KnownPeopleService.shared.personOptionsForLinking()
            linkingGuest = guest
        }
    }

    /// Only the user links a guest to a Known Person (agents never do).
    private func setKnownPerson(_ personID: UUID?, forGuest guestID: UUID) {
        guard let index = guests.firstIndex(where: { $0.id == guestID }) else { return }
        guests[index].knownPersonID = personID
    }

    private func openPersonNames(for ids: Set<UUID>) {
        let members = guests.filter { ids.contains($0.id) }.map { guest in
            PersonNamesTeamImport.Member(
                id: guest.id,
                name: guest.name,
                title: nil,
                detail: guest.affiliation ?? guest.role ?? "",
                isStaff: false
            )
        }
        guard !members.isEmpty else { return }
        personNamesRequest = EventPersonNamesRequest(members: members)
    }

    /// A pasted guest whose name is in Person Names takes that entry's spelling (also when the
    /// paste used a synonym) and, when the paste gave none, its category.
    private func personNamesAdjusted(_ candidates: [EventGuestCandidate]) -> [EventGuestCandidate] {
        let eventName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.map { candidate in
            guard let entry = personNames.status(
                forTeamMember: candidate.name,
                teamName: eventName.isEmpty ? nil : eventName
            )?.resolvedEntry else { return candidate }
            var adjusted = candidate
            adjusted.name = EventGuest.cleanedName(entry.name)
            if adjusted.category == nil, let category = entry.path.last {
                adjusted.category = EventGuest.cleanedField(category)
            }
            return adjusted
        }
    }

    // MARK: Commands

    private func handle(_ command: EventEditorCommand?) {
        guard let command, command.id != handledCommandID else { return }
        handledCommandID = command.id
        if command.eventID == loadedEventID {
            switch command.action {
            case .removeGuests(let ids):
                removeGuests(ids)
            case .duplicateAsNextEdition:
                onDuplicate(currentEvent())
            }
        } else if case .removeGuests(let ids) = command.action,
                  var source = store.event(byID: command.eventID) {
            // The source is no longer on screen: remove the moved guests from its stored copy.
            source.guests.removeAll { ids.contains($0.id) }
            let onSaveFailure = onSaveFailure
            Task { @MainActor in
                do { try await store.upsert(source) } catch { onSaveFailure(error) }
            }
        }
    }

    // MARK: Saving

    private func switchToEvent(_ next: PhotoEvent) {
        saveTask?.cancel()
        commitActiveTextEdit()
        flushSaveIfDirty()
        loadFields(from: next)
    }

    /// A text field only writes its value when editing ends, and AppKit ends it *after* the list
    /// click that switched events. Ending it here commits it into the event being left.
    private func commitActiveTextEdit() {
        guard let window = NSApp.keyWindow,
              let fieldEditor = window.firstResponder as? NSTextView,
              fieldEditor.isFieldEditor
        else { return }
        window.makeFirstResponder(nil)
        isDirty = currentSnapshot() != baselineSnapshot
    }

    private func applyExternalRefresh(_ updated: PhotoEvent) {
        guard currentSnapshot() != Self.snapshot(of: updated) else {
            baselineSnapshot = Self.snapshot(of: updated)
            return
        }
        loadFields(from: updated)
    }

    private func loadFields(from next: PhotoEvent) {
        let fields = Self.fields(from: next)
        loadedEventID = next.id
        name = fields.name
        kind = fields.kind
        showsCustomKindField = fields.kind.isCustom
        customKindText = fields.kind.isCustom ? fields.kind.rawValue : ""
        hasDate = fields.hasDate
        startDate = fields.startDate
        isMultiDay = fields.isMultiDay
        endDate = fields.endDate
        venue = fields.venue
        city = fields.city
        guests = next.guests
        guestSelection = []
        baselineSnapshot = Self.snapshot(of: next)
        isDirty = false
    }

    private func currentSnapshot() -> EditorSnapshot {
        let event = currentEvent()
        return EditorSnapshot(
            id: loadedEventID,
            name: event.name,
            kind: event.kind,
            startDate: event.startDate,
            endDate: event.endDate,
            venue: event.venue,
            city: event.city,
            guests: event.guests
        )
    }

    /// Debounce writes so each keystroke doesn't trigger a coordinated (possibly iCloud) disk write.
    private func markDirtyAndScheduleSave() {
        guard currentSnapshot() != baselineSnapshot else {
            isDirty = false
            saveTask?.cancel()
            return
        }
        isDirty = true
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    private func save() async {
        // If the event was deleted while its editor was on screen, don't resurrect it.
        guard isDirty, store.event(byID: loadedEventID) != nil else { return }
        let edited = currentSnapshot()
        let eventToSave = currentEvent()
        do {
            try await store.upsert(eventToSave)
            if loadedEventID == eventToSave.id {
                baselineSnapshot = edited
                isDirty = currentSnapshot() != baselineSnapshot
            }
        } catch {
            if loadedEventID == eventToSave.id {
                isDirty = currentSnapshot() != baselineSnapshot
            }
            onSaveFailure(error)
        }
    }

    private func flushSaveIfDirty() {
        guard isDirty, store.event(byID: loadedEventID) != nil else { return }
        let eventToSave = currentEvent()
        baselineSnapshot = currentSnapshot()
        isDirty = false
        let onSaveFailure = onSaveFailure
        Task { @MainActor in
            do {
                try await store.upsert(eventToSave)
            } catch {
                onSaveFailure(error)
            }
        }
    }

    /// The event as the editor shows it now. Fields the editor doesn't show (caption template,
    /// edition link, revision) come from the stored event.
    private func currentEvent() -> PhotoEvent {
        let stored = store.event(byID: loadedEventID) ?? event
        let calendar = Calendar.current
        let start = hasDate ? calendar.startOfDay(for: startDate) : nil
        let end: Date? = {
            guard hasDate, isMultiDay, let start else { return nil }
            let day = calendar.startOfDay(for: endDate)
            return day > start ? day : nil
        }()
        let normalizedKind: EventKind = {
            if case .custom(let text) = kind { return EventKind(userText: text) }
            return kind
        }()
        var result = stored
        result.id = loadedEventID
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.kind = normalizedKind
        result.startDate = start
        result.endDate = end
        result.venue = EventGuest.cleanedField(venue)
        result.city = EventGuest.cleanedField(city)
        result.guests = guests
        return result
    }
}
