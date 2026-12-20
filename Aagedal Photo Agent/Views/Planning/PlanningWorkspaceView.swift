import SwiftUI

/// Shared state between `PlanningSidebarView` (in the native NavigationSplitView sidebar)
/// and `PlanningWorkspaceView` (timeline + mission editor in the detail column).
@MainActor
@Observable
final class PlanningWorkspaceState {
    var displayedMonth: Date = Date()
    var windowStartDay: Date = Calendar.current.startOfDay(for: Date())
    var visibleDayCount: Int = 7
    var selectedMissionID: UUID?
    var snapInterval: PlanningSnapInterval = .fifteenMinutes
    var hoursMode: PlanningTimelineHoursMode = .daytime
}

/// Native left-sidebar content for the Planning workspace: mini month calendar,
/// missions in the visible day window, and quick mission presets.
struct PlanningSidebarView: View {
    @Bindable var store: MissionPlanStore
    @Bindable var state: PlanningWorkspaceState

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
            PlanningMiniMonthCalendarView(
                displayedMonth: $state.displayedMonth,
                windowStartDay: $state.windowStartDay,
                visibleDayCount: state.visibleDayCount,
                selectedDay: state.selectedMissionID.flatMap { store.mission(withID: $0)?.startDate },
                hasMissionsOnDay: { store.hasMissions(onDay: $0, calendar: calendar) },
                onSelectDay: { day in
                    state.windowStartDay = calendar.startOfDay(for: day)
                    if let first = store.missions(onDay: day, calendar: calendar).first {
                        state.selectedMissionID = first.id
                    }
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
                Text("QUICK MISSION PRESETS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                quickPresetButton(title: "Sports Match", color: .blue, mode: .team, keywords: ["sports"])
                quickPresetButton(title: "Press Briefing", color: .teal, mode: nil, keywords: ["news", "press"])
                quickPresetButton(title: "Editorial Portrait", color: .purple, mode: nil, keywords: ["portrait", "editorial"])
            }
        }
        .padding(12)
        .frame(minWidth: 180, maxHeight: .infinity, alignment: .top)
    }

    private func sidebarMissionRow(_ mission: PlannedMission) -> some View {
        let isSelected = mission.id == state.selectedMissionID
        return Button {
            state.selectedMissionID = mission.id
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(missionHex: mission.colorHex))
                        .frame(width: 8, height: 8)
                    Text(mission.title.isEmpty ? "Untitled Mission" : mission.title)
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
    }

    private func quickPresetButton(
        title: String,
        color: MissionColorPreset,
        mode: MatchMode?,
        keywords: [String]
    ) -> some View {
        Button {
            let day = calendar.startOfDay(for: state.windowStartDay)
            let start = day.addingTimeInterval(12 * 3600)
            let end = day.addingTimeInterval(15 * 3600)
            var meta = IPTCMetadata()
            meta.keywords = keywords
            let created = PlannedMission(
                title: title,
                startDate: start,
                endDate: end,
                colorHex: color.rawValue,
                metadata: meta,
                matchConfiguration: mode.map { MissionMatchConfiguration(mode: $0) }
            )
            store.upsert(created)
            state.selectedMissionID = created.id
        } label: {
            HStack {
                Circle()
                    .fill(Color(missionHex: color.rawValue))
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.caption)
                Spacer()
                Image(systemName: "plus")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .foregroundStyle(Color.primary.opacity(0.14))
            )
        }
        .buttonStyle(.plain)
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
    let activeFolderURL: URL?
    let onOpenFolder: (URL) -> Void
    let onApplyMissionToCurrentFolder: (PlannedMission) -> Void

    private let calendar = Calendar.current

    var body: some View {
        VSplitView {
            PlanningTimelineView(
                store: store,
                windowStartDay: $state.windowStartDay,
                visibleDayCount: $state.visibleDayCount,
                selectedMissionID: $state.selectedMissionID,
                snapInterval: $state.snapInterval,
                hoursMode: $state.hoursMode,
                onCreateMission: createMission(onDay:startMinute:endMinute:)
            )
            .frame(minHeight: 240, idealHeight: 420)

            lowerInspectorPane
                .frame(minHeight: 240, idealHeight: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                templates: templates,
                activeFolderURL: activeFolderURL,
                onOpenFolder: onOpenFolder,
                onApplyToCurrentFolder: onApplyMissionToCurrentFolder,
                onDelete: {
                    store.delete(id: missionID)
                    state.selectedMissionID = store.missions(inDayRange: state.windowStartDay, dayCount: state.visibleDayCount).first?.id
                        ?? store.missions.first?.id
                }
            )
        } else {
            ContentUnavailableView {
                Label("No Mission Selected", systemImage: "calendar.badge.plus")
            } description: {
                Text("Select a mission clip on the timeline above, or drag across a day track to plan a new shoot and pre-program its metadata.")
            } actions: {
                Button("Plan a Mission") {
                    createMission(onDay: state.windowStartDay, startMinute: 12 * 60, endMinute: 15 * 60)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Helpers

    private func missionBinding(for id: UUID) -> Binding<PlannedMission>? {
        guard store.mission(withID: id) != nil else { return nil }
        return Binding(
            get: { store.mission(withID: id) ?? PlannedMission(startDate: Date(), endDate: Date().addingTimeInterval(3600)) },
            set: { updated in store.upsert(updated) }
        )
    }

    private func createMission(onDay day: Date, startMinute: Int, endMinute: Int) {
        let dayStart = calendar.startOfDay(for: day)
        let startDate = dayStart.addingTimeInterval(TimeInterval(startMinute * 60))
        let endDate = dayStart.addingTimeInterval(TimeInterval(max(startMinute + 30, endMinute) * 60))
        let colors = MissionColorPreset.allCases
        let color = colors[store.missions.count % colors.count]
        let created = PlannedMission(
            title: "New Mission",
            startDate: startDate,
            endDate: endDate,
            colorHex: color.rawValue
        )
        store.upsert(created)
        state.selectedMissionID = created.id
    }
}

// MARK: - Mini Month Calendar (FTP Sync-style dots for planned days)

private struct PlanningMiniMonthCalendarView: View {
    @Binding var displayedMonth: Date
    @Binding var windowStartDay: Date
    let visibleDayCount: Int
    let selectedDay: Date?
    let hasMissionsOnDay: (Date) -> Bool
    let onSelectDay: (Date) -> Void

    private static let mondayCalendar: Calendar = {
        var cal = Calendar.current
        cal.firstWeekday = 2 // Monday-first, matching Aagedal FTP Sync
        return cal
    }()

    private static let monthTitleFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMMM yyyy"
        return fmt
    }()

    private var calendar: Calendar { Self.mondayCalendar }

    private let weekdayHeaders = ["M", "T", "W", "T", "F", "S", "S"]

    private var monthTitle: String {
        Self.monthTitleFormatter.string(from: displayedMonth)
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
            HStack {
                Button {
                    if let prev = calendar.date(byAdding: .month, value: -1, to: displayedMonth) {
                        displayedMonth = prev
                    }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Spacer()

                Text(monthTitle)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Button {
                    if let next = calendar.date(byAdding: .month, value: 1, to: displayedMonth) {
                        displayedMonth = next
                    }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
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
        let hasMission = hasMissionsOnDay(date)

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
    }
}
