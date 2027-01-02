import SwiftUI

/// "Who haven't we got?": the folder's guest list split into not yet photographed and
/// photographed, counted from Person Shown across the folder's photos. Clicking a guest shows
/// their photos in the grid. A face thumbnail appears only when a face group carries the name.
struct EventCoverageView: View {
    let event: PhotoEvent
    let images: [ImageFile]
    var faceViewModel: FaceRecognitionViewModel?
    /// Narrows the grid to photos of this person.
    var onShowPhotos: ((String) -> Void)?

    @State private var searchText = ""

    private var summary: EventCoverage.Summary {
        EventCoverage.summary(guests: event.guests, personShownPerPhoto: images.map(\.personShown))
    }

    private func matchesSearch(_ entry: EventCoverage.Entry) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [entry.guest.name, entry.guest.role, entry.guest.affiliation]
            .compactMap { $0 }
            .contains { $0.localizedStandardContains(query) }
    }

    var body: some View {
        let summary = summary
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(event.displayName)
                    .font(.headline)
                Text(Self.progressText(photographed: summary.photographedCount, of: summary.guestCount))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if summary.guestCount > 0 {
                    ProgressView(value: Double(summary.photographedCount), total: Double(max(summary.guestCount, 1)))
                        .accessibilityHidden(true)
                }
                if summary.guestCount > 8 {
                    TextField(String(localized: "Filter guests"), text: $searchText)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(12)
            Divider()
            if summary.guestCount == 0 {
                ContentUnavailableView {
                    Label(String(localized: "No Guests"), systemImage: "person.2")
                } description: {
                    Text("Add guests to this event in the Events library.")
                }
                .frame(maxHeight: .infinity)
            } else {
                List {
                    let missing = summary.notYetPhotographed.filter(matchesSearch)
                    let covered = summary.photographed.filter(matchesSearch)
                    if !missing.isEmpty {
                        Section(String(localized: "Not Yet Photographed (\(missing.count))", comment: "Coverage list section header with a count")) {
                            ForEach(missing) { row($0) }
                        }
                    }
                    if !covered.isEmpty {
                        Section(String(localized: "Photographed (\(covered.count))", comment: "Coverage list section header with a count")) {
                            ForEach(covered) { row($0) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 340, height: 460)
    }

    static func progressText(photographed: Int, of total: Int) -> String {
        String(localized: "\(photographed) of \(total) guests photographed", comment: "Coverage summary: guests with at least one photo out of all guests")
    }

    static func photoCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 photo") : String(localized: "\(count) photos")
    }

    @ViewBuilder
    private func row(_ entry: EventCoverage.Entry) -> some View {
        Button {
            guard entry.isPhotographed else { return }
            onShowPhotos?(entry.guest.name)
        } label: {
            HStack(spacing: 8) {
                thumbnail(for: entry.guest)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.guest.name)
                        .lineLimit(1)
                    if let detail = [entry.guest.role, entry.guest.affiliation].compactMap({ $0 }).first {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if entry.isPhotographed {
                    Text(Self.photoCount(entry.photoCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!entry.isPhotographed || onShowPhotos == nil)
        .help(entry.isPhotographed ? String(localized: "Show photos of \(entry.guest.name)") : "")
    }

    @ViewBuilder
    private func thumbnail(for guest: EventGuest) -> some View {
        let image = faceViewModel?.groupNamed(guest.name)
            .flatMap { faceViewModel?.thumbnailImage(for: $0.representativeFaceID) }
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "person.crop.square")
                .font(.system(size: 18))
                .foregroundStyle(.tertiary)
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
        }
    }
}

/// The face tools' guest-list row: which event is set up and how much of it is covered, with the
/// setup and coverage one click away. Shown only when the folder has a guest list.
struct EventGuestListRow: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let images: [ImageFile]
    var onSetUp: () -> Void
    var onShowPhotos: ((String) -> Void)?

    @State private var showCoverage = false

    var body: some View {
        if let event = viewModel.folderEvent {
            let summary = EventCoverage.summary(guests: event.guests, personShownPerPhoto: images.map(\.personShown))
            HStack(spacing: 8) {
                Image(systemName: event.kind.symbolName)
                    .foregroundStyle(.secondary)
                Text(event.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(EventCoverageView.progressText(photographed: summary.photographedCount, of: summary.guestCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(String(localized: "Coverage…")) { showCoverage = true }
                    .controlSize(.small)
                    .help(String(localized: "Which guests are photographed, from Person Shown"))
                    .popover(isPresented: $showCoverage, arrowEdge: .bottom) {
                        EventCoverageView(
                            event: event,
                            images: images,
                            faceViewModel: viewModel,
                            onShowPhotos: onShowPhotos.map { show in
                                { name in
                                    showCoverage = false
                                    show(name)
                                }
                            }
                        )
                    }
                Button(String(localized: "Change…")) { onSetUp() }
                    .controlSize(.small)
                    .help(String(localized: "Pick another event for this folder, or remove the guest list"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            let mismatches = viewModel.guestSpellingMismatches
            if let first = mismatches.first {
                GuestSpellingNotice(viewModel: viewModel, event: event, mismatch: first, all: mismatches)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 5)
            }
        }
    }
}

/// Points out a face group named one letter off a guest ("Erika Norwich" and the guest "Erica
/// Norwich"). It may be a typo or two people, so nothing changes until the photographer picks
/// a spelling or says they are different people.
struct GuestSpellingNotice: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let event: PhotoEvent
    let mismatch: GuestSpellingMismatch
    let all: [GuestSpellingMismatch]

    @State private var showAll = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(Self.sentence(mismatch))
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Self.explanation)
            GuestSpellingActions(viewModel: viewModel, event: event, mismatch: mismatch)
            if all.count > 1 {
                Button(String(localized: "\(all.count - 1) More…", comment: "More face group names one letter off the guest list")) {
                    showAll = true
                }
                .controlSize(.small)
                .popover(isPresented: $showAll, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Names one letter off the guest list")
                            .font(.headline)
                        Text(Self.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(all) { item in
                                    HStack(spacing: 6) {
                                        Text(Self.sentence(item))
                                            .font(.callout)
                                            .lineLimit(2)
                                        Spacer(minLength: 8)
                                        GuestSpellingActions(viewModel: viewModel, event: event, mismatch: item)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 320)
                    }
                    .padding(14)
                    .frame(width: 460)
                }
            }
            Spacer(minLength: 0)
        }
    }

    static func sentence(_ mismatch: GuestSpellingMismatch) -> String {
        String(localized: "The face group “\(mismatch.groupName)” is one letter off the guest “\(mismatch.guestName)”.")
    }

    static let explanation = String(localized: "Maybe a typo, maybe two different people. Until the spellings match, guest coverage doesn't count the group as that guest.")
}

/// Settle one near spelling: rename the face group, change the guest list, or keep both.
private struct GuestSpellingActions: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let event: PhotoEvent
    let mismatch: GuestSpellingMismatch

    @State private var store = EventStore.shared
    @State private var errorMessage: String?

    var body: some View {
        Menu(String(localized: "Fix…", comment: "Menu to settle a face group name one letter off a guest")) {
            Button(String(localized: "Rename Group to “\(mismatch.guestName)”")) {
                viewModel.nameGroup(mismatch.groupID, name: mismatch.guestName)
            }
            Button(String(localized: "Change Guest List to “\(mismatch.groupName)”")) {
                Task { await renameGuest() }
            }
            .disabled(store.event(byID: event.id) == nil)
            Divider()
            Button(String(localized: "Different People")) {
                Task { await viewModel.markDifferentPeople(mismatch) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .controlSize(.small)
        .help(String(localized: "Pick one spelling for both, or keep them apart as different people"))
        .alert(
            String(localized: "The guest list couldn't be changed"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            presenting: errorMessage
        ) { _ in
            Button("OK") { errorMessage = nil }
        } message: { message in
            Text(message)
        }
    }

    /// Changes the guest's name in the Events library (every folder using the event follows).
    private func renameGuest() async {
        guard var event = store.event(byID: event.id),
              let index = event.guests.firstIndex(where: { $0.id == mismatch.guestID }) else { return }
        let revision = event.revision
        event.guests[index].name = mismatch.groupName
        do {
            if try await store.upsert(event, expectedRevision: revision) == nil {
                errorMessage = String(localized: "The Events library moved while saving. Try again.")
            }
        } catch {
            errorMessage = UserFacingErrorCause.sentence(for: error)
        }
    }
}

/// Offers an event whose dates cover this folder's photos when the folder has no guest list yet,
/// like the mission and match suggestions. One click sets it up; dismissing hides it for the
/// folder for good (saved in its `FolderPreferences`).
struct EventDateSuggestionRow: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    let images: [ImageFile]
    var onOpenSetup: () -> Void

    @State private var store = EventStore.shared
    @State private var suggestion: EventDateSuggestion.Suggestion?
    @State private var isSaving = false

    private var taskKey: String {
        "\(folderURL?.path ?? "")|\(images.count)|\(store.allEvents().count)|\(viewModel.folderEvent?.id.uuidString ?? "")"
    }

    var body: some View {
        Group {
            if let suggestion, viewModel.folderEvent == nil, viewModel.folderPreferences.hidesEventDateSuggestion != true {
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.clock")
                        .foregroundStyle(.tint)
                    Text(String(localized: "These photos were taken during \(suggestion.event.displayName).", comment: "Face tools: suggestion to use an event's guest list for the folder"))
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(String(localized: "Use Its Guest List")) {
                        Task { await use(suggestion.event) }
                    }
                    .controlSize(.small)
                    .disabled(isSaving)
                    Button(String(localized: "Other Event…")) { onOpenSetup() }
                        .controlSize(.small)
                    Button {
                        Task { await viewModel.updateFolderPreferences { $0.hidesEventDateSuggestion = true } }
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Don’t suggest an event for this folder"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                Divider()
            }
        }
        .task(id: taskKey) {
            guard viewModel.folderEvent == nil, folderURL != nil else {
                suggestion = nil
                return
            }
            let events = await store.loadedEvents()
            let days = images.compactMap { $0.metadata?.captureDate }
                .compactMap { EventDateSuggestion.captureDay(from: $0) }
            suggestion = EventDateSuggestion.suggestions(captureDays: days, events: events, limit: 1).first
        }
    }

    private func use(_ event: PhotoEvent) async {
        guard let folderURL else { return }
        isSaving = true
        defer { isSaving = false }
        let owner = folderURL.standardizedFileURL
        let setup = FolderEventSetup(folderURL: owner, event: event)
        do {
            try await FolderEventSetupService.shared.save(setup)
            viewModel.folderEventSetup = setup
            NotificationCenter.default.post(name: .folderMissionContextDidChange, object: owner)
        } catch {
            onOpenSetup()
        }
    }
}
