import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Pure mission-clip transformations shared by timeline/sidebar context menus and keyboard shortcuts.
enum PlanningMissionActions {
    /// Creates a copy of `mission` with a fresh ID and no linked folders, placed immediately
    /// after the original clip (or at the same time on the next day if appending crosses midnight).
    static func duplicated(
        _ mission: PlannedMission,
        calendar: Calendar = .current
    ) -> PlannedMission {
        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
        let dayStart = calendar.startOfDay(for: mission.startDate)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 3600)

        let newStart: Date
        let newEnd: Date
        if mission.endDate.addingTimeInterval(duration) <= dayEnd {
            newStart = mission.endDate
            newEnd = mission.endDate.addingTimeInterval(duration)
        } else {
            newStart = calendar.date(byAdding: .day, value: 1, to: mission.startDate)
                ?? mission.startDate.addingTimeInterval(24 * 3600)
            newEnd = newStart.addingTimeInterval(duration)
        }

        return PlannedMission(
            title: mission.title,
            startDate: newStart,
            endDate: newEnd,
            colorHex: mission.colorHex,
            metadata: mission.metadata,
            includeGPS: mission.includeGPS,
            prioritizedPeople: mission.prioritizedPeople,
            matchConfiguration: mission.matchConfiguration,
            eventID: mission.eventID,
            shootNotes: mission.shootNotes,
            contacts: mission.contacts,
            linkedFolderPaths: []
        )
    }

    /// Creates a copy of `mission` with a fresh ID and no linked folders, shifted forward or
    /// backward by whole days while preserving its time of day and duration.
    static func copied(
        _ mission: PlannedMission,
        byDays days: Int,
        calendar: Calendar = .current
    ) -> PlannedMission {
        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
        let newStart = calendar.date(byAdding: .day, value: days, to: mission.startDate)
            ?? mission.startDate.addingTimeInterval(TimeInterval(days) * 24 * 3600)
        return PlannedMission(
            title: mission.title,
            startDate: newStart,
            endDate: newStart.addingTimeInterval(duration),
            colorHex: mission.colorHex,
            metadata: mission.metadata,
            includeGPS: mission.includeGPS,
            prioritizedPeople: mission.prioritizedPeople,
            matchConfiguration: mission.matchConfiguration,
            eventID: mission.eventID,
            shootNotes: mission.shootNotes,
            contacts: mission.contacts,
            linkedFolderPaths: []
        )
    }

    /// Creates a copy of `mission` with a fresh ID and no linked folders on `targetDay`,
    /// preserving its start time-of-day and duration.
    static func copied(
        _ mission: PlannedMission,
        toDay targetDay: Date,
        calendar: Calendar = .current
    ) -> PlannedMission {
        let newStart = reanchoredStart(of: mission, toDay: targetDay, calendar: calendar)
        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
        return PlannedMission(
            title: mission.title,
            startDate: newStart,
            endDate: newStart.addingTimeInterval(duration),
            colorHex: mission.colorHex,
            metadata: mission.metadata,
            includeGPS: mission.includeGPS,
            prioritizedPeople: mission.prioritizedPeople,
            matchConfiguration: mission.matchConfiguration,
            eventID: mission.eventID,
            shootNotes: mission.shootNotes,
            contacts: mission.contacts,
            linkedFolderPaths: []
        )
    }

    /// Moves `mission` onto `targetDay` while preserving its start time-of-day and duration.
    static func moved(
        _ mission: PlannedMission,
        toDay targetDay: Date,
        calendar: Calendar = .current
    ) -> PlannedMission {
        let newStart = reanchoredStart(of: mission, toDay: targetDay, calendar: calendar)
        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
        var updated = mission
        updated.startDate = newStart
        updated.endDate = newStart.addingTimeInterval(duration)
        return updated
    }

    /// Shifts a mission forward or backward by whole days while preserving its duration.
    static func shifted(
        _ mission: PlannedMission,
        byDays days: Int,
        calendar: Calendar = .current
    ) -> PlannedMission {
        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
        let shiftedStart = calendar.date(byAdding: .day, value: days, to: mission.startDate)
            ?? mission.startDate.addingTimeInterval(TimeInterval(days) * 24 * 3600)
        var updated = mission
        updated.startDate = shiftedStart
        updated.endDate = shiftedStart.addingTimeInterval(duration)
        return updated
    }

    private static func reanchoredStart(
        of mission: PlannedMission,
        toDay targetDay: Date,
        calendar: Calendar
    ) -> Date {
        let timeComps = calendar.dateComponents([.hour, .minute, .second], from: mission.startDate)
        var dayComps = calendar.dateComponents([.year, .month, .day], from: targetDay)
        dayComps.hour = timeComps.hour
        dayComps.minute = timeComps.minute
        dayComps.second = timeComps.second
        return calendar.date(from: dayComps) ?? calendar.startOfDay(for: targetDay)
    }
}

/// Pure helpers for quick Month/Year dropdown navigation in the Planning mini calendar.
nonisolated enum PlanningCalendarNavigation {
    static func date(
        settingMonth month: Int,
        in displayedMonth: Date,
        calendar: Calendar
    ) -> Date {
        let year = calendar.component(.year, from: displayedMonth)
        return calendar.date(from: DateComponents(year: year, month: month, day: 1))
            ?? displayedMonth
    }

    static func date(
        settingYear year: Int,
        in displayedMonth: Date,
        calendar: Calendar
    ) -> Date {
        let month = calendar.component(.month, from: displayedMonth)
        return calendar.date(from: DateComponents(year: year, month: month, day: 1))
            ?? displayedMonth
    }

    static func yearOptions(
        around displayedMonth: Date,
        referenceDate: Date = Date(),
        calendar: Calendar
    ) -> [Int] {
        let displayedYear = calendar.component(.year, from: displayedMonth)
        let currentYear = calendar.component(.year, from: referenceDate)
        let lower = min(displayedYear, currentYear) - 5
        let upper = max(displayedYear, currentYear) + 10
        return Array(lower...upper)
    }
}

/// Window-scoped key monitor for deleting the selected mission clip with Backspace (`⌫`),
/// Forward Delete (`⌦`), or `⌘⌫`, while never intercepting while a text control is focused.
struct PlanningKeyboardDeleteMonitor: NSViewRepresentable {
    let isEnabled: Bool
    let onDelete: @MainActor (UndoManager?) -> Void

