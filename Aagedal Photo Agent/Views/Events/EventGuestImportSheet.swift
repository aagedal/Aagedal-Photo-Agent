import SwiftUI

/// Preview before guests are committed to an event: which rows are added, merged into an existing
/// guest, possible duplicates (the user decides each one) or skipped. Used for pasted lists and for
/// guests dragged or copied from another event. Both run `EventGuestBulkAdd`, the same code path
/// the MCP `add_guests` tool will use.
struct EventGuestImportSheet: View {
    enum Mode {
        case paste
        case transfer(candidates: [EventGuestCandidate], move: Bool)
    }

    let mode: Mode
    let targetName: String
    let existingGuests: [EventGuest]
    let onCancel: () -> Void
    let onCommit: (_ candidates: [EventGuestCandidate], _ resolutions: [Int: EventGuestBulkAdd.Resolution]) -> Void
    /// Applied to pasted rows before the preview, e.g. to take Person Names spelling.
    var adjustCandidates: (([EventGuestCandidate]) -> [EventGuestCandidate])? = nil

    @State private var pasteText = ""
    @State private var resolutions: [Int: EventGuestBulkAdd.Resolution] = [:]
    /// Set when the paste looks like a table (CSV / spreadsheet copy): read it by columns.
    @State private var table: EventGuestCSVImport.Table?
    @State private var readsAsTable = false
    @State private var tableHasHeader = false
    @State private var columnMapping: [EventGuestCSVImport.Column] = []

    private var candidates: [EventGuestCandidate] {
        switch mode {
        case .paste:
            let parsed: [EventGuestCandidate]
            if readsAsTable, let table {
                parsed = EventGuestCSVImport.candidates(from: table, mapping: columnMapping, hasHeader: tableHasHeader)
            } else {
                parsed = EventGuestListParser.parse(pasteText)
            }
            return adjustCandidates.map { $0(parsed) } ?? parsed
        case .transfer(let candidates, _): return candidates
        }
    }

    /// Re-detects a table whenever the pasted text changes, keeping the user's column choices
    /// while the column count stays the same.
    private func refreshTable() {
        let detected = EventGuestCSVImport.table(from: pasteText)
        let previousCount = table?.columnCount
        table = detected
        guard let detected else {
            readsAsTable = false
            columnMapping = []
            return
        }
        if previousCount != detected.columnCount || columnMapping.count != detected.columnCount {
            tableHasHeader = EventGuestCSVImport.hasHeaderRow(detected)
            columnMapping = EventGuestCSVImport.suggestedMapping(for: detected, hasHeader: tableHasHeader)
            // Only switch to columns on its own when a header names them; otherwise "Name, Role"
            // lines stay in the plain-list reading unless the user asks.
            readsAsTable = tableHasHeader
        }
    }

