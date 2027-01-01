import SwiftUI
import AppKit
import UniformTypeIdentifiers
import os.log

nonisolated private let knownPeopleViewLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "ExpandedKnownPeopleView"
)

private enum KnownPeopleSortMode: String, CaseIterable, Identifiable {
    case name
    case dateAdded
    case dateUpdated

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .name: return String(localized: "Name")
        case .dateAdded: return String(localized: "Date Added")
        case .dateUpdated: return String(localized: "Date Updated")
        }
    }
}

enum KnownPeopleWindow {
    static let id = "knownPeople"
}

// MARK: - Expanded Known People View

struct ExpandedKnownPeopleView: View {
    let settingsViewModel: SettingsViewModel
    var onClose: (() -> Void)? = nil

    @Environment(KnownPeopleInterchangeController.self) private var interchangeController
    @Environment(\.openSettings) private var openSettings
    @State private var personNamesLinks = PersonNamesLinks.shared
    @State private var interchangePresenterID = UUID()
    @State private var people: [KnownPerson] = []
    @State private var loadPeopleTask: Task<Void, Never>?
    @State private var selectedPersonIDs: Set<UUID> = []
    @State private var searchText: String = ""
    @State private var showDeleteConfirmation = false
    @State private var personToDelete: KnownPerson?
    @State private var deletingPersonIDs: Set<UUID> = []
    @State private var isMergingPeople = false
    @State private var showMergeConfirmation = false
    /// The person the user chose to keep in the merge sheet (nil = first by name).
    @State private var mergeSurvivorID: UUID?
    @State private var sortMode: KnownPeopleSortMode = .name
    @State private var isLegacyImporting = false
    @State private var isLegacyExporting = false
    @State private var importExportMessage: String?
    @State private var destructiveOperationErrorMessage: String?

    private var filteredPeople: [KnownPerson] {
        let base: [KnownPerson]
        if searchText.isEmpty {
            base = people
        } else {
            base = people.filter {
                $0.name.localizedCaseInsensitiveContains(searchText) ||
                ($0.role?.localizedCaseInsensitiveContains(searchText) ?? false) ||
                ($0.notes?.localizedCaseInsensitiveContains(searchText) ?? false)
            }
        }
        return sortPeople(base)
    }

    private var selectedPerson: KnownPerson? {
        guard selectedPersonIDs.count == 1,
              let id = selectedPersonIDs.first else { return nil }
        return people.first { $0.id == id }
    }

    private var selectedPersonBinding: Binding<KnownPerson>? {
        guard selectedPersonIDs.count == 1,
              let id = selectedPersonIDs.first,
              let person = people.first(where: { $0.id == id }) else { return nil }
        return knownPersonBinding(for: person, in: $people)
    }

    private var canMerge: Bool {
        selectedPersonIDs.count >= 2
    }

    private var stats: (peopleCount: Int, embeddingCount: Int) {
        (people.count, people.reduce(0) { $0 + $1.embeddings.count })
    }