    static func isDeleteEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == 51 || keyCode == 117 else { return false }
        let relevant = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return relevant.isEmpty || relevant == .command
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.isEnabled = isEnabled
        view.onDelete = onDelete
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onDelete = onDelete
    }

    final class MonitorView: NSView {
        var isEnabled = false
        var onDelete: (@MainActor (UndoManager?) -> Void)?
        private nonisolated(unsafe) var monitor: Any?

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                removeMonitor()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let keyCode = event.keyCode
                let modifiers = event.modifierFlags
                guard PlanningKeyboardDeleteMonitor.isDeleteEvent(
                    keyCode: keyCode,
                    modifiers: modifiers
                ) else {
                    return event
                }
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard self.isEnabled,
                          let window = self.window,
                          event.window === window,
                          window.isKeyWindow,
                          window.attachedSheet == nil,
                          NSApp.modalWindow == nil,
                          !self.isHiddenOrHasHiddenAncestor,
                          !(window.firstResponder is NSText),
                          !(window.firstResponder is NSTextField),
                          !(window.firstResponder is NSComboBox),
                          !(window.firstResponder is NSDatePicker),
                          !(window.firstResponder is NSSearchField) else {
                        return false
                    }
                    self.onDelete?(window.undoManager)
                    return true
                }
                return consumed ? nil : event
            }
        }

        private func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

/// Valid day-span options for the Planning timeline (defaulting to 5 days and persisted).
nonisolated enum PlanningDaySpanOption: Int, CaseIterable, Identifiable, Sendable {
    case three = 3
    case five = 5
    case seven = 7

    static let defaultSpan: Self = .five

    var id: Int { rawValue }
    var label: String { String(localized: "\(rawValue) Days") }

    static func load(from store: UserDefaults = AppDefaults.store) -> Int {
        let saved = store.integer(forKey: UserDefaultsKeys.planningVisibleDayCount)
        return Self(rawValue: saved)?.rawValue ?? defaultSpan.rawValue
    }

    static func save(_ dayCount: Int, to store: UserDefaults = AppDefaults.store) {
        let normalized = Self(rawValue: dayCount)?.rawValue ?? defaultSpan.rawValue
        store.set(normalized, forKey: UserDefaultsKeys.planningVisibleDayCount)
    }
}

/// Shared state between `PlanningSidebarView` (in the native NavigationSplitView sidebar)
/// and `PlanningWorkspaceView` (timeline + mission editor in the detail column).
@MainActor
@Observable
final class PlanningWorkspaceState {
    var displayedMonth: Date = Date()
    var windowStartDay: Date = Calendar.current.startOfDay(for: Date())
    var visibleDayCount: Int = PlanningDaySpanOption.load() {
        didSet {
            let normalized = PlanningDaySpanOption(rawValue: visibleDayCount)?.rawValue
                ?? PlanningDaySpanOption.defaultSpan.rawValue
            if visibleDayCount != normalized {
                visibleDayCount = normalized
                return
            }
            PlanningDaySpanOption.save(normalized)
        }
    }
    var selectedMissionID: UUID?
    var snapInterval: PlanningSnapInterval = .fifteenMinutes
    var hoursMode: PlanningTimelineHoursMode = .daytime
    var draggingPreset: QuickMissionPreset?
}

/// Native left-sidebar content for the Planning workspace: mini month calendar,
/// missions in the visible day window, and quick mission presets.
struct PlanningSidebarView: View {
    @Bindable var store: MissionPlanStore
    @Bindable var state: PlanningWorkspaceState
    var activeFolderURL: URL? = nil
    var onOpenFolder: ((URL) -> Void)? = nil
    var onApplyMissionToCurrentFolder: ((PlannedMission) -> Void)? = nil
    var onIngestMission: ((PlannedMission) -> Void)? = nil

    @Environment(\.undoManager) private var undoManager
    @State private var editingPreset: QuickMissionPreset?
    @State private var isCreatingNewPreset = false
    @State private var hoveredPresetID: UUID?
    private let calendar = Calendar.current

