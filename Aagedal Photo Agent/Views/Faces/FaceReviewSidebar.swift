import SwiftUI
import AppKit

/// Shared by the face and jersey review queues: whether the active card shows the zoomed crop
/// and the whole photo side by side in a wider queue.
let reviewQueueExpandedKey = "reviewQueueExpanded"

// MARK: - Face review sidebar

/// The face review queue: one question at a time about names Known People gave on its own,
/// groups that may be a known person, faces that may be in the wrong group, and groups that may
/// be the same person. Keyboard-driven like the jersey number queue.
struct FaceReviewSidebar: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let selectionState: FaceSelectionState
    /// The browser's photos and folder, for the names' write status and Write Names.
    var images: [ImageFile] = []
    var folderURL: URL?
    /// For the Person Shown list in the name field's suggestions.
    var settingsViewModel: SettingsViewModel?
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    /// False while something else owns ⌘Z, such as the full-screen viewer.
    var acceptsUndoShortcut = true
    var onResizingChanged: (Bool) -> Void = { _ in }

    @AppStorage("faceReviewSidebarWidth") private var width: Double = 340
    @AppStorage("reviewQueueExpandedWidth") private var expandedWidth: Double = 760
    @AppStorage(reviewQueueExpandedKey) private var isExpanded = false
    @AppStorage("faceReviewSidebarCollapsed") private var isCollapsed = false
    @State private var dragStartWidth: Double?
    @State private var focusedID: String?
    /// The question whose group was last scrolled to, so coming back to the queue from the
    /// face groups doesn't undo the scrolling done there.
    @State private var revealedID: String?
    /// Questions put off with "Decide later" (L), in that order: they wait at the end of the queue.
    /// Only for this session; nothing about them is stored.
    @State private var deferredIDs: [String] = []
    /// The item whose name field is open.
    @State private var namingItemID: String?
    @State private var cursorPushed = false
    @FocusState private var keyboardFocused: Bool
    /// The height of the list of questions, and of the active card, to keep the card in view.
    @State private var listHeight: CGFloat = 0
    @State private var activeCardHeight: CGFloat = 0
    /// Bumped whenever the active card changes size: when it grows into its large layout, and
    /// when its pictures arrive.
    @State private var activeCardResizes = 0

    private var widthRange: ClosedRange<Double> { isExpanded ? 560...1400 : 280...540 }

    var body: some View {
        let items = ordered(viewModel.faceReviewQueue)
        let hiddenByFilter = viewModel.reviewPhotoScope == nil
            ? 0 : viewModel.allFaceReviewItems.count - items.count { !$0.isUnnamedGroup }
        let lastStep = viewModel.lastFaceReviewStep
        // Where the focused question's answer points, marked in the grid with what a Yes does.
        let reviewTarget = items.first { $0.id == focusedID }.map(Self.reviewTarget(for:))
        // Stays open after the last item, so that decision can still be undone, and while the
        // browser's filters hide questions, so it says so.
        if isCollapsed, !items.isEmpty {
            collapsedStrip(count: items.count)
        } else if !items.isEmpty || lastStep != nil || hiddenByFilter > 0 {
            HStack(spacing: 0) {
                ReviewQueueResizeHandle(
                    width: isExpanded ? $expandedWidth : $width,
                    range: widthRange,
                    dragStartWidth: $dragStartWidth,
                    cursorPushed: $cursorPushed,
                    onResizingChanged: onResizingChanged
                )
                content(items: items, lastStep: lastStep, hiddenByFilter: hiddenByFilter)
                    .frame(width: isExpanded ? expandedWidth : width)
            }
            .background {
                UndoShortcutView(
                    // While a name is typed, ⌘Z belongs to the text.
                    canUndo: acceptsUndoShortcut && viewModel.lastFaceReviewStep != nil && namingItemID == nil,
                    canRedo: false,
                    onUndo: undoLast,
                    onRedo: {}
                )
            }
            .onChange(of: items.map(\.id)) { oldIDs, ids in
                deferredIDs.removeAll { !ids.contains($0) }
                // A decision can rebuild the queue (a merge, a name, a new Known People match) so
                // the question after it is gone too. Stay where the user was, not back at the top.
                guard let focusedID, !ids.contains(focusedID) else {
                    if focusedID == nil { self.focusedID = ids.first }
                    return
                }
                let start = (oldIDs.firstIndex(of: focusedID) ?? 0) + 1
                let survivor = oldIDs.dropFirst(start).first { ids.contains($0) }
                self.focusedID = survivor ?? ids.last
            }
            .onAppear {
                if focusedID == nil { focusedID = items.first?.id }
            }
            .onChange(of: focusedID) { _, id in
                if namingItemID != id { namingItemID = nil }
                // Not while someone works in the grid, where a question moving on because its
                // group changed shouldn't scroll the grid away. The queue's own focus flag can
                // be stale after typing a name, so it isn't asked.
                if selectionState.keyboardArea != .faces { revealFocusedGroup() }
            }
            .onChange(of: reviewTarget, initial: true) { _, target in
                selectionState.reviewTarget = target
            }
            .onChange(of: keyboardFocused) { _, focused in
                selectionState.keyboardAreaDidChange(.queue, isActive: focused)
                // Only a question that moved on while the grid had the keyboard; back on the
                // same one, the grid stays where the user scrolled it (to find a group to drag to).
                if focused, focusedID != revealedID { revealFocusedGroup() }
            }
            .onChange(of: selectionState.queueFocusRequestToken) { _, _ in
                keyboardFocused = false
                DispatchQueue.main.async { keyboardFocused = true }
            }
            .onChange(of: cleanFeedURL(items: items), initial: true) { _, url in
                CleanFeedController.shared.setReviewPreview(url, owner: "faceReview")
            }
            .onDisappear {
                selectionState.queueDidClose()
                CleanFeedController.shared.setReviewPreview(nil, owner: "faceReview")
            }
        }
    }

    /// The focused question's photo for the external clean feed.
    private func cleanFeedURL(items: [FaceRecognitionViewModel.FaceReviewItem]) -> URL? {
        guard let item = items.first(where: { $0.id == focusedID }),
              let faceID = item.focusFaceID(in: viewModel) else { return nil }
        return viewModel.face(byID: faceID)?.imageURL
    }

    private func content(items: [FaceRecognitionViewModel.FaceReviewItem],
                         lastStep: FaceRecognitionViewModel.FaceReviewStep?,
                         hiddenByFilter: Int) -> some View {
        let questionCount = items.count { !$0.isUnnamedGroup }
        let unnamedCount = items.count - questionCount
        let firstUnnamedID = items.first(where: \.isUnnamedGroup)?.id
        let writeStatus = questionCount == 0 ? viewModel.personShownWriteStatus(images: images) : .empty
        return VStack(spacing: 0) {
            if let lastStep {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                    Text(lastStep.summary).font(.caption.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo", action: undoLast)
                        .controlSize(.small)
                        .help("Undo this decision (⌘Z)")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .id(lastStep.id)
                Divider()
            }
            header(count: questionCount, unnamedCount: unnamedCount, hiddenByFilter: hiddenByFilter)
            Divider()
            if questionCount == 0 {
                Text(hiddenByFilter > 0
                     ? "Nothing to review in the photos the browser's filters show. \(ReviewQueueFilterBadge.questionsAboutOtherPhotos(hiddenByFilter))"
                     : unnamedCount > 0 ? "No questions left. Name the faces below, or leave them out." : "Nothing left to review.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 20)
                    .padding(.bottom, writeStatus.hasNames ? 8 : 20)
                    .frame(maxWidth: .infinity)
                if writeStatus.hasNames {
                    VStack(spacing: 8) {
                        Text(writeStatus.summary)
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if writeStatus.pendingPhotoCount > 0 {
                            AppendNamesButton(viewModel: viewModel, images: images, folderURL: folderURL, style: .compact)
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(items) { item in
                            if item.id == firstUnnamedID {
                                unnamedSectionHeader(count: unnamedCount, isFirst: questionCount == 0)
                            }
                            FaceReviewRow(
                                item: item,
                                viewModel: viewModel,
                                settingsViewModel: settingsViewModel,
                                isActive: item.id == focusedID,
                                hasKeyboard: keyboardFocused,
                                isExpanded: isExpanded,
                                isNaming: namingItemID == item.id,
                                onOpenFullScreen: onOpenFullScreen,
                                onActivate: { focusedID = item.id; keyboardFocused = true },
                                onAccept: { decide(item, viewModel.acceptFaceReviewItem) },
                                onLater: { decideLater(item) },
                                onDecline: { decide(item, decline) },
                                onUnmatched: { decide(item, viewModel.rejectFaceReviewItem) },
                                onAlternative: { alternative in
                                    decide(item) { viewModel.chooseFaceReviewAlternative(alternative, for: $0) }
                                },
                                onStartNaming: { startNaming(item) },
                                onName: { name in
                                    namingItemID = nil
                                    decide(item) { viewModel.nameFaceReviewItem($0, name: name) }
                                    refocusQueue()
                                },
                                onCancelNaming: { byKeyboard in
                                    namingItemID = nil
                                    // Clicking elsewhere leaves the keyboard where it went.
                                    if byKeyboard { refocusQueue() }
                                }
                            )
                            .id(item.id)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                guard item.id == focusedID else { return }
                                activeCardHeight = height
                                activeCardResizes &+= 1
                            }
                        }
                    }
                    .padding(8)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                .onChange(of: focusedID) { _, id in scrollToActiveCard(proxy, id: id) }
                // The card grows after it becomes active, and again when its pictures load, so
                // a scroll worked out for its old size can leave part of it out of view.
                .onChange(of: activeCardResizes) { _, _ in scrollToActiveCard(proxy, id: focusedID) }
            }
            if !items.isEmpty { legend.opacity(keyboardFocused ? 1 : 0.45) }
        }
        .background(.background)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { keyboardFocused = true })
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress { handleKey($0, items: ordered(viewModel.faceReviewQueue)) }
    }

    /// The queue tucked away: a thin strip with the number of open questions.
    private func collapsedStrip(count: Int) -> some View {
        HStack(spacing: 0) {
            Divider()
            Button {
                isCollapsed = false
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "person.crop.square.badge.camera")
                    Text("\(count)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.top, 10)
                .frame(width: 30)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show the face review queue (\(count) to check)")
            .accessibilityLabel("Show face review queue, \(count) to check")
        }
        .background(.bar)
    }

    /// Above the groups still to name, after the questions.
    private func unnamedSectionHeader(count: Int, isFirst: Bool) -> some View {
        HStack(spacing: 6) {
            Text("Not named yet").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text("\(count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
            Spacer(minLength: 0)
        }
        .padding(.top, isFirst ? 0 : 10)
        .padding(.horizontal, 2)
        .help("Groups nobody has named yet, most faces first. Return or E names one; Backspace leaves it out of Person Shown.")
    }

    private func header(count: Int, unnamedCount: Int = 0, hiddenByFilter: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.crop.square.badge.camera").font(.caption2).foregroundStyle(.secondary)
            Text("Face review").font(.caption.weight(.semibold))
            Text("names and groups to check")
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            Spacer()
            if viewModel.reviewPhotoScope != nil {
                ReviewQueueFilterBadge(hiddenDescription: hiddenByFilter > 0
                                       ? ReviewQueueFilterBadge.questionsAboutOtherPhotos(hiddenByFilter) : nil)
            }
            if count > 0 {
                Text("\(count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.tint, in: Capsule())
                    .foregroundStyle(.white)
                    .help("Questions to check")
            }
            if unnamedCount > 0 {
                Text("\(unnamedCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help("Groups not named yet")
            }
            ReviewQueueExpandButton(isExpanded: $isExpanded)
            Button {
                isCollapsed = true
            } label: {
                Image(systemName: "sidebar.trailing")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Hide the face review queue")
            .accessibilityLabel("Hide face review queue")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.bar)
    }

    private var legend: some View {
        VStack(spacing: 0) {
            Divider()
            FlowLayout(spacing: 8) {
                legendItem("↑↓", "move")
                legendItem("⏎", "yes")
                legendItem("⌫", "no / new person")
                legendItem("2–4", "others")
                legendItem("E", "name")
                legendItem("U", "unmatched")
                legendItem("L", "later")
                legendItem("X", "expand")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    private func legendItem(_ key: String, _ label: LocalizedStringKey) -> some View {
        HStack(spacing: 3) {
            KeyCap(key)
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    // MARK: Actions (each moves on to the next item)

    /// The ⌫ answer: a face that isn't this person becomes a new person of its own; a group
    /// simply keeps its own way.
    private func decline(_ item: FaceRecognitionViewModel.FaceReviewItem) {
        if item.isAboutOneFace {
            viewModel.newPersonForFaceReviewItem(item)
        } else {
            viewModel.rejectFaceReviewItem(item)
        }
    }

    /// The queue as shown: items put off with "Decide later" wait at the end of their section
    /// (the questions, then the groups still to name).
    private func ordered(_ items: [FaceRecognitionViewModel.FaceReviewItem]) -> [FaceRecognitionViewModel.FaceReviewItem] {
        guard !deferredIDs.isEmpty else { return items }
        let deferred = Set(deferredIDs)
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func section(_ unnamed: Bool) -> [FaceRecognitionViewModel.FaceReviewItem] {
            items.filter { $0.isUnnamedGroup == unnamed && !deferred.contains($0.id) }
                + deferredIDs.compactMap { byID[$0] }.filter { $0.isUnnamedGroup == unnamed }
        }
        return section(false) + section(true)
    }

    /// L: puts the question at the end of the queue and moves on to the one that takes its place.
    private func decideLater(_ item: FaceRecognitionViewModel.FaceReviewItem) {
        let items = ordered(viewModel.faceReviewQueue)
        guard let index = items.firstIndex(where: { $0.id == item.id }), items.count > 1 else { return }
        deferredIDs.removeAll { $0 == item.id }
        deferredIDs.append(item.id)
        let after = ordered(viewModel.faceReviewQueue)
        focusedID = after[min(index, after.count - 1)].id
        keyboardFocused = true
    }

    private func decide(_ item: FaceRecognitionViewModel.FaceReviewItem,
                        _ action: (FaceRecognitionViewModel.FaceReviewItem) -> Void) {
        let items = ordered(viewModel.faceReviewQueue)
        let index = items.firstIndex { $0.id == item.id }
        action(item)
        let remaining = ordered(viewModel.faceReviewQueue)
        if let index, !remaining.isEmpty {
            focusedID = remaining[min(index, remaining.count - 1)].id
        } else {
            focusedID = remaining.first?.id
        }
        keyboardFocused = true
    }

    private func undoLast() {
        viewModel.undoLastFaceReviewStep()
        keyboardFocused = true
        revealFocusedGroup()
    }

    /// Shows the whole active card: centred when it fits, else from its top, where the faces
    /// and the question are.
    private func scrollToActiveCard(_ proxy: ScrollViewProxy, id: String?) {
        guard let id else { return }
        DispatchQueue.main.async {
            guard focusedID == id else { return }
            let anchor: UnitPoint = activeCardHeight + 24 > listHeight ? .top : .center
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: anchor) }
        }
    }

    private func startNaming(_ item: FaceRecognitionViewModel.FaceReviewItem) {
        guard viewModel.faceReviewNaming(for: item) != nil else { return }
        focusedID = item.id
        namingItemID = item.id
    }

    /// The name field had the keyboard; give it back once the field is gone. The field stops
    /// editing first, so the queue's focus flag doesn't end up out of step with the keyboard.
    private func refocusQueue() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        keyboardFocused = false
        DispatchQueue.main.async { keyboardFocused = true }
    }

    /// The group a Yes puts the face in, merges into or names, with a note on what it does there,
    /// as the jersey queue marks its target.
    static func reviewTarget(for item: FaceRecognitionViewModel.FaceReviewItem) -> FaceSelectionState.ReviewTarget {
        let note: String = switch item.kind {
        case .uncertainFace(_, _, .couldBe): String(localized: "+ this face")
        case .uncertainFace: String(localized: "keeps this face")
        case .autoNamed(_, let name): "✓ \(name)"
        case .knownPerson(let suggestion):
            suggestion.targetGroupID == nil ? "→ \(suggestion.personName)" : String(localized: "+ merges a group")
        case .possibleMerge: String(localized: "+ merges a group")
        case .unnamed: String(localized: "to name", comment: "Review target note: this group is the one to name")
        }
        return .group(item.targetGroupID, note: note)
    }

    /// Scrolls the face groups on the left to the group the answer points to, which is marked.
    private func revealFocusedGroup() {
        guard let item = viewModel.faceReviewQueue.first(where: { $0.id == focusedID }) else { return }
        revealedID = item.id
        selectionState.revealGroup(item.targetGroupID)
    }

    private func openFullScreen(_ item: FaceRecognitionViewModel.FaceReviewItem) {
        guard let faceID = item.focusFaceID(in: viewModel),
              let face = viewModel.faceData?.faces.first(where: { $0.id == faceID }) else { return }
        onOpenFullScreen?(face.imageURL, faceID)
    }

    private func handleKey(_ press: KeyPress, items: [FaceRecognitionViewModel.FaceReviewItem]) -> KeyPress.Result {
        // While a name is typed, every key belongs to the name field: the arrows move through
        // its suggestions, Return picks one, and letters are part of the name. SwiftUI can
        // still consider the queue focused then, so its keys would otherwise get here first.
        guard !items.isEmpty, namingItemID == nil else { return .ignored }
        let index = items.firstIndex { $0.id == focusedID } ?? 0
        let current = items[index]
        switch press.key {
        case .upArrow: focusedID = items[max(0, index - 1)].id; return .handled
        case .downArrow: focusedID = items[min(items.count - 1, index + 1)].id; return .handled
        case .return:
            if current.isUnnamedGroup { startNaming(current) } else { decide(current, viewModel.acceptFaceReviewItem) }
            return .handled
        // The Backspace key sends U+007F, while SwiftUI's `.delete` is U+0008.
        case .delete, .deleteForward, KeyEquivalent("\u{7F}"):
            decide(current, decline); return .handled
        case .space: openFullScreen(current); return .handled
        default: break
        }
        switch press.characters.lowercased() {
        case "k": focusedID = items[max(0, index - 1)].id; return .handled
        case "j": focusedID = items[min(items.count - 1, index + 1)].id; return .handled
        case "y", "1":
            if current.isUnnamedGroup { startNaming(current) } else { decide(current, viewModel.acceptFaceReviewItem) }
            return .handled
        case "n": decide(current, decline); return .handled
        case "u":
            if current.isAboutOneFace { decide(current, viewModel.rejectFaceReviewItem) }
            return .handled
        case "2", "3", "4":
            let alternatives = current.alternatives
            if let digit = Int(press.characters), alternatives.indices.contains(digit - 2) {
                let alternative = alternatives[digit - 2]
                decide(current) { viewModel.chooseFaceReviewAlternative(alternative, for: $0) }
            }
            return .handled
        case "e": startNaming(current); return .handled
        case "l": decideLater(current); return .handled
        case "o": openFullScreen(current); return .handled
        case "x": isExpanded.toggle(); return .handled
        default: return .ignored
        }
    }
}

// MARK: - Row

private struct FaceReviewRow: View {
    let item: FaceRecognitionViewModel.FaceReviewItem
    @Bindable var viewModel: FaceRecognitionViewModel
    let settingsViewModel: SettingsViewModel?
    let isActive: Bool
    let hasKeyboard: Bool
    let isExpanded: Bool
    /// The name field is open in this card.
    let isNaming: Bool
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onActivate: () -> Void
    var onAccept: () -> Void
    /// L: the question waits at the end of the queue.
    var onLater: () -> Void = {}
    /// ⌫: a face becomes a new person; a group keeps its own way.
    var onDecline: () -> Void
    /// U: a face goes to (or stays in) Unmatched.
    var onUnmatched: () -> Void
    var onAlternative: (FaceRecognitionViewModel.FaceReviewItem.Alternative) -> Void
    /// E: answer with a typed name.
    var onStartNaming: () -> Void
    var onName: (String) -> Void
    /// True for Escape, false for clicking elsewhere.
    var onCancelNaming: (_ byKeyboard: Bool) -> Void

    private var naming: FaceRecognitionViewModel.FaceReviewNaming? { viewModel.faceReviewNaming(for: item) }

    /// Keys 2 to 4 pick the first three other answers.
    private var alternatives: [FaceRecognitionViewModel.FaceReviewItem.Alternative] {
        Array(item.alternatives.prefix(3))
    }

    private func groupName(_ groupID: UUID) -> String {
        viewModel.group(byID: groupID)?.name ?? String(localized: "this unnamed group")
    }

    private var title: String {
        switch item.kind {
        case .autoNamed(_, let name): String(localized: "Is this \(name)?")
        case .knownPerson(let suggestion): String(localized: "Is this \(suggestion.personName)?")
        case .possibleMerge(_, let other, _):
            viewModel.group(byID: other)?.name.map { String(localized: "Is this also \($0)?") } ?? String(localized: "Same person?")
        case .unnamed: String(localized: "Who is this?")
        case .uncertainFace(_, let groupID, let doubt):
            switch doubt {
            case .weakResemblance: String(localized: "Does this face belong in \(groupName(groupID))?")
            case .closerTo(let name, _): String(localized: "\(groupName(groupID).capitalizedFirst) or \(name)?")
            case .couldBe(let candidates):
                candidates.count > 1 ? String(localized: "\(candidates[0].name) or \(candidates[1].name)?") : String(localized: "Is this \(candidates[0].name)?")
            }
        }
    }

    private var explanation: String {
        [whyAsked, jerseyNote].compactMap { $0 }.joined(separator: " ")
    }

    private var whyAsked: String {
        switch item.kind {
        case .autoNamed:
            String(localized: "Named automatically from Known People. Confirm it, or say no and the name is removed.")
        case .knownPerson(let suggestion):
            (suggestion.targetGroupID == nil
                ? String(localized: "Looks like this person in Known People (\(suggestion.matchedFaceCount) of \(suggestion.sampledFaceCount) faces agree).")
                : String(localized: "Looks like this person in Known People, who already has a group here. Yes merges the groups."))
                + (suggestion.alternatives.isEmpty ? "" : " " + String(localized: "Could also be \(Self.list(suggestion.alternatives.map(\.personName)))."))
        case .possibleMerge:
            String(localized: "These groups look alike, but not enough to group them automatically.")
        case .unnamed(let groupID):
            unnamedFaceCount(groupID) > 1
                ? String(localized: "Not named yet: \(unnamedFaceCount(groupID)) faces in this group.")
                : String(localized: "Not named yet.")
        case .uncertainFace(_, _, let doubt):
            switch doubt {
            case .weakResemblance: String(localized: "This face only loosely resembles the others in the group.")
            case .closerTo: String(localized: "This face looks more like another named person than the group it is in.")
            case .couldBe: String(localized: "This face was left unmatched, but it looks like a named person.")
            }
        }
    }

    private func unnamedFaceCount(_ groupID: UUID) -> Int {
        viewModel.group(byID: groupID).map { viewModel.faces(in: $0).count } ?? 0
    }

    /// What the shirt numbers say: that one agrees with the name asked about, or whose number is
    /// under the face.
    private var jerseyNote: String? {
        if let agreement = item.jerseyAgreement {
            guard agreement.source == .subject else {
                return String(localized: "#\(agreement.number) is in the photo too.")
            }
            if let faces = shirtUnderFaces(agreement) {
                return String(localized: "Shirt #\(agreement.number) under \(faces.count) of its \(faces.total) faces agrees.")
            }
            return String(localized: "Shirt #\(agreement.number) under the face agrees.")
        }
        guard let hint = item.jerseyHints.first(where: { $0.source == .subject }) else { return nil }
        return teamSheetSentence(hint, player: hint.playerName)
    }

    /// For a group with several faces: how many of them the shirt is under ("shirt #7 under 3 of
    /// its 5 faces"); nil when the shirt is simply "under the face".
    private func shirtUnderFaces(_ hint: FaceRecognitionViewModel.FaceReviewItem.JerseyHint) -> (count: Int, total: Int)? {
        guard !item.isAboutOneFace, let group = viewModel.group(byID: item.groupID) else { return nil }
        let faceCount = viewModel.faces(in: group).count
        return faceCount > 1 ? (count: hint.faceCount, total: faceCount) : nil
    }

    /// "Shirt #7 under the face is Kari on the team sheet.", as one sentence per placement.
    private func teamSheetSentence(_ hint: FaceRecognitionViewModel.FaceReviewItem.JerseyHint, player: String) -> String {
        switch hint.source {
        case .subject:
            if let faces = shirtUnderFaces(hint) {
                return String(localized: "Shirt #\(hint.number) under \(faces.count) of its \(faces.total) faces is \(player) on the team sheet.")
            }
            return String(localized: "Shirt #\(hint.number) under the face is \(player) on the team sheet.")
        case .photo:
            return String(localized: "#\(hint.number), in the photo under no face, is \(player) on the team sheet.")
        case .otherFace:
            return String(localized: "#\(hint.number), in the photo under another face, is \(player) on the team sheet.")
        }
    }

    /// "Kari", "Kari or Per".
    private static func list(_ names: [String]) -> String {
        names.count > 1
            ? String(localized: "\(names.dropLast().joined(separator: ", ")) or \(names.last!)", comment: "Joins alternative names: \"Kari, Per or Ola\"")
            : names.first ?? ""
    }

    /// Faces on the left: the one in question, or a group's best faces, starting with the face
    /// the photo shows.
    private var subjectFaceIDs: [UUID] {
        switch item.kind {
        case .uncertainFace(let faceID, _, _):
            return [faceID]
        default:
            let focus = item.focusFaceID(in: viewModel)
            return (focus.map { [$0] } ?? []) + sampleFaceIDs(item.groupID, excluding: focus, limit: 3)
        }
    }

    /// Who the subject is compared with: label and faces.
    private var comparisons: [(label: String, faceIDs: [UUID])] {
        switch item.kind {
        case .autoNamed, .unnamed:
            return []
        case .knownPerson(let suggestion):
            // The group a Yes merges into.
            guard let target = suggestion.targetGroupID else { return [] }
            return [(String(localized: "\(groupName(target).capitalizedFirst) in this folder"), sampleFaceIDs(target, excluding: nil))]
        case .possibleMerge(_, let other, _):
            return [(groupName(other).capitalizedFirst, sampleFaceIDs(other, excluding: nil))]
        case .uncertainFace(let faceID, let groupID, let doubt):
            switch doubt {
            case .weakResemblance:
                return [(groupName(groupID).capitalizedFirst, sampleFaceIDs(groupID, excluding: faceID))]
            case .closerTo(let name, let other):
                return [(groupName(groupID).capitalizedFirst, sampleFaceIDs(groupID, excluding: faceID)),
                        (name, sampleFaceIDs(other, excluding: nil))]
            case .couldBe(let candidates):
                return candidates.map { ($0.name, sampleFaceIDs($0.groupID, excluding: nil)) }
            }
        }
    }

    /// Runner-up people for a group, shown with their Known People picture.
    private var knownPersonAlternatives: [KnownPersonSuggestion.Alternative] {
        if case .knownPerson(let suggestion) = item.kind { return Array(suggestion.alternatives.prefix(2)) }
        return []
    }

    private var knownPersonID: UUID? {
        switch item.kind {
        case .autoNamed(let groupID, _): viewModel.group(byID: groupID)?.knownPersonID
        case .knownPerson(let suggestion): suggestion.personID
        default: nil
        }
    }

    private func sampleFaceIDs(_ groupID: UUID, excluding faceID: UUID?, limit: Int = 4) -> [UUID] {
        guard let group = viewModel.group(byID: groupID) else { return [] }
        return viewModel.faces(in: group)
            .filter { $0.id != faceID }
            .sorted { ($0.qualityScore ?? 0) > ($1.qualityScore ?? 0) }
            .prefix(limit)
            .map(\.id)
    }

    private var focusFace: DetectedFace? {
        guard let id = item.focusFaceID(in: viewModel) else { return nil }
        return viewModel.faceData?.faces.first { $0.id == id }
    }

    var body: some View {
        Group {
            if isActive { activeCard } else { compactRow }
        }
        .padding(8)
        // Same card styling as the jersey review queue.
        .background(
            isActive ? AnyShapeStyle(Color.accentColor.opacity(hasKeyboard ? 0.15 : 0.05)) : AnyShapeStyle(.quaternary.opacity(0.4)),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(hasKeyboard ? 1 : 0.35), lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onActivate)
    }

    /// The active card of the expanded queue is read from further away: a large question and
    /// large buttons with large key hints, as in the jersey review queue.
    private var isLarge: Bool { isActive && isExpanded }
    private var keyCapSize: CGFloat { isLarge ? 13 : 9 }

    private var compactRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                FaceReviewThumbnail(viewModel: viewModel, faceID: subjectFaceIDs.first, size: 48)
                    .faceContextPreview(subjectFaceIDs.first.flatMap { viewModel.face(byID: $0) })
                    .onDrag(dragProvider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(explanation)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            actions
        }
    }

    @ViewBuilder
    private var activeCard: some View {
        if isExpanded {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    zoomedFaces(size: 150)
                    text
                    actions
                }
                // As wide as the jersey queue's column; anything wider is cut off rather than
                // drawn over the photo.
                .frame(width: 300, alignment: .leading)
                .clipped()
                if let face = focusFace {
                    FacePhotoContext(viewModel: viewModel, face: face, maxHeight: 420, jerseyMarks: jerseyMarks)
                        .frame(maxWidth: .infinity)
                        .reviewCardClick(activate: onActivate) { onOpenFullScreen?(face.imageURL, face.id) }
                        .help("Double-click to open the photo")
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                zoomedFaces(size: 96)
                text
                actions
            }
        }
    }

    /// The shirt numbers the card mentions, boxed in the photo with the player they point to.
    private var jerseyMarks: [FaceRecognitionViewModel.FaceReviewItem.JerseyHint] {
        item.jerseyHints + (item.jerseyAgreement.map { [$0] } ?? [])
    }

    /// The zoomed face with the faces it is compared with. Next to a large face there is only
    /// room for the narrow Known People pictures, so the strips of faces go underneath it.
    @ViewBuilder
    private func zoomedFaces(size: CGFloat) -> some View {
        if isExpanded {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    subjectFace(size: size)
                    knownPeoplePictures(size: size)
                }
                faceStrips(size: size)
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                subjectFace(size: size)
                VStack(alignment: .leading, spacing: 6) {
                    knownPeoplePictures(size: size)
                    faceStrips(size: size)
                }
            }
        }
    }

    /// Dragging the face onto a group in the Face Bar or the group overview answers the card
    /// with that group (`FaceRecognitionViewModel.dropFaceReviewItem`).
    private func dragProvider() -> NSItemProvider {
        NSItemProvider(object: FaceRecognitionViewModel.faceReviewDragPayload(for: item) as NSString)
    }

    private var dragHelp: String {
        if case .uncertainFace = item.kind {
            return String(localized: "Double-click to open the photo (Space). Drag the face onto a group to put it there.")
        }
        return String(localized: "Double-click to open the photo (Space). Drag onto a group to merge this group into it.")
    }

    /// The face in question. The narrow queue has no room for the photo, so resting the pointer
    /// on the face shows it; the wide queue shows the photo beside the card already.
    @ViewBuilder
    private func subjectFace(size: CGFloat) -> some View {
        let button = FaceFrameThumbnail(viewModel: viewModel, faceID: subjectFaceIDs.first, size: size)
            .reviewCardClick(activate: onActivate) {
                if let face = focusFace { onOpenFullScreen?(face.imageURL, face.id) }
            }
            .onDrag(dragProvider)
            .help(dragHelp)
        if isExpanded {
            button
        } else {
            button.hoverPreview {
                if let face = focusFace {
                    FacePhotoContext(viewModel: viewModel, face: face, maxHeight: 380, jerseyMarks: jerseyMarks)
                        .padding(8)
                        .frame(width: 480)
                }
            }
        }
    }

    /// The shirt number under the face to show on the card: the one that agrees with the name
    /// asked about, or else the one most often under the faces.
    private var shownShirt: FaceRecognitionViewModel.FaceReviewItem.JerseyHint? {
        if let agreement = item.jerseyAgreement, agreement.source == .subject { return agreement }
        return item.jerseyHints.first { $0.source == .subject }
    }

    /// The suggested known person and the runner-ups, and the shirt number under the face.
    @ViewBuilder
    private func knownPeoplePictures(size: CGFloat) -> some View {
        if knownPersonID != nil || !knownPersonAlternatives.isEmpty || shownShirt != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let shirt = shownShirt {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Shirt #\(shirt.number)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        JerseyNumberReviewThumbnail(hint: shirt, size: size * 0.45)
                    }
                    .help("\(shirt.playerName) wears #\(shirt.number) on the team sheet.")
                }
                if let knownPersonID {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Known People").font(.caption2).foregroundStyle(.secondary)
                        KnownPersonReviewThumbnail(personID: knownPersonID, size: size * 0.45)
                            .hoverPreview { KnownPersonReviewThumbnail(personID: knownPersonID, size: 220).padding(6) }
                    }
                }
                ForEach(knownPersonAlternatives, id: \.personID) { alternative in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Or \(alternative.personName)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        KnownPersonReviewThumbnail(personID: alternative.personID, size: size * 0.32)
                            .hoverPreview { KnownPersonReviewThumbnail(personID: alternative.personID, size: 220).padding(6) }
                    }
                }
            }
        }
    }

    /// More faces from the group, and the faces of the people it is compared with.
    @ViewBuilder
    private func faceStrips(size: CGFloat) -> some View {
        if subjectFaceIDs.count > 1 || !comparisons.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if subjectFaceIDs.count > 1 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("More from this group").font(.caption2).foregroundStyle(.secondary)
                        faceStrip(Array(subjectFaceIDs.dropFirst()), size: size * 0.32)
                    }
                }
                ForEach(Array(comparisons.enumerated()), id: \.offset) { _, comparison in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(comparison.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        faceStrip(comparison.faceIDs, size: size * 0.32)
                    }
                }
            }
        }
    }

    /// Small faces; resting the pointer on one shows it larger with its surroundings, as in the
    /// group grid, so both people can be compared without finding their groups.
    private func faceStrip(_ faceIDs: [UUID], size: CGFloat) -> some View {
        HStack(spacing: 3) {
            ForEach(faceIDs, id: \.self) { id in
                FaceReviewThumbnail(viewModel: viewModel, faceID: id, size: size)
                    .faceContextPreview(viewModel.face(byID: id))
            }
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: isLarge ? 6 : 2) {
            Text(title)
                .font(isLarge ? .title2.weight(.semibold) : .callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(explanation)
                .font(isLarge ? .callout : .caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var acceptLabel: String {
        switch item.kind {
        case .autoNamed: String(localized: "Yes")
        case .knownPerson(let suggestion): suggestion.targetGroupID == nil ? String(localized: "Yes, name it") : String(localized: "Yes, merge")
        case .possibleMerge: String(localized: "Yes, merge")
        case .unnamed: String(localized: "Name…")
        case .uncertainFace(_, _, let doubt):
            switch doubt {
            case .couldBe(let candidates): candidates[0].name
            case .closerTo: String(localized: "Keep here")
            case .weakResemblance: String(localized: "Belongs here")
            }
        }
    }

    private var declineLabel: String {
        switch item.kind {
        case .possibleMerge: String(localized: "Different people")
        case .uncertainFace: String(localized: "New person")
        case .autoNamed, .knownPerson: String(localized: "Someone else")
        case .unnamed: String(localized: "Leave out")
        }
    }

    private var unmatchedLabel: String {
        if case .uncertainFace(_, _, .couldBe) = item.kind { return String(localized: "Leave unmatched") }
        return String(localized: "Unmatched")
    }

    /// Yes is the prominent choice, with a checkmark, as Confirm is in the jersey queue; then the
    /// other people it may be, then the ways to say no. The buttons wrap in a narrow queue. The
    /// active card shows each action's key, dimmed while the keyboard is elsewhere.
    @ViewBuilder
    private var actions: some View {
        if isNaming, let naming {
            nameField(naming)
        } else {
            actionButtons
        }
    }

    /// Typing the name in place of the buttons. Return answers; Escape or clicking elsewhere
    /// goes back to the buttons.
    private func nameField(_ naming: FaceRecognitionViewModel.FaceReviewNaming) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.isUnnamedGroup ? String(localized: "Who is this?") : namingPrompt(naming))
                .font(isLarge ? .callout.weight(.medium) : .caption.weight(.medium))
            FaceReviewNameField(
                viewModel: viewModel,
                settingsViewModel: settingsViewModel,
                excludingGroupID: naming == .nameGroup ? item.groupID : nil,
                isLarge: isLarge,
                onCommit: onName,
                onCancel: onCancelNaming
            )
            .frame(height: isLarge ? 28 : 22)
            HStack(spacing: 6) {
                KeyCap("⏎", size: keyCapSize)
                Text(naming == .mergeAndName ? "merge and name" : "name").font(.system(size: 10)).foregroundStyle(.secondary)
                KeyCap("esc", size: keyCapSize)
                Text("cancel").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func namingPrompt(_ naming: FaceRecognitionViewModel.FaceReviewNaming) -> String {
        switch naming {
        case .nameGroup: String(localized: "Keep the face here and name the group:")
        case .mergeAndName: String(localized: "Merge the groups and name the person:")
        case .nameFace: String(localized: "Who is this?")
        case .otherName: String(localized: "Who is this instead?")
        }
    }

    private func namingLabel(_ naming: FaceRecognitionViewModel.FaceReviewNaming) -> String {
        switch naming {
        case .nameGroup: String(localized: "Name it…")
        case .mergeAndName: String(localized: "Merge and name…")
        case .nameFace: String(localized: "Name…")
        case .otherName: String(localized: "Other name…")
        }
    }

    private func namingHelp(_ naming: FaceRecognitionViewModel.FaceReviewNaming) -> String {
        switch naming {
        case .nameGroup:
            String(localized: "Keep the face in this group and type the group's name.")
        case .mergeAndName:
            String(localized: "Merge the groups and type the person's name.")
        case .nameFace:
            String(localized: "Type who this is. A name another group has moves the face there; a new name gets a group of its own.")
        case .otherName:
            String(localized: "Type who this is instead. A name another group has merges this group into it.")
        }
    }

    private var actionButtons: some View {
        FlowLayout(spacing: 6) {
            if item.isUnnamedGroup {
                // The answer is a name, so naming is the main action.
                actionButton(acceptLabel, systemImage: "character.cursor.ibeam", key: "⏎", prominent: true,
                             action: onStartNaming)
                    .help("Type who this is. A name another group has merges this group into it. (Return or E)")
            } else {
                actionButton(acceptLabel, systemImage: "checkmark", key: "⏎", prominent: true, action: onAccept)
            }
            ForEach(Array(alternatives.enumerated()), id: \.offset) { index, alternative in
                actionButton(alternativeLabel(alternative),
                             systemImage: alternative.jersey != nil ? "tshirt"
                                : alternative.target == .guest ? "list.bullet.rectangle" : "arrow.right",
                             key: "\(index + 2)", prominent: false) { onAlternative(alternative) }
                    .help(alternativeHelp(alternative))
            }
            if let naming, !item.isUnnamedGroup {
                actionButton(namingLabel(naming), systemImage: "character.cursor.ibeam", key: "E",
                             prominent: false, action: onStartNaming)
                    .help(namingHelp(naming))
            }
            actionButton(declineLabel,
                         systemImage: item.isAboutOneFace ? "person.badge.plus" : item.isUnnamedGroup ? "eye.slash" : "xmark",
                         key: "⌫", prominent: false, action: onDecline)
                .help(declineHelp)
            if item.isAboutOneFace {
                actionButton(unmatchedLabel, systemImage: "person.fill.questionmark", key: "U",
                             prominent: false, action: onUnmatched)
                    .help(unmatchedHelp)
            }
            if isActive {
                actionButton(String(localized: "Decide later"), systemImage: "clock.arrow.circlepath", key: "L",
                             prominent: false, action: onLater)
                    .help("Not sure yet: move this question to the end of the queue (L)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func actionButton(_ title: String, systemImage: String, key: String, prominent: Bool,
                              action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            HStack(spacing: isLarge ? 6 : 4) {
                Image(systemName: systemImage)
                    .font(isLarge ? .body.weight(.semibold) : nil)
                Text(title)
                    .font(isLarge ? .body : .caption)
                    .lineLimit(1)
                if isActive { KeyCap(key, size: keyCapSize, dimmed: !hasKeyboard) }
            }
        }
        .controlSize(isLarge ? .large : .small)

        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func alternativeLabel(_ alternative: FaceRecognitionViewModel.FaceReviewItem.Alternative) -> String {
        let name = alternative.jersey.map { "#\($0.number) \(alternative.name)" } ?? alternative.name
        if case .group = alternative.target, case .uncertainFace(_, _, .closerTo) = item.kind {
            return String(localized: "Move to \(name)")
        }
        return name
    }

    private func alternativeHelp(_ alternative: FaceRecognitionViewModel.FaceReviewItem.Alternative) -> String {
        let effect: String = switch alternative.target {
        case .group: String(localized: "Move the face to \(alternative.name).")
        case .knownPerson(let other):
            other.targetGroupID == nil
                ? String(localized: "Name the group \(alternative.name).")
                : String(localized: "\(alternative.name) already has a group here. This merges the groups.")
        case .player: playerEffect(alternative.name)
        case .guest:
            String(localized: "\(alternative.name) is on the guest list and no group is named after them yet.") + " " + playerEffect(alternative.name)
        }
        guard let jersey = alternative.jersey else { return effect }
        return "\(teamSheetSentence(jersey, player: alternative.name)) \(effect)"
    }

    /// What answering with a player's name does, as typing it would.
    private func playerEffect(_ name: String) -> String {
        if let existing = viewModel.groupNamed(name), existing.id != item.groupID {
            return item.isAboutOneFace && naming != .nameGroup
                ? String(localized: "Move the face to \(name).")
                : String(localized: "\(name) already has a group here. This merges the groups.")
        }
        return naming == .nameFace ? String(localized: "Give the face a group of its own named \(name).") : String(localized: "Name the group \(name).")
    }

    private var declineHelp: String {
        switch item.kind {
        case .uncertainFace: String(localized: "Put the face in a new group of its own, to name later. It won't be offered to these people again.")
        case .autoNamed: String(localized: "Remove the name. This person won't be matched to this group again.")
        case .knownPerson: String(localized: "Keep the group unnamed. This person won't be suggested for it again.")
        case .possibleMerge: String(localized: "Keep the groups apart. They won't be suggested together again.")
        case .unnamed: String(localized: "Not someone to name, such as a referee or a passer-by: leave the group out of Person Shown. You can include it again from its card.")
        }
    }

    private var unmatchedHelp: String {
        if case .uncertainFace(_, _, .couldBe) = item.kind {
            return String(localized: "Leave the face unmatched. It won't be suggested for these people again.")
        }
        return String(localized: "Move the face to Unmatched. It won't be put back in this group.")
    }
}

// MARK: - Pieces

/// The queue's name field: the group card's text field, with the same suggestions. Return or a
/// picked suggestion answers; Escape or clicking elsewhere cancels, so a half-typed name never
/// answers a question.
private struct FaceReviewNameField: NSViewRepresentable {
    let viewModel: FaceRecognitionViewModel
    let settingsViewModel: SettingsViewModel?
    /// The group being named, whose own name isn't shown as taken.
    let excludingGroupID: UUID?
    let isLarge: Bool
    var onCommit: (String) -> Void
    /// True for Escape, false for clicking elsewhere.
    var onCancel: (_ byKeyboard: Bool) -> Void

    final class Coordinator {
        /// The field reports once: removing it after Return ends its editing a second time.
        var finished = false
        var onCommit: (String) -> Void = { _ in }
        var onCancel: (Bool) -> Void = { _ in }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> FaceGroupNameTextField {
        let field = FaceGroupNameTextField(frame: .zero)
        field.commitsOnEndEditing = false
        field.placeholderString = String(localized: "Name", comment: "Placeholder: person name field")
        field.controlSize = isLarge ? .regular : .small
        field.font = .systemFont(ofSize: isLarge ? NSFont.systemFontSize + 1 : NSFont.smallSystemFontSize)
        let coordinator = context.coordinator
        coordinator.onCommit = onCommit
        coordinator.onCancel = onCancel
        field.onCommit = { [weak coordinator] name in
            guard let coordinator, !coordinator.finished else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            coordinator.finished = true
            if trimmed.isEmpty { coordinator.onCancel(true) } else { coordinator.onCommit(trimmed) }
        }
        field.onCancel = { [weak coordinator] in
            guard let coordinator, !coordinator.finished else { return }
            coordinator.finished = true
            coordinator.onCancel(NSApp.currentEvent?.type == .keyDown)
        }
        let model = viewModel
        let settings = settingsViewModel
        let excluding = excludingGroupID
        field.observeSuggestionsWithCodes(
            prioritized: {
                model.prioritizedPeopleSlots.map { ($0.person.name, $0.slotBadge, $0.shortcutCodes) }
            },
            dimmed: { model.assignedGroupNamesNormalized(excluding: excluding) },
            other: {
                (settings?.loadPersonShownList() ?? [])
                    + StructuredKeywordService.personShown.allSearchableNames()
                    + KnownPeopleNameSuggestions.shared.currentNames
                    + model.sortedGroups.compactMap(\.name)
            }
        )
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: FaceGroupNameTextField, context: Context) {
        context.coordinator.onCommit = onCommit
        context.coordinator.onCancel = onCancel
    }

    static func dismantleNSView(_ field: FaceGroupNameTextField, coordinator: Coordinator) {
        coordinator.finished = true
        field.stopObservingCandidates()
        field.dismissSuggestions()
    }
}

/// A face crop from the scan's stored thumbnails, or cut from the photo when the stored one
/// can't be read.
private struct FaceReviewThumbnail: View {
    let viewModel: FaceRecognitionViewModel
    let faceID: UUID?
    let size: CGFloat
    @State private var cropFromPhoto: NSImage?

    var body: some View {
        Group {
            if let faceID, let image = viewModel.thumbnailImage(for: faceID) ?? cropFromPhoto {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Color.primary.opacity(0.06)
                    .overlay { Image(systemName: "person.fill").foregroundStyle(.tertiary) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.08)))
        .task(id: faceID) {
            cropFromPhoto = nil
            guard let faceID else { return }
            // Give the stored thumbnail time to load from disk first.
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, viewModel.thumbnailImage(for: faceID) == nil,
                  let face = viewModel.face(byID: faceID),
                  let cg = await NumberCropCache.shared.crop(imageURL: face.imageURL, box: face.faceRect),
                  !Task.isCancelled else { return }
            cropFromPhoto = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }
}

/// The face in question with some room around it, to judge the hairline, ears and shirt too.
/// The tight face crop stands in until the wider one is ready.
private struct FaceFrameThumbnail: View {
    let viewModel: FaceRecognitionViewModel
    let faceID: UUID?
    let size: CGFloat
    @State private var frame: (faceID: UUID, image: NSImage)?

    var body: some View {
        Group {
            if let frame, frame.faceID == faceID {
                Image(nsImage: frame.image).resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.08)))
            } else {
                FaceReviewThumbnail(viewModel: viewModel, faceID: faceID, size: size)
            }
        }
        .task(id: faceID) {
            guard let faceID, let face = viewModel.face(byID: faceID),
                  let cg = await NumberCropCache.shared.faceFrame(imageURL: face.imageURL, faceRect: face.faceRect),
                  !Task.isCancelled else { return }
            frame = (faceID, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        }
    }
}

/// The shirt number as read from the photo, so a misread ("6" for "8") is easy to spot.
private struct JerseyNumberReviewThumbnail: View {
    let hint: FaceRecognitionViewModel.FaceReviewItem.JerseyHint
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text("#\(hint.number)")
                    .font(.system(size: max(10, size * 0.3), weight: .semibold).monospacedDigit())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.06))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.08)))
        .task(id: "\(hint.imageURL.path)|\(hint.box.debugDescription)") {
            image = nil
            guard let cg = await NumberCropCache.shared.crop(imageURL: hint.imageURL, box: hint.box),
                  !Task.isCancelled else { return }
            image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }
}

private struct KnownPersonReviewThumbnail: View {
    let personID: UUID
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Color.primary.opacity(0.06)
                    .overlay { Image(systemName: "person.crop.circle").foregroundStyle(.tertiary) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.08)))
        .task(id: personID) { image = await KnownPeopleService.shared.loadThumbnail(for: personID) }
    }
}

