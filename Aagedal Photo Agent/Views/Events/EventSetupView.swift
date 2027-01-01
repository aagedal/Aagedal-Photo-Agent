import SwiftUI

/// "Set Up Guest List…": picks the event whose guests this folder should suggest first, the way
/// Match Setup picks teams. Saves `.face_data/event_setup.json` and posts
/// `.folderMissionContextDidChange`, so both the face tools and the browser pick it up.
struct EventSetupView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    /// Capture dates of the folder's photos (the browser's `captureDate` strings), used to
    /// suggest an event whose dates cover them.
    var captureDates: [String] = []

    @State private var store = EventStore.shared
    @State private var selectedID: UUID?
    @State private var searchText = ""
    @State private var isCreating = false
    @State private var newEventName = ""
    @State private var newEventDate = Date()
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showEventsLibrary = false

    @Environment(\.dismiss) private var dismiss

    private var currentSetup: FolderEventSetup? { viewModel.folderEventSetup }

    /// The event a linked mission brings along, when the folder has no setup of its own.
    private var missionEvent: PhotoEvent? {
        guard currentSetup == nil, let id = viewModel.folderMissionContext?.eventID else { return nil }
        return store.event(byID: id)
    }

    private var suggestions: [EventDateSuggestion.Suggestion] {
        let days = captureDates.compactMap { EventDateSuggestion.captureDay(from: $0) }
        return EventDateSuggestion.suggestions(captureDays: days, events: store.allEvents())
    }

    private var filteredEvents: [PhotoEvent] {
        EventLibraryFilter.filter(
            store.allEvents(),
            query: searchText,
            time: .all,
            year: nil,
            kind: nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 540)
        .task {
            await store.loadIfNeeded()
            if selectedID == nil {
                selectedID = currentSetup?.eventID ?? missionEvent?.id ?? suggestions.first?.event.id
            }
        }
        .sheet(isPresented: $showEventsLibrary) {
            TeamsLibraryView(initialSection: .events)
        }
        .alert(
            String(localized: "Couldn’t Save the Guest List"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Guest List for This Folder")
                .font(.headline)
            Text("Guests of the event you pick are suggested first when naming faces and in Person Shown. Nothing is written to your photos.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let setup = currentSetup {
                let event = setup.resolvedEvent(in: store.allEvents())
                Label(
                    String(localized: "Set up: \(event.displayName)", comment: "Event setup sheet: the event currently set up for the folder"),
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
                .font(.callout)
            } else if let missionEvent {
                Label(
                    String(localized: "From the linked mission: \(missionEvent.displayName)", comment: "Event setup sheet: the folder gets its guest list through its planning mission"),
                    systemImage: "calendar"
                )
                .foregroundStyle(.secondary)
                .font(.callout)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(String(localized: "Search events"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Button(String(localized: "New Event…")) {
                    newEventName = ""
                    newEventDate = Date()
                    isCreating = true
                }
                Button(String(localized: "Events Library…")) { showEventsLibrary = true }
            }
            if isCreating {
                newEventForm
            }
            List(selection: $selectedID) {
                let suggested = searchText.isEmpty ? suggestions : []
                if !suggested.isEmpty {
                    Section(String(localized: "Suggested from Capture Dates")) {
                        ForEach(suggested, id: \.event.id) { suggestion in
                            row(suggestion.event, detail: suggestionDetail(suggestion))
                                .tag(suggestion.event.id)
                        }
                    }
                }
                let suggestedIDs = Set(suggested.map(\.event.id))
                let others = filteredEvents.filter { !suggestedIDs.contains($0.id) }
                Section(suggested.isEmpty ? String(localized: "Events") : String(localized: "All Events")) {
                    ForEach(others) { event in
                        row(event, detail: nil).tag(event.id)
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .overlay {
                if store.allEvents().isEmpty && !isCreating {
                    ContentUnavailableView {
                        Label(String(localized: "No Events Yet"), systemImage: "ticket")
                    } description: {
                        Text("Create an event and paste its guest list, or ask an agent to enter it.")
                    }
                }
            }
        }
        .padding(16)
    }

    private var newEventForm: some View {
        HStack(spacing: 8) {
            TextField(String(localized: "Event name"), text: $newEventName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(createEvent)
            DatePicker(String(localized: "Date"), selection: $newEventDate, displayedComponents: .date)
                .labelsHidden()
            Button(String(localized: "Create")) { createEvent() }
                .disabled(newEventName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(String(localized: "Cancel")) { isCreating = false }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func row(_ event: PhotoEvent, detail: String?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: event.kind.symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.displayName)
                Text(detail ?? EventLibraryFormatting.subtitle(for: event))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if event.id == currentSetup?.eventID {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
                    .accessibilityLabel(String(localized: "Set up for this folder"))
            }
        }
        .padding(.vertical, 2)
    }

    private func suggestionDetail(_ suggestion: EventDateSuggestion.Suggestion) -> String {
        let photos = suggestion.matchingPhotoCount == 1
            ? String(localized: "1 photo on its dates", comment: "Event suggestion: one photo in the folder was taken during the event")
            : String(localized: "\(suggestion.matchingPhotoCount) photos on its dates", comment: "Event suggestion: number of photos taken during the event")
        return "\(EventLibraryFormatting.subtitle(for: suggestion.event)) · \(photos)"
    }

    private var footer: some View {
        HStack {
            if currentSetup != nil {
                Button(String(localized: "Remove Guest List"), role: .destructive) {
                    Task { await remove() }
                }
                .disabled(isSaving)
            }
            Spacer()
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Use Event")) {
                Task { await save() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(selectedID == nil || folderURL == nil || isSaving
                      || (selectedID == currentSetup?.eventID))
        }
        .padding(16)
    }

    private func createEvent() {
        let name = newEventName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let event = PhotoEvent(name: name, kind: .other, startDate: newEventDate)
        Task {
            do {
                if let saved = try await store.upsert(event) {
                    selectedID = saved.id
                    isCreating = false
                } else {
                    errorMessage = String(localized: "The event couldn’t be created.")
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The folder that owns the setup: a `RAW`/`JPEG` subfolder edits its shoot folder's
    /// existing setup rather than shadowing it.
    private var ownerFolderURL: URL? {
        currentSetup?.folderURL ?? folderURL?.standardizedFileURL
    }

    private func save() async {
        guard let owner = ownerFolderURL,
              let id = selectedID,
              let event = store.event(byID: id) else { return }
        isSaving = true
        defer { isSaving = false }
        let setup = FolderEventSetup(folderURL: owner, event: event)
        do {
            try await FolderEventSetupService.shared.save(setup)
            viewModel.folderEventSetup = setup
            NotificationCenter.default.post(name: .folderMissionContextDidChange, object: owner)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remove() async {
        guard let owner = ownerFolderURL else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await FolderEventSetupService.shared.remove(for: owner)
            viewModel.folderEventSetup = nil
            NotificationCenter.default.post(name: .folderMissionContextDidChange, object: owner)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