    private static let sidebarDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "EEE d"
        return fmt
    }()

    private static let sidebarTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let selectedMission = state.selectedMissionID.flatMap { store.mission(withID: $0) }
            PlanningMiniMonthCalendarView(
                displayedMonth: $state.displayedMonth,
                windowStartDay: $state.windowStartDay,
                visibleDayCount: state.visibleDayCount,
                selectedDay: selectedMission?.startDate,
                selectedMission: selectedMission,
                missionsOnDay: { store.missions(onDay: $0, calendar: calendar) },
                onSelectDay: { day in
                    state.windowStartDay = calendar.startOfDay(for: day)
                    if let first = store.missions(onDay: day, calendar: calendar).first {
                        state.selectedMissionID = first.id
                    }
                },
                onAddMissionOnDay: { day in
                    createMission(onDay: day)
                },
                onCopyDayMissions: { day, delta in
                    copyMissions(onDay: day, byDays: delta)
                },
                onShiftDayMissions: { day, delta in
                    shiftMissions(onDay: day, byDays: delta)
                },
                onDeleteDayMissions: { day in
                    deleteMissions(onDay: day)
                },
                onCopySelectedMissionToDay: { targetDay in
                    guard let selectedMission else { return }
                    let copy = PlanningMissionActions.copied(selectedMission, toDay: targetDay, calendar: calendar)
                    store.upsert(copy)
                    state.selectedMissionID = copy.id
                },
                onMoveSelectedMissionToDay: { targetDay in
                    guard let selectedMission else { return }
                    let moved = PlanningMissionActions.moved(selectedMission, toDay: targetDay, calendar: calendar)
                    store.upsert(moved)
                    state.selectedMissionID = moved.id
                }
            )

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("THIS \(state.visibleDayCount)-DAY WINDOW")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                let windowMissions = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount, calendar: calendar)
                if windowMissions.isEmpty {
                    Text("No missions planned in this window. Drag across a day track or click + Mission to schedule one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 5) {
                            ForEach(windowMissions) { mission in
                                sidebarMissionRow(mission)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Text("QUICK MISSION PRESETS")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        isCreatingNewPreset = true
                        editingPreset = QuickMissionPreset(
                            title: "",
                            colorHex: MissionColorPreset.allCases[store.quickPresets.count % MissionColorPreset.allCases.count].rawValue,
                            durationMinutes: PlannedMission.defaultDurationMinutes
                        )
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .help("Create a new quick mission preset")
                    .accessibilityLabel("Add quick mission preset")

                    Menu {
                        Button("Reset Default Presets") {
                            store.resetQuickPresetsToDefaults()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Preset options")
                }

                if store.quickPresets.isEmpty {
                    Text("No presets yet. Click + to add one, then drag it onto any day.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    ScrollView(.vertical) {
                        VStack(spacing: 5) {
                            ForEach(store.quickPresets) { preset in
                                quickPresetRow(preset)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }
            }
        }
        .padding(12)
        .frame(minWidth: 180, maxHeight: .infinity, alignment: .top)
        .sheet(item: $editingPreset) { preset in
            QuickMissionPresetEditorSheet(
                preset: preset,
                isNew: isCreatingNewPreset,
                onSave: { updated in
                    store.upsertQuickPreset(updated)
                    editingPreset = nil
                },
                onDelete: isCreatingNewPreset ? nil : {
                    store.deleteQuickPreset(id: preset.id)
                    editingPreset = nil
                },
                onCancel: {
                    editingPreset = nil
                }
            )
        }
    }

    private func sidebarMissionRow(_ mission: PlannedMission) -> some View {
        let isSelected = mission.id == state.selectedMissionID
        return Button {
            NSApp.keyWindow?.makeFirstResponder(nil)
            state.selectedMissionID = mission.id
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(missionHex: mission.colorHex))
                        .frame(width: 8, height: 8)
                    Text(mission.displayTitle)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if mission.isIngested {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }
                Text(sidebarSubtitle(for: mission))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.16) : Color(nsColor: .windowBackgroundColor).opacity(0.6),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            missionContextMenuItems(for: mission)
        }
    }

    @ViewBuilder
    private func missionContextMenuItems(for mission: PlannedMission) -> some View {
        if let onIngestMission {
            Button {
                onIngestMission(mission)
            } label: {
                Label("Ingest This Shoot…", systemImage: "square.and.arrow.down")
            }

            Divider()
        }

        Button {
            let copy = PlanningMissionActions.duplicated(mission, calendar: calendar)
            store.upsert(copy)
            state.selectedMissionID = copy.id
        } label: {
            Label("Duplicate", systemImage: "doc.on.doc")
        }

        Button {
            let copy = PlanningMissionActions.copied(mission, byDays: 1, calendar: calendar)
            store.upsert(copy)
            state.selectedMissionID = copy.id
        } label: {
            Label("Copy to Next Day", systemImage: "plus.square.on.square")
        }

        Button {
            let copy = PlanningMissionActions.copied(mission, byDays: -1, calendar: calendar)
            store.upsert(copy)
            state.selectedMissionID = copy.id
        } label: {
            Label("Copy to Previous Day", systemImage: "plus.square.on.square")
        }

        Divider()

        Button {
            let shifted = PlanningMissionActions.shifted(mission, byDays: -1, calendar: calendar)
            store.upsert(shifted)
        } label: {
            Label("Move to Previous Day", systemImage: "chevron.left")
        }

        Button {
            let shifted = PlanningMissionActions.shifted(mission, byDays: 1, calendar: calendar)
            store.upsert(shifted)
        } label: {
            Label("Move to Next Day", systemImage: "chevron.right")
        }

        Menu {
            ForEach(MissionColorPreset.allCases) { preset in
                Button {
                    var updated = mission
                    updated.colorHex = preset.rawValue
                    store.upsert(updated)
                } label: {
                    Label(
                        preset.displayName,
                        systemImage: mission.colorHex == preset.rawValue ? "checkmark.circle.fill" : "circle.fill"
                    )
                }
            }
        } label: {
            Label("Color", systemImage: "paintpalette")
        }

        if activeFolderURL != nil, let onApplyMissionToCurrentFolder {
            Button {
                onApplyMissionToCurrentFolder(mission)
            } label: {
                Label("Link to Open Folder", systemImage: "link")
            }
        }

        if let folderPath = mission.linkedFolderPaths.last, let onOpenFolder {
            Button {
                let resolved = MissionPlanStore.resolveLinkedFolder(
                    path: folderPath,
                    bookmarkData: mission.linkedFolderBookmarks?[folderPath]
                )
                onOpenFolder(resolved.url)
            } label: {
                Label("Open Linked Folder", systemImage: "folder")
            }
        }

        Divider()

        Button(role: .destructive) {
            deleteMission(id: mission.id)
        } label: {
            Label("Delete Mission", systemImage: "trash")
        }
    }

    private func createMission(onDay day: Date) {
        let dayStart = calendar.startOfDay(for: day)
        let start = calendar.date(byAdding: .hour, value: 12, to: dayStart)
            ?? dayStart.addingTimeInterval(12 * 3600)
        let end = start.addingTimeInterval(TimeInterval(PlannedMission.defaultDurationMinutes * 60))
        let colors = MissionColorPreset.allCases
        let color = colors[store.missions.count % colors.count]
        let created = PlannedMission(
            title: String(localized: "New Mission"),
            startDate: start,
            endDate: end,
            colorHex: color.rawValue
        )
        store.upsert(created)
        state.windowStartDay = dayStart
        state.selectedMissionID = created.id
    }

    private func copyMissions(onDay day: Date, byDays delta: Int) {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        guard !dayMissions.isEmpty else { return }
        var lastCopiedID: UUID?
        for mission in dayMissions {
            let copy = PlanningMissionActions.copied(mission, byDays: delta, calendar: calendar)
            store.upsert(copy)
            lastCopiedID = copy.id
        }
        if let lastCopiedID {
            state.selectedMissionID = lastCopiedID
        }
    }

    private func shiftMissions(onDay day: Date, byDays delta: Int) {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        guard !dayMissions.isEmpty else { return }
        for mission in dayMissions {
            let shifted = PlanningMissionActions.shifted(mission, byDays: delta, calendar: calendar)
            store.upsert(shifted)
        }
    }

    private func deleteMissions(onDay day: Date) {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        guard !dayMissions.isEmpty else { return }
        for mission in dayMissions {
            store.delete(id: mission.id)
        }
        if let selected = state.selectedMissionID,
           dayMissions.contains(where: { $0.id == selected }) {
            state.selectedMissionID = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount).first?.id
                ?? store.missions.first?.id
        }
        let actionName = dayMissions.count == 1 ? String(localized: "Delete Mission") : String(localized: "Delete Missions")
        registerMissionRestoreUndo(
            missions: dayMissions,
            store: store,
            state: state,
            undoManager: undoManager,
            actionName: actionName
        )
    }

    private func deleteMission(id: UUID) {
        guard let deleted = store.mission(withID: id) else { return }
        store.delete(id: id)
        if state.selectedMissionID == id {
            state.selectedMissionID = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount).first?.id
                ?? store.missions.first?.id
        }
        registerMissionRestoreUndo(
            missions: [deleted],
            store: store,
            state: state,
            undoManager: undoManager,
            actionName: String(localized: "Delete Mission")
        )
    }

    private func schedulePreset(_ preset: QuickMissionPreset, onDay day: Date, startMinute: Int = 12 * 60) {
        let dayStart = calendar.startOfDay(for: day)
        let clampedStart = min(max(0, startMinute), 24 * 60 - 15)
        let start = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: clampedStart,
            calendar: calendar
        )
        let end = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: min(24 * 60, clampedStart + preset.clampedDurationMinutes),
            calendar: calendar
        )
        let created = preset.makeMission(startDate: start, endDate: end)
        store.upsert(created)
        state.selectedMissionID = created.id
    }

    private func quickPresetRow(_ preset: QuickMissionPreset) -> some View {
        HStack(spacing: 6) {
            Button {
                schedulePreset(preset, onDay: state.windowStartDay)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(missionHex: preset.colorHex))
                        .frame(width: 7, height: 7)
                    Text(preset.title)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(preset.formattedDuration)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                isCreatingNewPreset = false
                editingPreset = preset
            } label: {
                Image(systemName: "pencil")
                    .font(.caption2)
                    .foregroundStyle(hoveredPresetID == preset.id ? .primary : .secondary)
            }
            .buttonStyle(.borderless)
            .opacity(hoveredPresetID == preset.id ? 1 : 0.45)
            .help("Edit preset")
            .accessibilityLabel("Edit \(preset.title) preset")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .foregroundStyle(Color.primary.opacity(0.14))
        )
        .onHover { isHovering in
            hoveredPresetID = isHovering ? preset.id : (hoveredPresetID == preset.id ? nil : hoveredPresetID)
        }
        .onDrag {
            state.draggingPreset = preset
            let provider = NSItemProvider()
            let data = Data(preset.dragPayload.utf8)
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.photoAgentMissionPreset.identifier,
                visibility: .ownProcess
            ) { completion in
                completion(data, nil)
                return nil
            }
            return provider
        }
        .help("Click to add on first visible day, or drag onto any day track in the timeline")
        .contextMenu {
            Button {
                schedulePreset(preset, onDay: state.windowStartDay)
            } label: {
                Label("Schedule on First Visible Day", systemImage: "calendar.badge.plus")
            }

            Button {
                isCreatingNewPreset = false
                editingPreset = preset
            } label: {
                Label("Edit Preset…", systemImage: "pencil")
            }

            Button {
                var copy = preset
                copy.id = UUID()
                copy.title = String(localized: "\(preset.title) Copy", comment: "Name of a duplicated quick mission preset")
                store.upsertQuickPreset(copy)
            } label: {
                Label("Duplicate Preset", systemImage: "doc.on.doc")
            }

            Divider()

            Button(role: .destructive) {
                store.deleteQuickPreset(id: preset.id)
            } label: {
                Label("Delete Preset", systemImage: "trash")
            }
        }
    }

    private func sidebarSubtitle(for mission: PlannedMission) -> String {
        var text = "\(Self.sidebarDayFormatter.string(from: mission.startDate)) · \(Self.sidebarTimeFormatter.string(from: mission.startDate))–\(Self.sidebarTimeFormatter.string(from: mission.endDate))"
        if let venue = mission.metadata.sublocation?.trimmingCharacters(in: .whitespacesAndNewlines), !venue.isEmpty {
            text += " · \(venue)"
        }
        return text
    }
}