    @ViewBuilder
    private var tableMappingSection: some View {
        if let table {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Toggle(String(localized: "Read as columns"), isOn: $readsAsTable)
                        .help(String(localized: "The paste looks like a table (CSV or a spreadsheet copy). Choose what each column holds."))
                    if readsAsTable {
                        Toggle(String(localized: "First row is a header"), isOn: $tableHasHeader)
                    }
                    Spacer(minLength: 0)
                }
                if readsAsTable {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(0..<table.columnCount, id: \.self) { index in
                                VStack(alignment: .leading, spacing: 3) {
                                    Picker(String(localized: "Column \(index + 1)"), selection: Binding(
                                        get: { index < columnMapping.count ? columnMapping[index] : .ignore },
                                        set: { newValue in
                                            guard index < columnMapping.count else { return }
                                            columnMapping[index] = newValue
                                        }
                                    )) {
                                        ForEach(EventGuestCSVImport.Column.allCases, id: \.self) { column in
                                            Text(column.displayName).tag(column)
                                        }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                    Text(sampleText(table, column: index))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(maxWidth: 140, alignment: .leading)
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func sampleText(_ table: EventGuestCSVImport.Table, column: Int) -> String {
        table.rows.prefix(3).compactMap { column < $0.count ? $0[column] : nil }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private var isPaste: Bool {
        if case .paste = mode { return true }
        return false
    }

    private var title: String {
        switch mode {
        case .paste:
            String(localized: "Paste Guests into “\(targetName)”")
        case .transfer(_, let move):
            move
                ? String(localized: "Move Guests to “\(targetName)”")
                : String(localized: "Copy Guests to “\(targetName)”")
        }
    }

    var body: some View {
        let rows = candidates
        let plan = EventGuestBulkAdd.plan(rows, existing: existingGuests, resolutions: resolutions)
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)

            if isPaste {
                Text("One guest per line: Name — Role — Affiliation. Role and affiliation are optional; tabs, semicolons and commas also separate fields. A table with a header row (CSV, or copied from a spreadsheet) is read by columns.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $pasteText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 140, maxHeight: 220)
                    .border(.secondary.opacity(0.3))
                    .onChange(of: pasteText) {
                        resolutions = [:]
                        refreshTable()
                    }
                tableMappingSection
                    .onChange(of: readsAsTable) { resolutions = [:] }
                    .onChange(of: tableHasHeader) { resolutions = [:] }
                    .onChange(of: columnMapping) { resolutions = [:] }
            } else {
                Text("Some names are close to guests already on this event. Choose what to do with each one; nothing is merged unless you pick Merge.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            summary(plan)

            List {
                ForEach(plan.rows) { row in
                    previewRow(row, plan: plan)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 180)
            .overlay {
                if plan.rows.isEmpty {
                    Text(isPaste ? "Paste a guest list above to preview it." : "Nothing to add.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(commitTitle(plan)) {
                    onCommit(rows, resolutions)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCommit(plan))
            }
        }
        .padding(16)
        .frame(width: 620, height: isPaste ? 660 : 480)
    }

    private func effectiveResolution(_ row: Int) -> EventGuestBulkAdd.Resolution {
        resolutions[row] ?? .add
    }

    private func canCommit(_ plan: EventGuestBulkAdd.Plan) -> Bool {
        if case .transfer(_, true) = mode { return !plan.rows.isEmpty }
        return plan.rows.contains { row in
            switch row.outcome {
            case .add, .merge: true
            case .possibleDuplicate: effectiveResolution(row.id) != .skip
            case .skip: false
            }
        }
    }

    private func commitTitle(_ plan: EventGuestBulkAdd.Plan) -> String {
        let count = plan.rows.filter { row in
            switch row.outcome {
            case .add: true
            case .possibleDuplicate: effectiveResolution(row.id) == .add
            case .merge, .skip: false
            }
        }.count
        if case .transfer(_, true) = mode {
            return String(localized: "Move")
        }
        if count == 0 {
            return String(localized: "Update Guests")
        }
        return count == 1 ? String(localized: "Add 1 Guest") : String(localized: "Add \(count) Guests")
    }

    private func summary(_ plan: EventGuestBulkAdd.Plan) -> some View {
        HStack(spacing: 12) {
            summaryChip(String(localized: "\(plan.addCount) new"), color: .green, symbol: "plus.circle.fill")
            summaryChip(String(localized: "\(plan.mergeCount) merged"), color: .blue, symbol: "arrow.triangle.merge")
            summaryChip(String(localized: "\(plan.possibleDuplicateCount) possible duplicates"),
                        color: .orange, symbol: "exclamationmark.triangle.fill")
            summaryChip(String(localized: "\(plan.skipCount) skipped"), color: .secondary, symbol: "minus.circle")
            Spacer(minLength: 0)
        }
        .font(.caption)
    }

    private func summaryChip(_ text: String, color: Color, symbol: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private func targetName(_ target: EventGuestBulkAdd.Target, plan: EventGuestBulkAdd.Plan) -> String {
        switch target {
        case .existing(let id):
            existingGuests.first { $0.id == id }?.name ?? ""
        case .row(let index):
            plan.rows.first { $0.id == index }?.candidate.name ?? ""
        }
    }

    private func details(_ candidate: EventGuestCandidate) -> String {
        [candidate.role, candidate.affiliation, candidate.category].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private func previewRow(_ row: EventGuestBulkAdd.Row, plan: EventGuestBulkAdd.Plan) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            statusIcon(row.outcome)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.candidate.name.isEmpty ? String(localized: "(no name)") : row.candidate.name)
                    .foregroundStyle(row.candidate.name.isEmpty ? .secondary : .primary)
                let detail = details(row.candidate)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(statusText(row.outcome, plan: plan))
                    .font(.caption)
                    .foregroundStyle(statusColor(row.outcome))
            }
            Spacer(minLength: 8)
            if case .possibleDuplicate = row.outcome {
                Picker("Action", selection: Binding(
                    get: { effectiveResolution(row.id) },
                    set: { resolutions[row.id] = $0 }
                )) {
                    Text("Add as New Guest").tag(EventGuestBulkAdd.Resolution.add)
                    Text("Merge").tag(EventGuestBulkAdd.Resolution.merge)
                    Text("Skip").tag(EventGuestBulkAdd.Resolution.skip)
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private func statusIcon(_ outcome: EventGuestBulkAdd.Outcome) -> some View {
        let symbol: String = switch outcome {
        case .add: "plus.circle.fill"
        case .merge: "arrow.triangle.merge"
        case .possibleDuplicate: "exclamationmark.triangle.fill"
        case .skip: "minus.circle"
        }
        return Image(systemName: symbol).foregroundStyle(statusColor(outcome))
    }

    private func statusColor(_ outcome: EventGuestBulkAdd.Outcome) -> Color {
        switch outcome {
        case .add: .green
        case .merge: .blue
        case .possibleDuplicate: .orange
        case .skip: .secondary
        }
    }

    private func statusText(_ outcome: EventGuestBulkAdd.Outcome, plan: EventGuestBulkAdd.Plan) -> String {
        switch outcome {
        case .add:
            return String(localized: "New guest")
        case .merge(let target, let fields):
            let name = targetName(target, plan: plan)
            let filled = fields.sorted { $0.rawValue < $1.rawValue }.map(Self.fieldName).joined(separator: ", ")
            return String(localized: "Same as “\(name)”: adds \(filled)")
        case .possibleDuplicate(let target):
            return String(localized: "Possible duplicate of “\(targetName(target, plan: plan))”")
        case .skip(.emptyName):
            return String(localized: "Skipped: no name")
        case .skip(.alreadyPresent(let target)):
            return String(localized: "Skipped: “\(targetName(target, plan: plan))” is already on the list")
        }
    }

    private static func fieldName(_ field: EventGuestBulkAdd.Field) -> String {
        switch field {
        case .role: String(localized: "role", comment: "Guest field, in a list of fields filled in by a merge")
        case .affiliation: String(localized: "affiliation", comment: "Guest field, in a list of fields filled in by a merge")
        case .category: String(localized: "category", comment: "Guest field, in a list of fields filled in by a merge")
        case .note: String(localized: "note", comment: "Guest field, in a list of fields filled in by a merge")
        case .knownPerson: String(localized: "Known People link", comment: "Guest field, in a list of fields filled in by a merge")
        }
    }
}

// MARK: - Single guest editor

struct EventGuestEditorRequest: Identifiable {
    let id = UUID()
    /// nil adds a new guest.
    let guest: EventGuest?
}

/// Adds or edits one guest. A new name that is already on the list, or close to one, is caught
/// by the same matching rules as bulk add before it is saved.
struct EventGuestEditorSheet: View {
    let request: EventGuestEditorRequest
    let existingGuests: [EventGuest]
    let onCancel: () -> Void
    let onSave: (EventGuest) -> Void

    @State private var name: String
    @State private var role: String
    @State private var affiliation: String
    @State private var category: String
    @State private var note: String

    init(
        request: EventGuestEditorRequest,
        existingGuests: [EventGuest],
        onCancel: @escaping () -> Void,
        onSave: @escaping (EventGuest) -> Void
    ) {
        self.request = request
        self.existingGuests = existingGuests
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: request.guest?.name ?? "")
        _role = State(initialValue: request.guest?.role ?? "")
        _affiliation = State(initialValue: request.guest?.affiliation ?? "")
        _category = State(initialValue: request.guest?.category ?? "")
        _note = State(initialValue: request.guest?.note ?? "")
    }

    private var others: [EventGuest] {
        existingGuests.filter { $0.id != request.guest?.id }
    }

    private var exactMatch: EventGuest? {
        let key = EventGuestNameMatching.identityKey(name)
        guard !key.isEmpty else { return nil }
        return others.first { EventGuestNameMatching.identityKey($0.name) == key }
    }

    private var similarGuest: EventGuest? {
        others.first { EventGuestNameMatching.isPossibleDuplicate($0.name, name) }
    }

    var body: some View {
        let exact = exactMatch
        let similar = exact == nil ? similarGuest : nil
        VStack(alignment: .leading, spacing: 12) {
            Text(request.guest == nil ? "Add Guest" : "Edit Guest")
                .font(.headline)
            Form {
                TextField("Name", text: $name, prompt: Text("As printed on the guest list"))
                TextField("Role", text: $role, prompt: Text("e.g. Actor, Minister of Culture"))
                TextField("Affiliation", text: $affiliation, prompt: Text("e.g. film, party or company"))
                TextField("Category", text: $category, prompt: Text("Optional"))
                TextField("Note", text: $note, prompt: Text("Optional"), axis: .vertical)
                    .lineLimit(1...3)
            }
            .formStyle(.grouped)

            if let exact {
                Label("“\(exact.name)” is already on the guest list.", systemImage: "person.2.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if let similar {
                Label("Close to “\(similar.name)”, who is already on the list. Check that this is someone else.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle(similarExists: similar != nil)) { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(EventGuest.cleanedName(name).isEmpty || exact != nil)
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private func saveTitle(similarExists: Bool) -> String {
        switch (request.guest == nil, similarExists) {
        case (true, false): String(localized: "Add", comment: "Add a guest")
        case (true, true): String(localized: "Add Anyway", comment: "Add a guest whose name is close to another")
        case (false, false): String(localized: "Save")
        case (false, true): String(localized: "Save Anyway", comment: "Save a guest whose name is close to another")
        }
    }

    private func save() {
        var guest = request.guest ?? EventGuest(name: name)
        guest.name = EventGuest.cleanedName(name)
        guest.role = EventGuest.cleanedField(role)
        guest.affiliation = EventGuest.cleanedField(affiliation)
        guest.category = EventGuest.cleanedField(category)
        guest.note = EventGuest.cleanedField(note)
        onSave(guest)
    }
}