extension View {
    /// Resting the pointer on the view shows the face with its surroundings.
    @ViewBuilder
    func faceContextPreview(_ face: DetectedFace?) -> some View {
        if let face {
            hoverPreview { FaceContextHoverPreview(imageURL: face.imageURL, faceRect: face.faceRect) }
        } else {
            self
        }
    }
}

/// A face with its surroundings, shown while the pointer rests on a face thumbnail, for a quick
/// look at the hairline or shirt.
struct FaceContextHoverPreview: View {
    let imageURL: URL
    let faceRect: CGRect
    @State private var crop: NumberCropCache.FaceContextCrop?
    @State private var image: NSImage?

    private static let maxSize = CGSize(width: 300, height: 380)

    var body: some View {
        Group {
            if let image, let crop {
                let size = Self.fitted(CGSize(width: crop.image.width, height: crop.image.height))
                Image(nsImage: image)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .overlay(alignment: .topLeading) {
                        let box = crop.faceBox
                        Rectangle()
                            .strokeBorder(Color.yellow.opacity(0.8), lineWidth: 1.5)
                            .frame(width: box.width * size.width, height: box.height * size.height)
                            .offset(x: box.minX * size.width, y: box.minY * size.height)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                ProgressView().controlSize(.small).frame(width: 200, height: 260)
            }
        }
        .padding(6)
        .task(id: imageURL) {
            guard let result = await NumberCropCache.shared.faceContext(imageURL: imageURL, faceRect: faceRect)
            else { return }
            crop = result
            image = NSImage(cgImage: result.image, size: NSSize(width: result.image.width, height: result.image.height))
        }
    }

    /// Scaled up or down to fill the preview's bounds.
    private static func fitted(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return maxSize }
        let scale = min(maxSize.width / size.width, maxSize.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}

/// The whole photo, with the face in question boxed and the other faces in it outlined.
struct FacePhotoContext: View {
    let viewModel: FaceRecognitionViewModel
    let face: DetectedFace
    var maxHeight: CGFloat = 380
    /// Shirt numbers to box, with the player each points to. Only those read in this photo show.
    var jerseyMarks: [FaceRecognitionViewModel.FaceReviewItem.JerseyHint] = []
    @State private var image: NSImage?
    @State private var aspect: CGFloat = 1.5

    var body: some View {
        GeometryReader { proxy in
            let size = fitted(in: proxy.size)
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .overlay { boxes(in: size) }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(aspect, contentMode: .fit)
        .frame(maxHeight: maxHeight)
        .task(id: face.id) {
            if let cg = await NumberCropCache.shared.preview(imageURL: face.imageURL) {
                aspect = CGFloat(cg.width) / CGFloat(max(cg.height, 1))
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }

    private func fitted(in container: CGSize) -> CGSize {
        guard container.width > 0, container.height > 0 else { return .zero }
        var width = container.width, height = width / aspect
        if height > container.height { height = container.height; width = height * aspect }
        return CGSize(width: width, height: height)
    }

    /// Face boxes are normalised with the origin at the bottom left (Vision), so y is flipped.
    @ViewBuilder
    private func boxes(in size: CGSize) -> some View {
        let others = viewModel.facesForImage(face.imageURL).filter { $0.id != face.id }
        ForEach(others, id: \.id) { other in
            let rect = other.faceRect
            ZStack(alignment: .topLeading) {
                Rectangle().strokeBorder(Color.black.opacity(0.5), lineWidth: 3)
                Rectangle().strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            .frame(width: max(rect.width * size.width, 8), height: max(rect.height * size.height, 8))
            .overlay(alignment: .top) {
                if let name = other.groupID.flatMap({ viewModel.groupName($0) }) {
                    Text(name)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.65), in: Capsule())
                        .fixedSize()
                        .offset(y: -16)
                }
            }
            .position(x: rect.midX * size.width, y: (1 - rect.midY) * size.height)
        }
        let rect = face.faceRect
        ZStack {
            Rectangle().strokeBorder(Color.black.opacity(0.7), lineWidth: 4)
            Rectangle().strokeBorder(Color.yellow, lineWidth: 2)
        }
        .frame(width: max(rect.width * size.width, 10), height: max(rect.height * size.height, 10))
        .position(x: rect.midX * size.width, y: (1 - rect.midY) * size.height)
        let photoKey = face.photoKey
        let marks = jerseyMarks.filter { $0.imageURL.standardizedFileURL.path == photoKey }
        ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
            let box = mark.box
            ZStack {
                Rectangle().strokeBorder(Color.black.opacity(0.6), lineWidth: 3)
                Rectangle().strokeBorder(Color.orange, lineWidth: 1.5)
            }
            .frame(width: max(box.width * size.width, 8), height: max(box.height * size.height, 8))
            .overlay(alignment: .bottom) {
                Text("#\(mark.number) \(mark.playerName)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Color.orange.opacity(0.9), in: Capsule())
                    .fixedSize()
                    .offset(y: 16)
            }
            .position(x: box.midX * size.width, y: (1 - box.midY) * size.height)
        }
    }
}

/// Shown in a review queue's header while the browser's filters (stars, colour labels, edited,
/// and the rest of the filter menu) limit it to some photos.
struct ReviewQueueFilterBadge: View {
    /// What the filters hide, e.g. "3 questions are about other photos."
    var hiddenDescription: String?

    /// "1 question is about other photos.", "3 questions are about other photos."
    static func questionsAboutOtherPhotos(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 question is about other photos.")
            : String(localized: "\(count) questions are about other photos.")
    }

    var body: some View {
        Image(systemName: "line.3.horizontal.decrease.circle.fill")
            .font(.caption)
            .foregroundStyle(.tint)
            .help(String(localized: "Only photos the browser's filters show are reviewed.") + (hiddenDescription.map { " " + $0 } ?? ""))
            .accessibilityLabel("Filtered by the browser's filters")
    }
}

/// Toggles the wide, side-by-side layout of a review queue.
struct ReviewQueueExpandButton: View {
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            isExpanded.toggle()
        } label: {
            Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help(isExpanded ? "Narrow the queue (X)" : "Widen the queue to show the zoomed crop next to the whole photo (X)")
        .accessibilityLabel(isExpanded ? "Narrow review queue" : "Widen review queue")
    }
}

/// The drag handle on the left edge of a review queue.
struct ReviewQueueResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    @Binding var dragStartWidth: Double?
    @Binding var cursorPushed: Bool
    var onResizingChanged: (Bool) -> Void

    var body: some View {
        let dragging = dragStartWidth != nil
        Rectangle()
            .fill(dragging ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(nsColor: .separatorColor)))
            .frame(width: dragging ? 2 : 1)
            .frame(maxWidth: 10, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside && !cursorPushed {
                    NSCursor.resizeLeftRight.push()
                    cursorPushed = true
                } else if !inside && cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .onDisappear {
                if cursorPushed { NSCursor.pop(); cursorPushed = false }
                if dragStartWidth != nil { dragStartWidth = nil; onResizingChanged(false) }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartWidth == nil {
                            dragStartWidth = width
                            onResizingChanged(true)
                        }
                        let start = dragStartWidth ?? width
                        width = min(range.upperBound, max(range.lowerBound, start - Double(value.translation.width)))
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        onResizingChanged(false)
                    }
            )
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