/// Personal shoot & metadata planning workspace detail pane:
/// 7-day NLE timeline above an inline Mission Editor (paired with `PlanningSidebarView`
/// in the main `NavigationSplitView` sidebar).
struct PlanningWorkspaceView: View {
    @Bindable var store: MissionPlanStore
    @Bindable var state: PlanningWorkspaceState
    let templates: [MetadataTemplate]
    let settingsViewModel: SettingsViewModel
    let activeFolderURL: URL?
    let onOpenFolder: (URL) -> Void
    let onApplyMissionToCurrentFolder: (PlannedMission) -> Void
    var onIngestMission: ((PlannedMission) -> Void)? = nil

    @Environment(\.undoManager) private var undoManager
    /// Optional user-chosen cap on the day-tracks viewport when dragging the split divider UP
    /// to give the metadata editor even more room. `nil` fits tightly to the visible days with
    /// zero empty gap below them.
    @State private var userMaxTracksViewportHeight: CGFloat?
    private let calendar = Calendar.current

    private static let timelineChromeReserve: CGFloat = 96
    private static let minInspectorHeight: CGFloat = 240

    var body: some View {
        GeometryReader { geo in
            let naturalTracksHeight = PlanningTimelineView.totalTracksHeight(
                store: store,
                windowStartDay: state.windowStartDay,
                visibleDayCount: state.visibleDayCount,
                calendar: calendar
            )
            let maxAvailableTracksHeight = max(
                PlanningTimelineView.defaultBaseTrackHeight,
                geo.size.height - Self.minInspectorHeight - Self.timelineChromeReserve
            )
            let maxFitHeight = min(naturalTracksHeight, maxAvailableTracksHeight)
            let currentViewportHeight = min(
                maxFitHeight,
                max(
                    PlanningTimelineView.defaultBaseTrackHeight,
                    userMaxTracksViewportHeight ?? maxFitHeight
                )
            )

            VStack(spacing: 0) {
                PlanningTimelineView(
                    store: store,
                    windowStartDay: $state.windowStartDay,
                    visibleDayCount: $state.visibleDayCount,
                    selectedMissionID: $state.selectedMissionID,
                    snapInterval: $state.snapInterval,
                    hoursMode: $state.hoursMode,
                    draggingPreset: $state.draggingPreset,
                    activeFolderURL: activeFolderURL,
                    maxTracksViewportHeight: currentViewportHeight,
                    onCreateMission: createMission(onDay:startMinute:endMinute:),
                    onDropPreset: createMissionFromPreset(_:onDay:startMinute:),
                    onDuplicateMission: duplicateMission(id:),
                    onCopyMissionDay: copyMission(id:byDays:),
                    onShiftMissionDay: shiftMission(id:byDays:),
                    onCopyDayMissions: copyDayMissions(onDay:byDays:),
                    onShiftDayMissions: shiftDayMissions(onDay:byDays:),
                    onChangeMissionColor: changeMissionColor(id:colorHex:),
                    onOpenFolder: onOpenFolder,
                    onApplyMissionToCurrentFolder: onApplyMissionToCurrentFolder,
                    onIngestMission: onIngestMission,
                    onDeleteMission: { id in
                        deleteMission(id: id, using: undoManager)
                    }
                )

                PlanningTimelineSplitDivider(
                    currentHeight: currentViewportHeight,
                    minHeight: PlanningTimelineView.defaultBaseTrackHeight,
                    maxHeight: maxFitHeight,
                    onChangeHeight: { proposed in
                        if proposed >= maxFitHeight - 2 {
                            userMaxTracksViewportHeight = nil
                        } else {
                            userMaxTracksViewportHeight = proposed
                        }
                    },
                    onReset: {
                        userMaxTracksViewportHeight = nil
                    }
                )

                lowerInspectorPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            PlanningKeyboardDeleteMonitor(
                isEnabled: state.selectedMissionID != nil,
                onDelete: { windowUndoManager in
                    guard let missionID = state.selectedMissionID else { return }
                    deleteMission(id: missionID, using: windowUndoManager ?? undoManager)
                }
            )
        )
        .task {
            await store.loadIfNeeded()
            if state.selectedMissionID == nil {
                state.selectedMissionID = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount).first?.id
                    ?? store.missions.first?.id
            }
        }
    }