    private var isLibraryOperationBusy: Bool {
        interchangeController.isBusy || isLegacyImporting || isLegacyExporting
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            mainContent
        }
        .onAppear {
            loadPeople()
        }
        .onReceive(NotificationCenter.default.publisher(for: .knownPeopleDatabaseDidChange)) { _ in
            loadPeople()
        }
        .onChange(of: StructuredKeywordService.personShown.version) { _, _ in
            personNamesLinks.rememberQuietUpdates(for: people)
        }
        .onChange(of: interchangeController.isBusy) { wasBusy, isBusy in
            if wasBusy && !isBusy { loadPeople() }
        }
        .knownPeopleInterchangePresentation(presenterID: interchangePresenterID)
        .alert("Delete Person?", isPresented: $showDeleteConfirmation, presenting: personToDelete) { person in
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                deletePerson(person)
            }
            .disabled(deletingPersonIDs.contains(person.id))
        } message: { person in
            Text("Are you sure you want to delete \"\(person.name)\"? This will remove all \(person.embeddings.count) face sample(s). This cannot be undone.\n\nFace groups in your folders keep the name \"\(person.name)\", and Person Shown in your photos is not changed unless you update it.")
        }
        .sheet(isPresented: $showMergeConfirmation) {
            mergeSheet
        }
        .alert(
            "Operation Not Completed",
            isPresented: Binding(
                get: { destructiveOperationErrorMessage != nil },
                set: { if !$0 { destructiveOperationErrorMessage = nil } }
            )
        ) {
            Button("OK") { destructiveOperationErrorMessage = nil }
        } message: {
            Text(destructiveOperationErrorMessage ?? "")
        }
    }

    // MARK: - Toolbar

    @ViewBuilder
    private var toolbar: some View {
        HStack(spacing: 12) {
            if let onClose {
                Button {
                    onClose()
                } label: {
                    Label("Close", systemImage: "xmark")
                }

                Divider()
                    .frame(height: 16)
            }

            // Search field
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search people...", text: $searchText)
                    .textFieldStyle(.plain)
                    .frame(width: 150)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))

            Divider()
                .frame(height: 16)

            // Stats
            Text("\(stats.peopleCount) people, \(stats.embeddingCount) samples")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let importExportMessage {
                Text(importExportMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            KnownPeopleInterchangeMenu(
                presenterID: interchangePresenterID,
                legacyImport: importLegacyKnownPeople,
                legacyExport: exportLegacyKnownPeople
            )
            .disabled(isLegacyImporting || isLegacyExporting)

            if let request = interchangeController.activeRequest,
               request.presenterID == interchangePresenterID {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("People Library operation in progress")
                Button("Cancel") {
                    interchangeController.cancelActiveRequest()
                }
                .accessibilityIdentifier("known-people-cancel-interchange")
            }

            Menu {
                ForEach(KnownPeopleSortMode.allCases) { mode in
                    Button {
                        sortMode = mode
                    } label: {
                        if mode == sortMode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .help("Sort known people")

            // Selection info
            if !selectedPersonIDs.isEmpty {
                Text("\(selectedPersonIDs.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Merge button
            Button {
                mergeSurvivorID = nil
                showMergeConfirmation = true
            } label: {
                Label("Merge", systemImage: "arrow.triangle.merge")
            }
            .disabled(!canMerge || isMergingPeople || isLibraryOperationBusy)
            .help("Merge selected people into one")

            // Delete button
            Button(role: .destructive) {
                if let person = selectedPerson {
                    personToDelete = person
                    showDeleteConfirmation = true
                }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(selectedPersonIDs.count != 1 || isLibraryOperationBusy)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Main Content

    @ViewBuilder
    private var mainContent: some View {
        HStack(spacing: 0) {
            // Person list (left)
            personListView
                .frame(width: 280)

            Divider()

            // Contact card area (center)
            contactCardView
                .frame(maxWidth: .infinity)

            // Edit sidebar (right)
            if let binding = selectedPersonBinding {
                Divider()
                PersonEditSidebar(
                    person: binding,
                    onSave: { try await savePerson($0) },
                    onDelete: {
                        personToDelete = binding.wrappedValue
                        showDeleteConfirmation = true
                    },
                    onShowInPersonNames: { action in
                        settingsViewModel.requestedDestination = .structuredPersonShown(
                            StructuredEditorNavigationRequest(action: action)
                        )
                        openSettings()
                    }
                )
                .frame(width: 320)
            }
        }
        .disabled(isLibraryOperationBusy)
        .accessibilityIdentifier("known-people-main-content")
    }

    // MARK: - Person List

    @ViewBuilder
    private var personListView: some View {
        VStack(spacing: 0) {
            if filteredPeople.isEmpty {
                ContentUnavailableView {
                    Label(
                        searchText.isEmpty ? "No Known People" : "No Results",
                        systemImage: searchText.isEmpty ? "person.crop.rectangle.stack" : "magnifyingglass"
                    )
                } description: {
                    Text(searchText.isEmpty
                         ? "Add people from face groups to build your database."
                         : "No people match \"\(searchText)\"")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredPeople) { person in
                            PersonListRow(
                                person: person,
                                isSelected: selectedPersonIDs.contains(person.id),
                                personNamesStatus: personNamesLinks.resolution(for: person)?.status
                            )
                            .onTapGesture {
                                handlePersonTap(person)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(selectedPersonIDs.contains(person.id) ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { handlePersonTap(person) }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(.background.secondary)
    }

    // MARK: - Contact Card

    @ViewBuilder
    private var contactCardView: some View {
        if let person = selectedPerson {
            PersonContactCard(person: person)
        } else if selectedPersonIDs.count > 1 {
            // Multiple selection
            VStack(spacing: 12) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("\(selectedPersonIDs.count) People Selected")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Click Merge to combine them into one person")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Select a Person", systemImage: "person.crop.rectangle")
            } description: {
                Text("Choose a person from the list to view and edit their details.")
            }
        }
    }

    // MARK: - Actions

    private func handlePersonTap(_ person: KnownPerson) {
        if NSEvent.modifierFlags.contains(.command) {
            // Cmd+click: toggle selection
            if selectedPersonIDs.contains(person.id) {
                selectedPersonIDs.remove(person.id)
            } else {
                selectedPersonIDs.insert(person.id)
            }
        } else {
            // Regular click: single selection
            selectedPersonIDs = [person.id]
        }
    }

    private func loadPeople() {
        loadPeopleTask?.cancel()
        loadPeopleTask = Task { @MainActor in
            // Off-main snapshot read: the synchronous load blocked the UI after every change.
            let loaded = await KnownPeopleService.shared.allPeople()
            guard !Task.isCancelled else { return }
            people = loaded
            selectedPersonIDs.formIntersection(Set(people.map(\.id)))
            personNamesLinks.rememberQuietUpdates(for: people)
        }
    }

    private func sortPeople(_ people: [KnownPerson]) -> [KnownPerson] {
        switch sortMode {
        case .name:
            return people.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .dateAdded:
            return people.sorted { $0.createdAt > $1.createdAt }
        case .dateUpdated:
            return people.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    private func importLegacyKnownPeople() {
        guard let url = KnownPeopleInterchangePanels.chooseLegacyImportSource() else { return }

        isLegacyImporting = true
        importExportMessage = nil

        Task {
            do {
                let count = try await KnownPeopleService.shared.importFromZip(sourceURL: url)
                isLegacyImporting = false
                importExportMessage = String(localized: "Legacy ZIP added \(count) people")
                loadPeople()

                try? await Task.sleep(for: .seconds(3))
                importExportMessage = nil
            } catch {
                isLegacyImporting = false
                importExportMessage = String(localized: "Legacy import failed: \(error.localizedDescription)")
            }
        }
    }

    private func exportLegacyKnownPeople() {
        guard let url = KnownPeopleInterchangePanels.chooseLegacyExportDestination() else { return }

        isLegacyExporting = true
        importExportMessage = nil

        Task {
            do {
                try await KnownPeopleService.shared.exportToZip(destinationURL: url)
                isLegacyExporting = false
                importExportMessage = String(localized: "Legacy ZIP export complete")
                loadPeople()

                try? await Task.sleep(for: .seconds(3))
                importExportMessage = nil
            } catch {
                isLegacyExporting = false
                importExportMessage = String(localized: "Legacy export failed: \(error.localizedDescription)")
            }
        }
    }

    private func savePerson(_ person: KnownPerson) async throws {
        try await KnownPeopleService.shared.updatePersonDetailsInBackground(person)
    }

    private func deletePerson(_ person: KnownPerson) {
        guard deletingPersonIDs.insert(person.id).inserted else { return }
        Task {
            defer { deletingPersonIDs.remove(person.id) }
            do {
                try await KnownPeopleService.shared.removePersonInBackground(id: person.id)
                people.removeAll { $0.id == person.id }
                selectedPersonIDs.remove(person.id)
            } catch is CancellationError {
                // Durable changes are published by the service; storage changes cancel this view's request.
            } catch {
                destructiveOperationErrorMessage = error.localizedDescription
            }
        }
    }

    /// Selected people in a stable (name) order; the merge sheet lists them for the survivor pick.
    private var mergeCandidates: [KnownPerson] {
        people
            .filter { selectedPersonIDs.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var resolvedMergeSurvivorID: UUID? {
        let candidates = mergeCandidates
        if let mergeSurvivorID, candidates.contains(where: { $0.id == mergeSurvivorID }) { return mergeSurvivorID }
        return candidates.first?.id
    }

    @ViewBuilder
    private var mergeSheet: some View {
        let candidates = mergeCandidates
        VStack(alignment: .leading, spacing: 12) {
            Text("Merge \(candidates.count) People").font(.headline)
            Text("Choose the person to keep. The others' face samples move to that person, and the others are deleted.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Keep:", selection: Binding(
                get: { resolvedMergeSurvivorID },
                set: { mergeSurvivorID = $0 }
            )) {
                ForEach(candidates) { person in
                    Text("\(person.name) (\(person.embeddings.count) samples)").tag(Optional(person.id))
                }
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("known-people-merge-survivor")
            Text("Face groups in the open folder that are linked to a merged person take the kept name. Other folders keep their names until updated.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showMergeConfirmation = false }
                    .keyboardShortcut(.cancelAction)
                Button("Merge") {
                    let survivor = resolvedMergeSurvivorID
                    showMergeConfirmation = false
                    if let survivor { mergeSelectedPeople(into: survivor) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(resolvedMergeSurvivorID == nil || candidates.count < 2)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func mergeSelectedPeople(into survivorID: UUID) {
        guard selectedPersonIDs.count >= 2, !isMergingPeople else { return }

        let sortedSelected = mergeCandidates
        guard let targetPerson = sortedSelected.first(where: { $0.id == survivorID }) else { return }
        let sourcePeople = sortedSelected.filter { $0.id != survivorID }

        isMergingPeople = true
        Task {
            defer { isMergingPeople = false }
            do {
                try await KnownPeopleService.shared.mergePeople(
                    sourceIDs: sourcePeople.map(\.id), intoTargetID: targetPerson.id
                )
                loadPeople()
                selectedPersonIDs = [targetPerson.id]
            } catch is CancellationError {
                // The service publishes durable changes; a new storage root cancels this request.
            } catch {
                loadPeople()
                destructiveOperationErrorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Person List Row

struct PersonListRow: View {
    let person: KnownPerson
    let isSelected: Bool
    var personNamesStatus: PersonNamesLinkStatus? = nil
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 10) {
            // Thumbnail
            Group {
                if let image = thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
            )

            // Info
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name)
                    .font(.body)
                    .lineLimit(1)

                if let personNamesStatus {
                    PersonNamesStatusLine(personName: person.name, status: personNamesStatus)
                }

                if let subtitle = person.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(person.embeddings.count == 1 ? "1 sample" : "\(person.embeddings.count) samples")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            // Selection indicator
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .task(id: "\(person.id.uuidString)-\(person.updatedAt.timeIntervalSinceReferenceDate)") {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        let personID = person.id
        let loaded = await KnownPeopleService.shared.loadThumbnail(for: personID)
        guard person.id == personID, !Task.isCancelled else { return }
        thumbnail = loaded
    }
}

// MARK: - Person Contact Card

struct PersonContactCard: View {
    let person: KnownPerson
    @State private var thumbnail: NSImage?

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                // Large thumbnail
                Group {
                    if let image = thumbnail {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.secondary)
                            .padding(30)
                    }
                }
                .frame(width: 200, height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(.quaternary)
                )
                .shadow(color: .black.opacity(0.1), radius: 8, y: 4)

                // Name and role
                VStack(spacing: 4) {
                    Text(person.name)
                        .font(.title)
                        .fontWeight(.semibold)

                    if let role = person.role, !role.isEmpty {
                        Text(role)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }

                // Notes
                if let notes = person.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }

                // Stats
                HStack(spacing: 24) {
                    VStack {
                        Text("\(person.embeddings.count)")
                            .font(.title2.monospacedDigit())
                            .fontWeight(.medium)
                        Text("Embeddings")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Divider()
                        .frame(height: 40)

                    VStack {
                        Text(sourceFilesCount)
                            .font(.title2.monospacedDigit())
                            .fontWeight(.medium)
                        Text("Source Files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)

                // Face samples, always shown
                if !person.embeddings.isEmpty {
                    EmbeddingGridView(
                        person: person,
                        onDeleteEmbedding: { embeddingID in
                            deleteEmbedding(embeddingID)
                        },
                        onSetRepresentative: { embeddingID in
                            setRepresentative(embeddingID)
                        }
                    )
                    .padding(.top, 8)
                    .frame(maxWidth: 400)
                }

                if !(person.negativeExamples ?? []).isEmpty {
                    NegativeExamplesGridView(person: person) { exampleIDs in
                        removeNegativeExamples(exampleIDs)
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: 400)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
        .task(id: "\(person.id.uuidString)-\(person.updatedAt.timeIntervalSinceReferenceDate)") {
            await loadThumbnail()
        }
    }

    private var sourceFilesCount: String {
        let uniqueSources = Set(person.embeddings.compactMap { $0.sourceDescription })
        return "\(uniqueSources.count)"
    }

    private func loadThumbnail() async {
        let personID = person.id
        let loaded = await KnownPeopleService.shared.loadThumbnail(for: personID)
        guard person.id == personID, !Task.isCancelled else { return }
        thumbnail = loaded
    }

    private func deleteEmbedding(_ embeddingID: UUID) {
        let personID = person.id
        Task {
            do {
                try await KnownPeopleService.shared.removeEmbedding(
                    embeddingID,
                    fromPersonID: personID
                )
            } catch {
                knownPeopleViewLog.error("Failed to delete embedding: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func removeNegativeExamples(_ exampleIDs: Set<UUID>) {
        do {
            try KnownPeopleService.shared.removeNegativeExamples(exampleIDs, fromPersonID: person.id)
        } catch {
            knownPeopleViewLog.error("Failed to remove not-this-person faces: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func setRepresentative(_ embeddingID: UUID) {
        let personID = person.id
        Task {
            do {
                let embeddingThumbnail = await KnownPeopleService.shared.loadEmbeddingThumbnail(
                    for: embeddingID
                )
                guard person.id == personID, !Task.isCancelled else { return }
                if let embeddingThumbnail,
                   let tiffData = embeddingThumbnail.tiffRepresentation,
                   let bitmap = NSBitmapImageRep(data: tiffData),
                   let jpegData = bitmap.representation(
                    using: .jpeg,
                    properties: [.compressionFactor: 0.85]
                   ) {
                    try await KnownPeopleService.shared.replaceThumbnail(
                        for: personID,
                        newThumbnailData: jpegData
                    )
                }
                guard person.id == personID, !Task.isCancelled,
                      let updated = KnownPeopleService.shared.person(byID: personID),
                      updated.embeddings.contains(where: { $0.id == embeddingID }) else { return }
                try await KnownPeopleService.shared.updateRepresentativeInBackground(embeddingID, for: personID)
                await loadThumbnail()
            } catch {
                knownPeopleViewLog.error("Failed to set representative: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
}

/// Async editors can outlive removal or reordering of their original array element.
/// Retain a display fallback for that disappearing view and ignore writes to missing identities.
@MainActor
func knownPersonBinding(for person: KnownPerson, in people: Binding<[KnownPerson]>) -> Binding<KnownPerson> {
    Binding(
        get: { people.wrappedValue.first(where: { $0.id == person.id }) ?? person },
        set: { updated in
            guard updated.id == person.id,
                  let index = people.wrappedValue.firstIndex(where: { $0.id == person.id }) else { return }
            people.wrappedValue[index] = updated
        }
    )
}