    // MARK: - Lower Inline Inspector

    @ViewBuilder
    private var lowerInspectorPane: some View {
        if let missionID = state.selectedMissionID,
           let binding = missionBinding(for: missionID) {
            MissionEditorPanelView(
                mission: binding,
                store: store,
                templates: templates,
                settingsViewModel: settingsViewModel,
                activeFolderURL: activeFolderURL,
                onOpenFolder: onOpenFolder,
                onApplyToCurrentFolder: onApplyMissionToCurrentFolder,
                onDelete: {
                    deleteMission(id: missionID, using: undoManager)
                }
            )
        } else {
            ContentUnavailableView {
                Label("No Mission Selected", systemImage: "calendar.badge.plus")
            } description: {
                Text("Select a mission clip on the timeline above, or drag across a day track to plan a new shoot and pre-program its metadata.")
            } actions: {
                Button("Plan a Mission") {
                    createMission(
                        onDay: state.windowStartDay,
                        startMinute: 12 * 60,
                        endMinute: 12 * 60 + PlannedMission.defaultDurationMinutes
                    )
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Helpers

    private func createMissionFromPreset(_ preset: QuickMissionPreset, onDay day: Date, startMinute: Int) {
        let dayStart = calendar.startOfDay(for: day)
        let clampedStart = min(max(0, startMinute), 24 * 60 - 15)
        let startDate = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: clampedStart,
            calendar: calendar
        )
        let endDate = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: min(24 * 60, clampedStart + preset.clampedDurationMinutes),
            calendar: calendar
        )
        let created = preset.makeMission(startDate: startDate, endDate: endDate)
        store.upsert(created)
        state.selectedMissionID = created.id
    }

    private func duplicateMission(id: UUID) {
        guard let original = store.mission(withID: id) else { return }
        let copy = PlanningMissionActions.duplicated(original, calendar: calendar)
        store.upsert(copy)
        state.selectedMissionID = copy.id
    }

    private func copyMission(id: UUID, byDays delta: Int) {
        guard let original = store.mission(withID: id) else { return }
        let copy = PlanningMissionActions.copied(original, byDays: delta, calendar: calendar)
        store.upsert(copy)
        state.selectedMissionID = copy.id
    }

    private func shiftMission(id: UUID, byDays delta: Int) {
        guard let original = store.mission(withID: id) else { return }
        let shifted = PlanningMissionActions.shifted(original, byDays: delta, calendar: calendar)
        store.upsert(shifted)
        state.selectedMissionID = shifted.id
    }

    private func copyDayMissions(onDay day: Date, byDays delta: Int) {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        guard !dayMissions.isEmpty else { return }
        var lastCopiedID: UUID?
        for mission in dayMissions {
            let copy = PlanningMissionActions.copied(mission, byDays: delta, calendar: calendar)
            store.upsert(copy)
            lastCopiedID = copy.id
        }
        if let lastCopiedID {
            state.selectedMissionID = lastCopiedID
        }
    }

    private func shiftDayMissions(onDay day: Date, byDays delta: Int) {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        guard !dayMissions.isEmpty else { return }
        for mission in dayMissions {
            let shifted = PlanningMissionActions.shifted(mission, byDays: delta, calendar: calendar)
            store.upsert(shifted)
        }
    }

    private func changeMissionColor(id: UUID, colorHex: String) {
        guard var mission = store.mission(withID: id) else { return }
        mission.colorHex = colorHex
        store.upsert(mission)
    }

    private func deleteMission(id: UUID, using targetUndoManager: UndoManager?) {
        guard let deleted = store.mission(withID: id) else { return }
        store.delete(id: id)
        if state.selectedMissionID == id {
            state.selectedMissionID = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount).first?.id
                ?? store.missions.first?.id
        }
        registerMissionRestoreUndo(
            missions: [deleted],
            store: store,
            state: state,
            undoManager: targetUndoManager,
            actionName: String(localized: "Delete Mission")
        )
    }

    private func missionBinding(for id: UUID) -> Binding<PlannedMission>? {
        guard let existing = store.mission(withID: id) else { return nil }
        return Binding(
            get: { store.mission(withID: id) ?? existing },
            set: { updated in
                guard updated.id == id, store.mission(withID: id) != nil else { return }
                store.upsert(updated)
            }
        )
    }

    private func createMission(onDay day: Date, startMinute: Int, endMinute: Int) {
        let dayStart = calendar.startOfDay(for: day)
        let startDate = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: startMinute,
            calendar: calendar
        )
        let endMinutes = max(startMinute + 30, endMinute)
        let endDate = MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: endMinutes,
            calendar: calendar
        )
        let colors = MissionColorPreset.allCases
        let color = colors[store.missions.count % colors.count]
        let created = PlannedMission(
            title: String(localized: "New Mission"),
            startDate: startDate,
            endDate: endDate,
            colorHex: color.rawValue
        )
        store.upsert(created)
        state.selectedMissionID = created.id
    }
}

// MARK: - Gap-Free Timeline / Metadata Editor Split Divider

@MainActor
private func registerMissionRestoreUndo(
    missions: [PlannedMission],
    store storeRef: MissionPlanStore,
    state stateRef: PlanningWorkspaceState,
    undoManager targetUndoManager: UndoManager?,
    actionName: String
) {
    targetUndoManager?.registerUndo(withTarget: storeRef) { [weak targetUndoManager] target in
        for mission in missions {
            target.upsert(mission, syncLinkedFolders: false, touchUpdatedAt: false)
        }
        if let first = missions.first {
            stateRef.selectedMissionID = first.id
        }
        // Register the inverse delete so Redo (⇧⌘Z) works after Undo.
        targetUndoManager?.registerUndo(withTarget: target) { redoTarget in
            for mission in missions {
                redoTarget.delete(id: mission.id)
            }
            if let selectedID = stateRef.selectedMissionID,
               missions.contains(where: { $0.id == selectedID }) {
                stateRef.selectedMissionID = redoTarget.missions(
                    inDayRange: stateRef.windowStartDay,
                    dayCount: stateRef.visibleDayCount
                ).first?.id ?? redoTarget.missions.first?.id
            }
            registerMissionRestoreUndo(
                missions: missions,
                store: redoTarget,
                state: stateRef,
                undoManager: targetUndoManager,
                actionName: actionName
            )
        }
        targetUndoManager?.setActionName(actionName)
    }
    targetUndoManager?.setActionName(actionName)
}

private struct PlanningTimelineSplitDivider: View {
    let currentHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let onChangeHeight: (CGFloat) -> Void
    let onReset: () -> Void

    @GestureState private var isDragging = false
    @State private var isHovering = false
    @State private var dragStartHeight: CGFloat?
    @State private var cursorPushed = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isDragging ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 7)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            syncCursor()
        }
        .onChange(of: isDragging) { _, dragging in
            if !dragging {
                dragStartHeight = nil
            }
            syncCursor()
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    let baseHeight = dragStartHeight ?? currentHeight
                    if dragStartHeight == nil {
                        dragStartHeight = baseHeight
                    }
                    let proposed = min(max(minHeight, baseHeight + value.translation.height), maxHeight)
                    onChangeHeight(proposed)
                }
                .onEnded { _ in
                    dragStartHeight = nil
                }
        )
        .onTapGesture(count: 2) {
            onReset()
        }
        .help("Drag up to shrink the day planner; double-click to fit visible days")
    }

    private func syncCursor() {
        let shouldPush = isHovering || isDragging
        if shouldPush && !cursorPushed {
            NSCursor.resizeUpDown.push()
            cursorPushed = true
        } else if !shouldPush && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

// MARK: - Mini Month Calendar (FTP Sync-style dots for planned days)

private struct PlanningMiniMonthCalendarView: View {
    @Binding var displayedMonth: Date
    @Binding var windowStartDay: Date
    let visibleDayCount: Int
    let selectedDay: Date?
    let selectedMission: PlannedMission?
    let missionsOnDay: (Date) -> [PlannedMission]
    let onSelectDay: (Date) -> Void
    let onAddMissionOnDay: (Date) -> Void
    let onCopyDayMissions: (Date, Int) -> Void
    let onShiftDayMissions: (Date, Int) -> Void
    let onDeleteDayMissions: (Date) -> Void
    let onCopySelectedMissionToDay: (Date) -> Void
    let onMoveSelectedMissionToDay: (Date) -> Void

    private static let mondayCalendar: Calendar = {
        var cal = Calendar.current
        cal.firstWeekday = 2 // Monday-first, matching Aagedal FTP Sync
        return cal
    }()

    private static let contextDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "EEE d MMM"
        return fmt
    }()

    private var calendar: Calendar { Self.mondayCalendar }

    private var weekdayHeaders: [String] {
        // Monday-first single-letter headers in the user's language.
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        guard symbols.count == 7 else { return ["M", "T", "W", "T", "F", "S", "S"] }
        return Array(symbols[1...]) + Array(symbols[..<1])
    }

    @State private var isHoveringPrevMonth = false
    @State private var isHoveringNextMonth = false
    @State private var isHoveringMonth = false
    @State private var isHoveringYear = false

    private var displayedMonthNumber: Int {
        calendar.component(.month, from: displayedMonth)
    }

    private var displayedYear: Int {
        calendar.component(.year, from: displayedMonth)
    }

    private var displayedMonthName: String {
        let symbols = calendar.monthSymbols
        let index = max(0, min(symbols.count - 1, displayedMonthNumber - 1))
        return symbols[index]
    }

    private var yearOptions: [Int] {
        PlanningCalendarNavigation.yearOptions(around: displayedMonth, calendar: calendar)
    }

    private var monthGridDays: [Date?] {
        guard let monthInterval = calendar.dateInterval(of: .month, for: displayedMonth),
              let dayRange = calendar.range(of: .day, in: .month, for: displayedMonth) else {
            return []
        }
        let firstWeekday = calendar.component(.weekday, from: monthInterval.start)
        // Monday-first offset (Mon=0 ... Sun=6)
        let leadingBlanks = (firstWeekday - 2 + 7) % 7
        var cells: [Date?] = Array(repeating: nil, count: leadingBlanks)
        for dayOffset in 0..<dayRange.count {
            cells.append(calendar.date(byAdding: .day, value: dayOffset, to: monthInterval.start))
        }
        return cells
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    if let prev = calendar.date(byAdding: .month, value: -1, to: displayedMonth) {
                        displayedMonth = prev
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isHoveringPrevMonth ? Color.primary : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            Color.primary.opacity(isHoveringPrevMonth ? 0.12 : 0.05),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    Color.primary.opacity(isHoveringPrevMonth ? 0.24 : 0.10),
                                    lineWidth: 0.75
                                )
                        )
                }
                .buttonStyle(.plain)
                .onHover { isHoveringPrevMonth = $0 }
                .help("Previous month")
                .accessibilityLabel("Previous month")

                Spacer(minLength: 2)

                HStack(spacing: 4) {
                    Menu {
                        ForEach(1...12, id: \.self) { month in
                            Button {
                                displayedMonth = PlanningCalendarNavigation.date(
                                    settingMonth: month,
                                    in: displayedMonth,
                                    calendar: calendar
                                )
                            } label: {
                                if month == displayedMonthNumber {
                                    Label(calendar.monthSymbols[month - 1], systemImage: "checkmark")
                                } else {
                                    Text(calendar.monthSymbols[month - 1])
                                }
                            }
                        }
                    } label: {
                        Text(displayedMonthName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(isHoveringMonth ? 0.12 : 0.05),
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(
                                        Color.primary.opacity(isHoveringMonth ? 0.24 : 0.10),
                                        lineWidth: 0.75
                                    )
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { isHoveringMonth = $0 }
                    .help("Choose month")
                    .accessibilityLabel("Choose month, currently \(displayedMonthName)")

                    Menu {
                        ForEach(yearOptions, id: \.self) { year in
                            Button {
                                displayedMonth = PlanningCalendarNavigation.date(
                                    settingYear: year,
                                    in: displayedMonth,
                                    calendar: calendar
                                )
                            } label: {
                                if year == displayedYear {
                                    Label(String(year), systemImage: "checkmark")
                                } else {
                                    Text(String(year))
                                }
                            }
                        }
                    } label: {
                        Text(String(displayedYear))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(isHoveringYear ? 0.12 : 0.05),
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(
                                        Color.primary.opacity(isHoveringYear ? 0.24 : 0.10),
                                        lineWidth: 0.75
                                    )
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { isHoveringYear = $0 }
                    .help("Choose year")
                    .accessibilityLabel("Choose year, currently \(displayedYear)")
                }

                Spacer(minLength: 2)

                Button {
                    if let next = calendar.date(byAdding: .month, value: 1, to: displayedMonth) {
                        displayedMonth = next
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isHoveringNextMonth ? Color.primary : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            Color.primary.opacity(isHoveringNextMonth ? 0.12 : 0.05),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    Color.primary.opacity(isHoveringNextMonth ? 0.24 : 0.10),
                                    lineWidth: 0.75
                                )
                        )
                }
                .buttonStyle(.plain)
                .onHover { isHoveringNextMonth = $0 }
                .help("Next month")
                .accessibilityLabel("Next month")
            }

            let windowStart = calendar.startOfDay(for: windowStartDay)
            let windowEnd = calendar.date(byAdding: .day, value: visibleDayCount, to: windowStart)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 3) {
                ForEach(Array(weekdayHeaders.enumerated()), id: \.offset) { _, label in
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }

                ForEach(Array(monthGridDays.enumerated()), id: \.offset) { _, maybeDate in
                    if let date = maybeDate {
                        dayCell(for: date, windowStart: windowStart, windowEnd: windowEnd)
                    } else {
                        Color.clear.frame(height: 24)
                    }
                }
            }

            HStack {
                HStack(spacing: 4) {
                    Circle().fill(Color.cyan).frame(width: 5, height: 5)
                    Text("Planned")
                }
                Spacer()
                Text("Today")
                    .padding(.horizontal, 4)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor.opacity(0.6), lineWidth: 1))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func dayCell(for date: Date, windowStart: Date, windowEnd: Date?) -> some View {
        let isToday = calendar.isDateInToday(date)
        let isSelected = selectedDay.map { calendar.isDate($0, inSameDayAs: date) } ?? false
        let inWindow: Bool = {
            guard let windowEnd else { return false }
            let dayStart = calendar.startOfDay(for: date)
            return dayStart >= windowStart && dayStart < windowEnd
        }()
        let dayMissions = missionsOnDay(date)
        let hasMission = !dayMissions.isEmpty
        let dayLabel = Self.contextDayFormatter.string(from: date)

        return Button {
            onSelectDay(date)
        } label: {
            ZStack(alignment: .bottom) {
                Text("\(calendar.component(.day, from: date))")
                    .font(.caption.monospacedDigit().weight(isSelected || isToday ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .background(
                        isSelected
                            ? Color.accentColor
                            : (inWindow ? Color.accentColor.opacity(0.14) : Color.clear),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
                    .overlay {
                        if isToday && !isSelected {
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.accentColor, lineWidth: 1)
                        }
                    }

                if hasMission {
                    Circle()
                        .fill(isSelected ? Color.white : Color.cyan)
                        .frame(width: 4, height: 4)
                        .padding(.bottom, 2)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onSelectDay(date)
            } label: {
                Label("Jump to \(dayLabel)", systemImage: "calendar")
            }

            Button {
                onAddMissionOnDay(date)
            } label: {
                Label("Add Mission on \(dayLabel)", systemImage: "plus")
            }

            if let selectedMission,
               !calendar.isDate(selectedMission.startDate, inSameDayAs: date) {
                Divider()

                Button {
                    onCopySelectedMissionToDay(date)
                } label: {
                    Label("Copy “\(selectedMission.displayTitle)” to \(dayLabel)", systemImage: "plus.square.on.square")
                }

                Button {
                    onMoveSelectedMissionToDay(date)
                } label: {
                    Label("Move “\(selectedMission.displayTitle)” to \(dayLabel)", systemImage: "arrow.right")
                }
            }

            if hasMission {
                let missionCount = dayMissions.count
                Divider()

                Button {
                    onCopyDayMissions(date, 1)
                } label: {
                    if dayMissions.count == 1 {
                        Label("Copy Mission to Next Day", systemImage: "plus.square.on.square")
                    } else {
                        Label("Copy \(missionCount) Missions to Next Day", systemImage: "plus.square.on.square")
                    }
                }

                Button {
                    onCopyDayMissions(date, -1)
                } label: {
                    if dayMissions.count == 1 {
                        Label("Copy Mission to Previous Day", systemImage: "plus.square.on.square")
                    } else {
                        Label("Copy \(missionCount) Missions to Previous Day", systemImage: "plus.square.on.square")
                    }
                }

                Button {
                    onShiftDayMissions(date, 1)
                } label: {
                    if dayMissions.count == 1 {
                        Label("Move Mission to Next Day", systemImage: "chevron.right")
                    } else {
                        Label("Move \(missionCount) Missions to Next Day", systemImage: "chevron.right")
                    }
                }

                Button {
                    onShiftDayMissions(date, -1)
                } label: {
                    if dayMissions.count == 1 {
                        Label("Move Mission to Previous Day", systemImage: "chevron.left")
                    } else {
                        Label("Move \(missionCount) Missions to Previous Day", systemImage: "chevron.left")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    onDeleteDayMissions(date)
                } label: {
                    if dayMissions.count == 1 {
                        Label("Delete Mission on \(dayLabel)", systemImage: "trash")
                    } else {
                        Label("Delete \(missionCount) Missions on \(dayLabel)", systemImage: "trash")
                    }
                }
            }
        }
    }
}

// MARK: - Quick Mission Preset Editor Sheet

private struct QuickMissionPresetEditorSheet: View {
    let originalID: UUID
    let isNew: Bool
    let onSave: (QuickMissionPreset) -> Void
    let onDelete: (() -> Void)?
    let onCancel: () -> Void

    @State private var title: String
    @State private var colorHex: String
    @State private var durationMinutes: Int
    @State private var keywordsText: String
    @State private var matchModeSelection: MatchModeOption
    @State private var defaultEvent: String
    @State private var defaultCity: String
    @State private var defaultSublocation: String
    @State private var shootNotes: String

    private enum MatchModeOption: String, CaseIterable, Identifiable {
        case none = "None"
        case team = "Team Match"
        case event = "Event / Startlist"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .none: String(localized: "None", comment: "Quick mission preset: no match or event setup")
            case .team: String(localized: "Team Match")
            case .event: String(localized: "Event / Startlist")
            }
        }

        var matchMode: MatchMode? {
            switch self {
            case .none: return nil
            case .team: return .team
            case .event: return .event
            }
        }

        init(_ mode: MatchMode?) {
            switch mode {
            case .team: self = .team
            case .event: self = .event
            case nil: self = .none
            }
        }
    }

    private static let durationOptions: [Int] = [30, 45, 60, 90, 120, 150, 180, 240, 300, 360, 480]

    init(
        preset: QuickMissionPreset,
        isNew: Bool,
        onSave: @escaping (QuickMissionPreset) -> Void,
        onDelete: (() -> Void)?,
        onCancel: @escaping () -> Void
    ) {
        self.originalID = preset.id
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel
        _title = State(initialValue: isNew ? "" : preset.title)
        _colorHex = State(initialValue: preset.colorHex)
        _durationMinutes = State(initialValue: preset.clampedDurationMinutes)
        _keywordsText = State(initialValue: preset.keywords.joined(separator: ", "))
        _matchModeSelection = State(initialValue: MatchModeOption(preset.matchMode))
        _defaultEvent = State(initialValue: preset.defaultEvent ?? "")
        _defaultCity = State(initialValue: preset.defaultCity ?? "")
        _defaultSublocation = State(initialValue: preset.defaultSublocation ?? "")
        _shootNotes = State(initialValue: preset.shootNotes)
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Quick Mission Preset" : "Edit Quick Mission Preset")
                .font(.headline)

            Form {
                TextField("Title", text: $title, prompt: Text("e.g. Sports Match, Press Briefing"))

                HStack(spacing: 8) {
                    Text("Color")
                    Spacer()
                    ForEach(MissionColorPreset.allCases) { preset in
                        Button {
                            colorHex = preset.rawValue
                        } label: {
                            Circle()
                                .fill(Color(missionHex: preset.rawValue))
                                .frame(width: 18, height: 18)
                                .overlay {
                                    if colorHex == preset.rawValue {
                                        Circle()
                                            .strokeBorder(.white, lineWidth: 2)
                                            .padding(1)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help(preset.displayName)
                    }
                }

                Picker("Default duration", selection: $durationMinutes) {
                    ForEach(Self.durationOptions, id: \.self) { mins in
                        Text(formatDuration(mins)).tag(mins)
                    }
                    if !Self.durationOptions.contains(durationMinutes) {
                        Text(formatDuration(durationMinutes)).tag(durationMinutes)
                    }
                }

                TextField("Keywords", text: $keywordsText, prompt: Text("Comma-separated, e.g. sports, football"))

                Picker("Match / Event setup", selection: $matchModeSelection) {
                    ForEach(MatchModeOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }

                Section("Optional Defaults") {
                    TextField("Event", text: $defaultEvent, prompt: Text("e.g. Eliteserien"))
                    TextField("City", text: $defaultCity, prompt: Text("e.g. Oslo"))
                    TextField("Venue / Sublocation", text: $defaultSublocation, prompt: Text("e.g. Ullevaal Stadion"))
                    TextField("Shoot notes", text: $shootNotes, prompt: Text("Optional default notes"), axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .formStyle(.grouped)

            HStack {
                if let onDelete {
                    Button("Delete", role: .destructive, action: onDelete)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Preset" : "Save") {
                    let parsedKeywords = keywordsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let saved = QuickMissionPreset(
                        id: originalID,
                        title: title,
                        colorHex: colorHex,
                        durationMinutes: durationMinutes,
                        keywords: parsedKeywords,
                        matchMode: matchModeSelection.matchMode,
                        defaultEvent: defaultEvent,
                        defaultCity: defaultCity,
                        defaultSublocation: defaultSublocation,
                        shootNotes: shootNotes
                    )
                    onSave(saved)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private func formatDuration(_ minutes: Int) -> String {
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 && m > 0 { return String(localized: "\(h)h \(m)m", comment: "Duration: hours and minutes") }
        if h > 0 { return h == 1 ? String(localized: "1 hour") : String(localized: "\(h) hours") }
        return String(localized: "\(m) min", comment: "Duration in minutes")
    }
}
