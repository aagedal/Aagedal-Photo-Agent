import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Color Hex Helper

extension Color {
    init(missionHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        switch cleaned.count {
        case 6:
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        default:
            r = 0.145; g = 0.388; b = 0.922
        }
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - Timeline Snap & Day Range Configuration

enum PlanningSnapInterval: Int, CaseIterable, Identifiable {
    case fifteenMinutes = 15
    case thirtyMinutes = 30
    case sixtyMinutes = 60

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fifteenMinutes: return String(localized: "15 min")
        case .thirtyMinutes: return String(localized: "30 min")
        case .sixtyMinutes: return String(localized: "1 hr")
        }
    }
}

enum PlanningTimelineHoursMode: String, CaseIterable, Identifiable {
    case daytime = "06:00–24:00"
    case fullDay = "00:00–24:00"

    var id: String { rawValue }

    var startMinute: Int {
        switch self {
        case .daytime: return 6 * 60
        case .fullDay: return 0
        }
    }

    var endMinute: Int { 24 * 60 }
    var totalMinutes: Int { endMinute - startMinute }

    var rulerHours: [Int] {
        switch self {
        case .daytime: return [6, 9, 12, 15, 18, 21]
        case .fullDay: return [0, 3, 6, 9, 12, 15, 18, 21]
        }
    }
}

// MARK: - Overlap Stacking Layout Helper

nonisolated struct PlacedMissionClip: Identifiable, Sendable {
    var id: UUID { mission.id }
    let mission: PlannedMission
    let subLaneIndex: Int
    let startMinuteInDay: Int
    let endMinuteInDay: Int
}

/// A shared boundary between two adjacent (flush) or colliding/overlapping clips on the same day,
/// allowing a single NLE rolling-edit drag to move the left clip's out-point and right clip's in-point together.
nonisolated struct MissionClipSeam: Identifiable, Equatable, Sendable {
    let leftClipID: UUID
    let rightClipID: UUID
    let leftStartMinute: Int
    let leftEndMinute: Int
    let rightStartMinute: Int
    let rightEndMinute: Int
    let isOverlapping: Bool

    var id: String { "\(leftClipID.uuidString)-\(rightClipID.uuidString)" }

    /// The anchor minute where the sliding indicator sits (exact cut when flush, overlap midpoint when colliding).
    var indicatorMinute: Int {
        isOverlapping ? (leftEndMinute + rightStartMinute) / 2 : leftEndMinute
    }

    /// Valid range for a rolling edit that keeps both clips at least `minDuration` minutes long.
    func rollingBounds(minDuration: Int = 15) -> ClosedRange<Int>? {
        let lower = leftStartMinute + minDuration
        let upper = rightEndMinute - minDuration
        guard lower <= upper else { return nil }
        return lower...upper
    }
}

/// Magnetic edge snapper: makes accidental overlap harder by sticking to neighboring clip
/// edges within a magnetic threshold, while still allowing intentional overlap when dragging further.
nonisolated enum MissionClipSnapper {
    static func magneticThreshold(snapMinutes: Int) -> Int {
        max(20, snapMinutes)
    }

    static func snapMove(
        rawStart: Int,
        duration: Int,
        otherClips: [PlacedMissionClip],
        snapMinutes: Int,
        minMinute: Int,
        maxMinute: Int
    ) -> (start: Int, snappedGuideMinute: Int?) {
        let step = max(1, snapMinutes)
        let quantized = Int((Double(rawStart) / Double(step)).rounded()) * step
        let clampedBase = min(max(minMinute, quantized), max(minMinute, maxMinute - duration))
        let threshold = magneticThreshold(snapMinutes: step)

        var bestStart = clampedBase
        var bestDistance = threshold + 1
        var bestGuide: Int?

        for other in otherClips {
            // Snap moving clip's start flush to neighbor's end
            let startCandidate = other.endMinuteInDay
            let startDist = abs(rawStart - startCandidate)
            if startDist <= threshold, startDist < bestDistance,
               startCandidate >= minMinute, startCandidate + duration <= maxMinute {
                bestDistance = startDist
                bestStart = startCandidate
                bestGuide = startCandidate
            }

            // Snap moving clip's end flush to neighbor's start
            let endCandidateStart = other.startMinuteInDay - duration
            let endDist = abs((rawStart + duration) - other.startMinuteInDay)
            if endDist <= threshold, endDist < bestDistance,
               endCandidateStart >= minMinute, endCandidateStart + duration <= maxMinute {
                bestDistance = endDist
                bestStart = endCandidateStart
                bestGuide = other.startMinuteInDay
            }
        }

        return (bestStart, bestGuide)
    }

    static func snapEdge(
        rawMinute: Int,
        otherClips: [PlacedMissionClip],
        snapMinutes: Int,
        minBound: Int,
        maxBound: Int
    ) -> (minute: Int, snappedGuideMinute: Int?) {
        let step = max(1, snapMinutes)
        let quantized = Int((Double(rawMinute) / Double(step)).rounded()) * step
        let clampedBase = min(max(minBound, quantized), maxBound)
        let threshold = magneticThreshold(snapMinutes: step)

        var bestMinute = clampedBase
        var bestDistance = threshold + 1
        var bestGuide: Int?

        for other in otherClips {
            for target in [other.startMinuteInDay, other.endMinuteInDay] {
                let dist = abs(rawMinute - target)
                if dist <= threshold, dist < bestDistance, target >= minBound, target <= maxBound {
                    bestDistance = dist
                    bestMinute = target
                    bestGuide = target
                }
            }
        }

        return (bestMinute, bestGuide)
    }
}

nonisolated enum MissionTrackLayouter {
    /// Converts a timestamp on `dayStart` into wall-clock minutes `[0, 1440]`, avoiding ±60m
    /// drift on DST spring-forward/fall-back days where elapsed seconds differ from wall time.
    static func wallClockMinute(
        for date: Date,
        onDayStart dayStart: Date,
        dayEnd: Date,
        calendar: Calendar = .current
    ) -> Int {
        if date <= dayStart { return 0 }
        if date >= dayEnd { return 24 * 60 }
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let minutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return min(max(0, minutes), 24 * 60)
    }

    /// Resolves a wall-clock minute offset `[0, 1440]` on `dayStart` without shifting by ±1h
    /// across DST transitions.
    static func wallClockDate(
        onDayStart dayStart: Date,
        minuteOffset: Int,
        calendar: Calendar = .current
    ) -> Date {
        let clamped = min(max(0, minuteOffset), 24 * 60)
        if clamped == 24 * 60 {
            return calendar.date(byAdding: .day, value: 1, to: dayStart)
                ?? dayStart.addingTimeInterval(24 * 60 * 60)
        }
        if clamped == 0 {
            return dayStart
        }
        let hour = clamped / 60
        let minute = clamped % 60
        if let exact = calendar.date(
            bySettingHour: hour,
            minute: minute,
            second: 0,
            of: dayStart,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first
        ) {
            return exact
        }
        return calendar.date(byAdding: .minute, value: clamped, to: dayStart)
            ?? dayStart.addingTimeInterval(TimeInterval(clamped * 60))
    }

    /// Places clips on a given day into non-overlapping horizontal sub-lanes.
    static func layout(
        missions: [PlannedMission],
        onDay day: Date,
        calendar: Calendar = .current
    ) -> (clips: [PlacedMissionClip], laneCount: Int) {
        let dayStart = calendar.startOfDay(for: day)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return ([], 1)
        }

        let sorted = missions.sorted { lhs, rhs in
            if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
            return lhs.endDate < rhs.endDate
        }

        var laneEndMinutes: [Int] = []
        var placed: [PlacedMissionClip] = []

        for mission in sorted {
            let clampedStart = max(mission.startDate, dayStart)
            let clampedEnd = min(mission.endDate, dayEnd)
            let startMin = wallClockMinute(
                for: clampedStart,
                onDayStart: dayStart,
                dayEnd: dayEnd,
                calendar: calendar
            )
            let rawEndMin = wallClockMinute(
                for: clampedEnd,
                onDayStart: dayStart,
                dayEnd: dayEnd,
                calendar: calendar
            )
            let endMin = min(24 * 60, max(startMin + 15, rawEndMin))

            var assignedLane: Int?
            for (idx, laneEnd) in laneEndMinutes.enumerated() where laneEnd <= startMin {
                assignedLane = idx
                laneEndMinutes[idx] = endMin
                break
            }
            if assignedLane == nil {
                assignedLane = laneEndMinutes.count
                laneEndMinutes.append(endMin)
            }
            placed.append(PlacedMissionClip(
                mission: mission,
                subLaneIndex: assignedLane ?? 0,
                startMinuteInDay: startMin,
                endMinuteInDay: endMin
            ))
        }

        return (placed, max(1, laneEndMinutes.count))
    }

    /// Finds flush or colliding clip pairs on a day so a rolling-edit slider can adjust
    /// the left clip's out-point and right clip's in-point simultaneously, even when a
    /// shorter contained clip sorts between the two touching clips.
    static func seams(in clips: [PlacedMissionClip]) -> [MissionClipSeam] {
        guard clips.count >= 2 else { return [] }
        let ordered = clips.sorted {
            if $0.startMinuteInDay != $1.startMinuteInDay { return $0.startMinuteInDay < $1.startMinuteInDay }
            return $0.endMinuteInDay < $1.endMinuteInDay
        }
        var result: [MissionClipSeam] = []
        for leftIdx in 0..<(ordered.count - 1) {
            let left = ordered[leftIdx]
            for rightIdx in (leftIdx + 1)..<ordered.count {
                let right = ordered[rightIdx]
                // Ordered by startMinuteInDay: once right starts strictly past left's end,
                // no later clip can be flush or colliding with left.
                if right.startMinuteInDay > left.endMinuteInDay { break }
                let isFlush = left.endMinuteInDay == right.startMinuteInDay
                let isColliding = left.endMinuteInDay > right.startMinuteInDay
                    && left.startMinuteInDay < right.startMinuteInDay
                    && left.endMinuteInDay < right.endMinuteInDay
                if isFlush || isColliding {
                    let seam = MissionClipSeam(
                        leftClipID: left.mission.id,
                        rightClipID: right.mission.id,
                        leftStartMinute: left.startMinuteInDay,
                        leftEndMinute: left.endMinuteInDay,
                        rightStartMinute: right.startMinuteInDay,
                        rightEndMinute: right.endMinuteInDay,
                        isOverlapping: isColliding
                    )
                    if seam.rollingBounds() != nil {
                        result.append(seam)
                    }
                }
            }
        }
        return result
    }
}

/// State machine for dragging out a new mission clip on a Planning day track.
///
/// Holding Space mid-drag switches from adjusting duration to moving the clip in time
/// while preserving its current duration, so a mistimed start point can be corrected
/// before releasing the mouse button.
nonisolated struct MissionClipDragCreationSession: Equatable, Sendable {
    struct SpaceMoveOrigin: Equatable, Sendable {
        let startMinute: Int
        let durationMinutes: Int
        let cursorMinute: Double
        /// True when dragging right-to-left (`anchorMinute > currentMinute`) when Space was pressed.
        let anchorIsEnd: Bool
    }

    let day: Date
    private(set) var anchorMinute: Int
    private(set) var currentMinute: Int
    private(set) var initialAnchorGuideMinute: Int?
    private(set) var lastRawCursorMinute: Double
    private(set) var spaceMoveOrigin: SpaceMoveOrigin?
    private(set) var hasRepositionedWithSpace: Bool

    var startMinute: Int { min(anchorMinute, currentMinute) }
    var endMinute: Int { max(anchorMinute, currentMinute) }
    var durationMinutes: Int { max(0, endMinute - startMinute) }
    var isSpaceRepositioning: Bool { spaceMoveOrigin != nil }

    static func isSpaceRepositionKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard keyCode == 49 else { return false }
        let relevant = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function, .shift])
        return relevant.isEmpty
    }

    /// Whether a Space keyDown arriving after a drag ends should be swallowed as a buffered
    /// or held-repeat reposition key. Never swallows modified Space chords (e.g. Cmd+Space)
    /// or Space typed after focus moves into a text editor.
    static func shouldSuppressPostDragSpaceKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isRepeat: Bool,
        isSpaceKeyHeld: Bool,
        inGraceWindow: Bool,
        isEditingText: Bool
    ) -> Bool {
        guard !isEditingText,
              isSpaceRepositionKeyDown(keyCode: keyCode, modifiers: modifiers) else {
            return false
        }
        return (isSpaceKeyHeld && isRepeat) || inGraceWindow
    }

    static func begin(
        day: Date,
        rawAnchorMinute: Double,
        rawCurrentMinute: Double,
        otherClips: [PlacedMissionClip],
        snapMinutes: Int,
        minMinute: Int,
        maxMinute: Int
    ) -> (session: Self, snapGuideMinute: Int?) {
        let anchorSnap = MissionClipSnapper.snapEdge(
            rawMinute: Int(rawAnchorMinute.rounded()),
            otherClips: otherClips,
            snapMinutes: snapMinutes,
            minBound: minMinute,
            maxBound: maxMinute
        )
        var session = Self(
            day: day,
            anchorMinute: anchorSnap.minute,
            currentMinute: anchorSnap.minute,
            initialAnchorGuideMinute: anchorSnap.snappedGuideMinute,
            lastRawCursorMinute: rawCurrentMinute,
            spaceMoveOrigin: nil,
            hasRepositionedWithSpace: false
        )
        let guide = session.update(
            rawCurrentMinute: rawCurrentMinute,
            otherClips: otherClips,
            snapMinutes: snapMinutes,
            minMinute: minMinute,
            maxMinute: maxMinute
        )
        return (session, guide)
    }

    mutating func beginSpaceMove() {
        guard spaceMoveOrigin == nil else { return }
        let duration = max(1, durationMinutes)
        spaceMoveOrigin = SpaceMoveOrigin(
            startMinute: startMinute,
            durationMinutes: duration,
            cursorMinute: lastRawCursorMinute,
            anchorIsEnd: anchorMinute > currentMinute
        )
        hasRepositionedWithSpace = true
        initialAnchorGuideMinute = nil
    }

    mutating func endSpaceMove() {
        spaceMoveOrigin = nil
    }

    mutating func update(
        rawCurrentMinute: Double,
        otherClips: [PlacedMissionClip],
        snapMinutes: Int,
        minMinute: Int,
        maxMinute: Int
    ) -> Int? {
        lastRawCursorMinute = rawCurrentMinute
        if let origin = spaceMoveOrigin {
            let deltaMinutes = Int((rawCurrentMinute - origin.cursorMinute).rounded())
            let rawStart = origin.startMinute + deltaMinutes
            let snapped = MissionClipSnapper.snapMove(
                rawStart: rawStart,
                duration: origin.durationMinutes,
                otherClips: otherClips,
                snapMinutes: snapMinutes,
                minMinute: minMinute,
                maxMinute: maxMinute
            )
            let newStart = snapped.start
            let newEnd = min(maxMinute, newStart + origin.durationMinutes)
            if origin.anchorIsEnd {
                anchorMinute = newEnd
                currentMinute = newStart
            } else {
                anchorMinute = newStart
                currentMinute = newEnd
            }
            return snapped.snappedGuideMinute
        }

        let step = max(15, snapMinutes)
        let currentSnap = MissionClipSnapper.snapEdge(
            rawMinute: Int(rawCurrentMinute.rounded()),
            otherClips: otherClips,
            snapMinutes: snapMinutes,
            minBound: minMinute,
            maxBound: maxMinute
        )
        var endEdge = currentSnap.minute
        if endEdge == anchorMinute {
            let prefersForward: Bool
            if rawCurrentMinute != Double(anchorMinute) {
                prefersForward = rawCurrentMinute > Double(anchorMinute)
            } else {
                prefersForward = currentMinute >= anchorMinute
            }
            if prefersForward {
                let forwardEnd = min(maxMinute, anchorMinute + step)
                endEdge = forwardEnd > anchorMinute ? forwardEnd : max(minMinute, anchorMinute - step)
            } else {
                let backwardEnd = max(minMinute, anchorMinute - step)
                endEdge = backwardEnd < anchorMinute ? backwardEnd : min(maxMinute, anchorMinute + step)
            }
        }
        currentMinute = endEdge
        return currentSnap.snappedGuideMinute ?? (hasRepositionedWithSpace ? nil : initialAnchorGuideMinute)
    }

    func resolvedCommitRange(snapMinutes: Int, minMinute: Int, maxMinute: Int) -> (startMinute: Int, endMinute: Int) {
        let step = max(15, snapMinutes)
        let startMin = min(max(minMinute, startMinute), maxMinute - step)
        let endMin = min(maxMinute, max(startMin + step, endMinute))
        return (startMin, endMin)
    }
}

// MARK: - Planning Timeline View

struct PlanningTimelineView: View {
    @Bindable var store: MissionPlanStore
    @Binding var windowStartDay: Date
    @Binding var visibleDayCount: Int
    @Binding var selectedMissionID: UUID?
    @Binding var snapInterval: PlanningSnapInterval
    @Binding var hoursMode: PlanningTimelineHoursMode
    @Binding var draggingPreset: QuickMissionPreset?
    var activeFolderURL: URL? = nil
    /// Maximum vertical height for the day-tracks scroll viewport. The viewport automatically
    /// shrinks to the exact height of the visible days so no empty gap ever appears below them.
    var maxTracksViewportHeight: CGFloat? = nil

    let onCreateMission: (Date, Int, Int) -> Void
    var onDropPreset: (QuickMissionPreset, Date, Int) -> Void = { _, _, _ in }
    var onDuplicateMission: (UUID) -> Void = { _ in }
    var onCopyMissionDay: (UUID, Int) -> Void = { _, _ in }
    var onShiftMissionDay: (UUID, Int) -> Void = { _, _ in }
    var onCopyDayMissions: (Date, Int) -> Void = { _, _ in }
    var onShiftDayMissions: (Date, Int) -> Void = { _, _ in }
    var onChangeMissionColor: (UUID, String) -> Void = { _, _ in }
    var onOpenFolder: (URL) -> Void = { _ in }
    var onApplyMissionToCurrentFolder: (PlannedMission) -> Void = { _ in }
    var onIngestMission: ((PlannedMission) -> Void)? = nil
    var onDeleteMission: (UUID) -> Void = { _ in }

    private struct PendingPresetDrop {
        let day: Date
        let preset: QuickMissionPreset
        let startMinute: Int
        let endMinute: Int
    }

    private struct ActiveRollingEdit {
        let leftClipID: UUID
        let rightClipID: UUID
        let boundaryMinute: Int
    }

    @State private var activeSnapGuide: (day: Date, minute: Int)?
    @State private var pendingCreation: MissionClipDragCreationSession?
    @State private var pendingPresetDrop: PendingPresetDrop?
    @State private var activeRollingEdit: ActiveRollingEdit?
    @State private var eventWindow = WorkspaceEventWindowReference()
    @State private var spaceKeyMonitor = LocalEventMonitorBox()
    @State private var isSpaceKeyHeldForCreation = false
    @State private var suppressBufferedSpaceEventsUntil: Date?
    @State private var spaceMoveCursorPushed = false

    static let defaultBaseTrackHeight: CGFloat = 56
    private let calendar = Calendar.current
    private let dayColumnWidth: CGFloat = 92
    private let baseTrackHeight: CGFloat = PlanningTimelineView.defaultBaseTrackHeight

    private var visibleDays: [Date] {
        let start = calendar.startOfDay(for: windowStartDay)
        return (0..<visibleDayCount).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    @MainActor
    static func totalTracksHeight(
        store: MissionPlanStore,
        windowStartDay: Date,
        visibleDayCount: Int,
        baseTrackHeight: CGFloat = defaultBaseTrackHeight,
        calendar: Calendar = .current
    ) -> CGFloat {
        let start = calendar.startOfDay(for: windowStartDay)
        let days = (0..<visibleDayCount).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        guard !days.isEmpty else { return baseTrackHeight }
        let rowsHeight = days.reduce(CGFloat(0)) { sum, day in
            let dayMissions = store.missions(onDay: day, calendar: calendar)
            let laneCount = MissionTrackLayouter.layout(
                missions: dayMissions,
                onDay: day,
                calendar: calendar
            ).laneCount
            return sum + CGFloat(laneCount) * baseTrackHeight
        }
        return rowsHeight + CGFloat(max(0, days.count - 1))
    }

    private var totalDayTracksHeight: CGFloat {
        Self.totalTracksHeight(
            store: store,
            windowStartDay: windowStartDay,
            visibleDayCount: visibleDayCount,
            baseTrackHeight: baseTrackHeight,
            calendar: calendar
        )
    }

    private static let dayHeaderFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("EEEd")
        return fmt
    }()

    private static let rangeEndFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("EEEdMMMyyyy")
        return fmt
    }()

    private var dateRangeTitle: String {
        guard let first = visibleDays.first, let last = visibleDays.last else { return "" }
        return "\(Self.dayHeaderFormatter.string(from: first)) – \(Self.rangeEndFormatter.string(from: last))"
    }

    var body: some View {
        let _ = {
            spaceKeyMonitor.handler = { [self] event in
                handleSpaceKeyEvent(event)
            }
        }()
        let naturalTracksHeight = totalDayTracksHeight
        let viewportHeight = maxTracksViewportHeight.map {
            min(naturalTracksHeight, max(baseTrackHeight, $0))
        } ?? naturalTracksHeight

        VStack(spacing: 0) {
            controlsBar
            Divider()
            rulerRow
            Divider()

            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visibleDays.enumerated()), id: \.element) { idx, day in
                        dayTrackRow(for: day)
                        if idx < visibleDays.count - 1 {
                            Divider()
                        }
                    }
                }
            }
            .frame(height: viewportHeight)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.25))

            Divider()
            footerHintBar
        }
        .background(WorkspaceEventWindowReader(reference: eventWindow))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let owner = eventWindow.window,
                  let resigned = notification.object as? NSWindow, resigned === owner else { return }
            resetSpaceRepositionState()
        }
        .onAppear {
            installSpaceKeyMonitor()
        }
        .onDisappear {
            removeSpaceKeyMonitor()
            draggingPreset = nil
            pendingCreation = nil
            pendingPresetDrop = nil
            activeSnapGuide = nil
            syncSpaceMoveCursor()
        }
    }

    // MARK: - Header Controls

    private var controlsBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    shiftWindow(byDays: -1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Previous day")

                Text(dateRangeTitle)
                    .font(.headline)
                    .frame(minWidth: 190, alignment: .center)

                Button {
                    shiftWindow(byDays: 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Next day")

                Button("Today") {
                    windowStartDay = calendar.startOfDay(for: Date())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Spacer()

            Picker("Span", selection: $visibleDayCount) {
                ForEach(PlanningDaySpanOption.allCases) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 86)
            .help("Number of days visible in the planner")

            Picker("Hours", selection: $hoursMode) {
                ForEach(PlanningTimelineHoursMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 112)

            Picker("Snap", selection: $snapInterval) {
                ForEach(PlanningSnapInterval.allCases) { interval in
                    Text("Snap \(interval.label)").tag(interval)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 112)

            Button {
                let targetDay = selectedMissionID
                    .flatMap { store.mission(withID: $0)?.startDate }
                    .map { calendar.startOfDay(for: $0) }
                    ?? calendar.startOfDay(for: windowStartDay)
                onCreateMission(targetDay, 12 * 60, 12 * 60 + PlannedMission.defaultDurationMinutes)
            } label: {
                Label("Mission", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Time Ruler

    private var rulerRow: some View {
        HStack(spacing: 0) {
            Text("Day")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: dayColumnWidth, alignment: .leading)
                .padding(.leading, 10)

            Divider()

            GeometryReader { geo in
                let hours = hoursMode.rulerHours
                let colWidth = geo.size.width / CGFloat(max(1, hours.count))
                ZStack(alignment: .leading) {
                    ForEach(Array(hours.enumerated()), id: \.offset) { idx, hour in
                        HStack(spacing: 0) {
                            if idx > 0 {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.08))
                                    .frame(width: 1)
                            }
                            Text(String(format: "%02d:00", hour))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                            Spacer(minLength: 0)
                        }
                        .frame(width: colWidth, alignment: .leading)
                        .offset(x: CGFloat(idx) * colWidth)
                    }
                }
            }
            .frame(height: 24)
        }
        .frame(height: 24)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    // MARK: - Day Track Row

    private func dayTrackRow(for day: Date) -> some View {
        let dayMissions = store.missions(onDay: day, calendar: calendar)
        let laidOut = MissionTrackLayouter.layout(missions: dayMissions, onDay: day, calendar: calendar)
        let isToday = calendar.isDateInToday(day)
        let trackHeight = CGFloat(laidOut.laneCount) * baseTrackHeight

        return HStack(spacing: 0) {
            // Day label column
            VStack(alignment: .leading, spacing: 2) {
                Text(dayLabel(day))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if isToday {
                    Text("Today")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text(dayMissions.isEmpty ? String(localized: "Open") : String(localized: "\(dayMissions.count) planned"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: dayColumnWidth - 10, alignment: .leading)
            .padding(.leading, 10)
            .frame(maxHeight: .infinity)
            .background(isToday ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor).opacity(0.45))
            .contentShape(Rectangle())
            .contextMenu {
                dayContextMenuItems(for: day, dayMissions: dayMissions)
            }

            Divider()

            // Interactive timeline lane
            GeometryReader { geo in
                let laneWidth = max(1, geo.size.width)
                ZStack(alignment: .topLeading) {
                    // Hourly grid lines
                    gridBackground(width: laneWidth, height: trackHeight)

                    // Drag horizontally or double-click empty lane space to create a mission.
                    // Single clicks never create clips (calibrated to Aagedal FTP Sync).
                    // Hold Space mid-drag to move the clip in time instead of adjusting duration.
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .local)
                                .onChanged { value in
                                    let horizontalDistance = abs(value.translation.width)
                                    let verticalDistance = abs(value.translation.height)
                                    let rawCurrent = rawMinuteDouble(forX: value.location.x, laneWidth: laneWidth)

                                    if var draft = pendingCreation {
                                        guard calendar.isDate(draft.day, inSameDayAs: day) else { return }
                                        let spacePressed = isSpaceRepositionCurrentlyPressed()
                                        if spacePressed && !draft.isSpaceRepositioning {
                                            draft.beginSpaceMove()
                                            isSpaceKeyHeldForCreation = true
                                        } else if !spacePressed && draft.isSpaceRepositioning {
                                            draft.endSpaceMove()
                                            isSpaceKeyHeldForCreation = false
                                        }

                                        if !draft.hasRepositionedWithSpace, horizontalDistance < 6 {
                                            pendingCreation = nil
                                            if activeSnapGuide?.day == day {
                                                activeSnapGuide = nil
                                            }
                                            syncSpaceMoveCursor()
                                            return
                                        }

                                        let guide = draft.update(
                                            rawCurrentMinute: rawCurrent,
                                            otherClips: laidOut.clips,
                                            snapMinutes: snapInterval.rawValue,
                                            minMinute: hoursMode.startMinute,
                                            maxMinute: hoursMode.endMinute
                                        )
                                        pendingCreation = draft
                                        syncSpaceMoveCursor()
                                        if let guide {
                                            activeSnapGuide = (day: day, minute: guide)
                                        } else if activeSnapGuide?.day == day {
                                            activeSnapGuide = nil
                                        }
                                        return
                                    }

                                    guard horizontalDistance >= 6,
                                          horizontalDistance >= verticalDistance else { return }
                                    NSApp.keyWindow?.makeFirstResponder(nil)
                                    let rawAnchor = rawMinuteDouble(forX: value.startLocation.x, laneWidth: laneWidth)
                                    let started = MissionClipDragCreationSession.begin(
                                        day: day,
                                        rawAnchorMinute: rawAnchor,
                                        rawCurrentMinute: rawCurrent,
                                        otherClips: laidOut.clips,
                                        snapMinutes: snapInterval.rawValue,
                                        minMinute: hoursMode.startMinute,
                                        maxMinute: hoursMode.endMinute
                                    )
                                    pendingCreation = started.session
                                    if let guide = started.snapGuideMinute {
                                        activeSnapGuide = (day: day, minute: guide)
                                    } else if activeSnapGuide?.day == day {
                                        activeSnapGuide = nil
                                    }
                                }
                                .onEnded { value in
                                    if activeSnapGuide?.day == day {
                                        activeSnapGuide = nil
                                    }
                                    guard let draft = pendingCreation,
                                          calendar.isDate(draft.day, inSameDayAs: day),
                                          draft.hasRepositionedWithSpace || abs(value.translation.width) >= 6 else {
                                        pendingCreation = nil
                                        syncSpaceMoveCursor()
                                        return
                                    }
                                    if draft.hasRepositionedWithSpace {
                                        suppressBufferedSpaceEventsUntil = Date().addingTimeInterval(0.35)
                                    }
                                    pendingCreation = nil
                                    syncSpaceMoveCursor()
                                    let range = draft.resolvedCommitRange(
                                        snapMinutes: snapInterval.rawValue,
                                        minMinute: hoursMode.startMinute,
                                        maxMinute: hoursMode.endMinute
                                    )
                                    onCreateMission(day, range.startMinute, range.endMinute)
                                }
                        )
                        .simultaneousGesture(
                            SpatialTapGesture(count: 2, coordinateSpace: .local)
                                .onEnded { value in
                                    guard pendingCreation == nil else { return }
                                    NSApp.keyWindow?.makeFirstResponder(nil)
                                    let step = max(15, snapInterval.rawValue)
                                    let rawMin = rawMinute(forX: value.location.x, laneWidth: laneWidth)
                                    let snapped = (rawMin / step) * step
                                    let startMin = min(max(hoursMode.startMinute, snapped), hoursMode.endMinute - step)
                                    let endMin = min(hoursMode.endMinute, startMin + 120)
                                    onCreateMission(day, startMin, endMin)
                                }
                        )
                        .contextMenu {
                            dayContextMenuItems(for: day, dayMissions: dayMissions)
                        }

                    // Live ghost preview while swipe-creating a new mission range
                    if let draft = pendingCreation, calendar.isDate(draft.day, inSameDayAs: day) {
                        pendingCreationPreview(draft: draft, laneWidth: laneWidth, trackHeight: trackHeight)
                    }

                    // Live ghost preview while dragging a Quick Mission Preset onto this day
                    if let drop = pendingPresetDrop, calendar.isDate(drop.day, inSameDayAs: day) {
                        pendingPresetDropPreview(drop: drop, laneWidth: laneWidth)
                    }

                    // Current time marker on Today
                    if isToday {
                        nowIndicator(width: laneWidth, height: trackHeight)
                    }

                    // Mission clips visible within the current hours window (e.g. hide 00:00–06:00
                    // clips in Daytime mode instead of pinning phantom 56pt bars at 06:00).
                    let visibleClips = laidOut.clips.filter {
                        $0.endMinuteInDay > hoursMode.startMinute && $0.startMinuteInDay < hoursMode.endMinute
                    }
                    ForEach(visibleClips) { placed in
                        let otherClips = visibleClips.filter { $0.mission.id != placed.mission.id }
                        let rollingStart = activeRollingEdit?.rightClipID == placed.mission.id
                            ? activeRollingEdit?.boundaryMinute : nil
                        let rollingEnd = activeRollingEdit?.leftClipID == placed.mission.id
                            ? activeRollingEdit?.boundaryMinute : nil
                        TimelineMissionClipView(
                            placed: placed,
                            otherClips: otherClips,
                            day: day,
                            laneWidth: laneWidth,
                            subLaneHeight: baseTrackHeight,
                            hoursMode: hoursMode,
                            snapMinutes: snapInterval.rawValue,
                            isSelected: placed.mission.id == selectedMissionID,
                            activeFolderURL: activeFolderURL,
                            rollingPreviewStartMinute: rollingStart,
                            rollingPreviewEndMinute: rollingEnd,
                            onSelect: {
                                NSApp.keyWindow?.makeFirstResponder(nil)
                                selectedMissionID = placed.mission.id
                            },
                            onSnapGuideChanged: { guideMinute in
                                if let guideMinute {
                                    activeSnapGuide = (day: day, minute: guideMinute)
                                } else if activeSnapGuide?.day == day {
                                    activeSnapGuide = nil
                                }
                            },
                            onCommitTimeChange: { newStartMin, newEndMin in
                                activeSnapGuide = nil
                                updateMissionTimes(
                                    missionID: placed.mission.id,
                                    onDay: day,
                                    startMinute: newStartMin,
                                    endMinute: newEndMin
                                )
                            },
                            onDuplicate: {
                                onDuplicateMission(placed.mission.id)
                            },
                            onCopyDay: { delta in
                                onCopyMissionDay(placed.mission.id, delta)
                            },
                            onShiftDay: { delta in
                                onShiftMissionDay(placed.mission.id, delta)
                            },
                            onChangeColor: { colorHex in
                                onChangeMissionColor(placed.mission.id, colorHex)
                            },
                            onOpenFolder: onOpenFolder,
                            onApplyToCurrentFolder: {
                                onApplyMissionToCurrentFolder(placed.mission)
                            },
                            onIngest: onIngestMission.map { handler in
                                { handler(placed.mission) }
                            },
                            onDelete: {
                                onDeleteMission(placed.mission.id)
                            }
                        )
                    }

                    // Rolling-edit sliding seam indicators between touching or colliding clips
                    // whose boundary falls inside the currently visible hours window.
                    let seams = MissionTrackLayouter.seams(in: laidOut.clips).filter {
                        $0.indicatorMinute >= hoursMode.startMinute
                            && $0.indicatorMinute <= hoursMode.endMinute
                    }
                    ForEach(seams) { seam in
                        RollingSeamHandleView(
                            seam: seam,
                            laneWidth: laneWidth,
                            trackHeight: trackHeight,
                            hoursMode: hoursMode,
                            snapMinutes: snapInterval.rawValue,
                            onRollPreview: { previewMinute in
                                if let previewMinute {
                                    activeRollingEdit = ActiveRollingEdit(
                                        leftClipID: seam.leftClipID,
                                        rightClipID: seam.rightClipID,
                                        boundaryMinute: previewMinute
                                    )
                                } else if activeRollingEdit?.leftClipID == seam.leftClipID,
                                          activeRollingEdit?.rightClipID == seam.rightClipID {
                                    activeRollingEdit = nil
                                }
                            },
                            onRollCommit: { newBoundaryMinute in
                                activeRollingEdit = nil
                                commitRollingEdit(seam: seam, onDay: day, boundaryMinute: newBoundaryMinute)
                            }
                        )
                    }

                    // Magnetic snap guide line when sticking to a neighbor edge
                    if let guide = activeSnapGuide,
                       calendar.isDate(guide.day, inSameDayAs: day),
                       guide.minute >= hoursMode.startMinute,
                       guide.minute <= hoursMode.endMinute {
                        let ratio = CGFloat(guide.minute - hoursMode.startMinute) / CGFloat(max(1, hoursMode.totalMinutes))
                        Rectangle()
                            .fill(Color.cyan)
                            .frame(width: 2, height: trackHeight)
                            .offset(x: ratio * laneWidth)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(
                    of: [.photoAgentMissionPreset],
                    delegate: DayTrackPresetDropDelegate(
                        day: day,
                        laneWidth: laneWidth,
                        otherClips: laidOut.clips,
                        hoursMode: hoursMode,
                        snapMinutes: snapInterval.rawValue,
                        store: store,
                        draggingPreset: $draggingPreset,
                        onHoverChanged: { preview, guideMinute in
                            if let preview {
                                pendingPresetDrop = preview
                            } else if let current = pendingPresetDrop,
                                      calendar.isDate(current.day, inSameDayAs: day) {
                                pendingPresetDrop = nil
                            }
                            if let guideMinute {
                                activeSnapGuide = (day: day, minute: guideMinute)
                            } else if let currentGuide = activeSnapGuide,
                                      calendar.isDate(currentGuide.day, inSameDayAs: day) {
                                activeSnapGuide = nil
                            }
                        },
                        onDropCommitted: { preset, startMinute in
                            pendingPresetDrop = nil
                            if let currentGuide = activeSnapGuide,
                               calendar.isDate(currentGuide.day, inSameDayAs: day) {
                                activeSnapGuide = nil
                            }
                            onDropPreset(preset, day, startMinute)
                        }
                    )
                )
            }
            .frame(height: trackHeight)
        }
        .frame(height: trackHeight)
    }

    @ViewBuilder
    private func dayContextMenuItems(for day: Date, dayMissions: [PlannedMission]) -> some View {
        Button {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onCreateMission(day, 12 * 60, 12 * 60 + PlannedMission.defaultDurationMinutes)
        } label: {
            Label("Add Mission on \(dayLabel(day))", systemImage: "plus")
        }

        if !dayMissions.isEmpty {
            let missionCount = dayMissions.count
            let single = missionCount == 1
            let copyNextTitle = single
                ? String(localized: "Copy Mission to Next Day")
                : String(localized: "Copy \(missionCount) Missions to Next Day")
            let copyPreviousTitle = single
                ? String(localized: "Copy Mission to Previous Day")
                : String(localized: "Copy \(missionCount) Missions to Previous Day")
            let moveNextTitle = single
                ? String(localized: "Move Mission to Next Day")
                : String(localized: "Move \(missionCount) Missions to Next Day")
            let movePreviousTitle = single
                ? String(localized: "Move Mission to Previous Day")
                : String(localized: "Move \(missionCount) Missions to Previous Day")
            Divider()

            Button {
                onCopyDayMissions(day, 1)
            } label: {
                Label(copyNextTitle, systemImage: "plus.square.on.square")
            }

            Button {
                onCopyDayMissions(day, -1)
            } label: {
                Label(copyPreviousTitle, systemImage: "plus.square.on.square")
            }

            Button {
                onShiftDayMissions(day, 1)
            } label: {
                Label(moveNextTitle, systemImage: "chevron.right")
            }

            Button {
                onShiftDayMissions(day, -1)
            } label: {
                Label(movePreviousTitle, systemImage: "chevron.left")
            }
        }
    }

    private func gridBackground(width: CGFloat, height: CGFloat) -> some View {
        let hourCount = hoursMode.totalMinutes / 60
        let hourWidth = width / CGFloat(max(1, hourCount))
        return ZStack(alignment: .leading) {
            ForEach(1..<hourCount, id: \.self) { hourIdx in
                let isMajor = (hoursMode.startMinute / 60 + hourIdx) % 3 == 0
                Rectangle()
                    .fill(Color.primary.opacity(isMajor ? 0.09 : 0.04))
                    .frame(width: 1, height: height)
                    .offset(x: CGFloat(hourIdx) * hourWidth)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func nowIndicator(width: CGFloat, height: CGFloat) -> some View {
        let comps = calendar.dateComponents([.hour, .minute], from: Date())
        let nowMin = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if nowMin >= hoursMode.startMinute && nowMin <= hoursMode.endMinute {
            let ratio = CGFloat(nowMin - hoursMode.startMinute) / CGFloat(hoursMode.totalMinutes)
            Rectangle()
                .fill(Color.orange)
                .frame(width: 1.5, height: height)
                .offset(x: ratio * width)
                .allowsHitTesting(false)
        }
    }

    private var footerHintBar: some View {
        HStack {
            if let draft = pendingCreation {
                Text(draft.isSpaceRepositioning
                     ? String(localized: "Moving clip in time · Release Space to adjust duration · Release mouse to create")
                     : String(localized: "Dragging new clip · Hold Space to move clip in time · Release mouse to create"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(draft.isSpaceRepositioning ? Color.accentColor : .secondary)
            } else {
                Text("Drag a preset or swipe/double-click empty space to add (hold Space while dragging to move) · ⌫ to delete · Drag clips or edges (\(snapInterval.label) snap)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(store.missions.count == 1
                 ? String(localized: "1 mission planned")
                 : String(localized: "\(store.missions.count) missions planned"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    // MARK: - Spacebar Reposition Monitor

    private func installSpaceKeyMonitor() {
        spaceKeyMonitor.handler = { [self] event in
            handleSpaceKeyEvent(event)
        }
        spaceKeyMonitor.installIfNeeded(matching: [.keyDown, .keyUp])
    }

    private func removeSpaceKeyMonitor() {
        spaceKeyMonitor.remove()
        suppressBufferedSpaceEventsUntil = nil
        resetSpaceRepositionState()
    }

    private func resetSpaceRepositionState() {
        isSpaceKeyHeldForCreation = false
        if var draft = pendingCreation, draft.isSpaceRepositioning {
            draft.endSpaceMove()
            pendingCreation = draft
        }
        syncSpaceMoveCursor()
    }

    private func isSpaceRepositionCurrentlyPressed() -> Bool {
        let modifiers = NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function, .shift])
        guard modifiers.isEmpty else { return false }
        return CGEventSource.keyState(.combinedSessionState, key: 49)
    }

    private func syncSpaceMoveCursor() {
        let shouldPush = pendingCreation?.isSpaceRepositioning == true
        if shouldPush && !spaceMoveCursorPushed {
            NSCursor.closedHand.push()
            spaceMoveCursorPushed = true
        } else if !shouldPush && spaceMoveCursorPushed {
            NSCursor.pop()
            spaceMoveCursorPushed = false
        }
    }

    private func handleSpaceKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard event.keyCode == 49 else { return event }

        let ownsWindow = eventWindow.ownsEvent(in: event.window)
            || (eventWindow.window == nil
                && event.window?.isKeyWindow == true
                && event.window?.attachedSheet == nil
                && NSApp.modalWindow == nil)
        guard ownsWindow else {
            if isSpaceKeyHeldForCreation || pendingCreation?.isSpaceRepositioning == true {
                resetSpaceRepositionState()
            }
            return event
        }

        if event.type == .keyUp {
            if pendingCreation == nil && event.window?.firstResponder is NSTextView && !isSpaceKeyHeldForCreation {
                suppressBufferedSpaceEventsUntil = nil
                return event
            }
            let inGraceWindow = suppressBufferedSpaceEventsUntil.map { Date() <= $0 } ?? false
            let wasActive = isSpaceKeyHeldForCreation || pendingCreation?.isSpaceRepositioning == true || inGraceWindow
            guard wasActive else { return event }
            suppressBufferedSpaceEventsUntil = nil
            resetSpaceRepositionState()
            return nil
        }

        if event.type == .keyDown {
            let isEditingText = event.window?.firstResponder is NSTextView
            if pendingCreation == nil {
                let inGraceWindow = suppressBufferedSpaceEventsUntil.map { Date() <= $0 } ?? false
                if MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    isRepeat: event.isARepeat,
                    isSpaceKeyHeld: isSpaceKeyHeldForCreation,
                    inGraceWindow: inGraceWindow,
                    isEditingText: isEditingText
                ) {
                    return nil
                }
                if isEditingText || MissionClipDragCreationSession.isSpaceRepositionKeyDown(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags
                ) {
                    isSpaceKeyHeldForCreation = false
                    suppressBufferedSpaceEventsUntil = nil
                }
                return event
            }

            guard MissionClipDragCreationSession.isSpaceRepositionKeyDown(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags
            ) else {
                return event
            }

            isSpaceKeyHeldForCreation = true
            if var draft = pendingCreation, !draft.isSpaceRepositioning {
                draft.beginSpaceMove()
                pendingCreation = draft
                syncSpaceMoveCursor()
            }
            return nil
        }

        return event
    }

    // MARK: - Helpers

    private func rawMinuteDouble(forX x: CGFloat, laneWidth: CGFloat) -> Double {
        let ratio = min(max(0, Double(x / max(1, laneWidth))), 1.0)
        return Double(hoursMode.startMinute) + ratio * Double(hoursMode.totalMinutes)
    }

    private func rawMinute(forX x: CGFloat, laneWidth: CGFloat) -> Int {
        Int(rawMinuteDouble(forX: x, laneWidth: laneWidth).rounded())
    }

    private func formatMinute(_ minute: Int) -> String {
        let clamped = min(max(0, minute), 24 * 60)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    private func formatDuration(_ minutes: Int) -> String {
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 && m > 0 { return String(localized: "\(h)h \(m)m") }
        if h > 0 { return String(localized: "\(h)h") }
        return String(localized: "\(m)m")
    }

    @ViewBuilder
    private func pendingCreationPreview(draft: MissionClipDragCreationSession, laneWidth: CGFloat, trackHeight: CGFloat) -> some View {
        let span = max(1, hoursMode.totalMinutes)
        let clampedStart = max(hoursMode.startMinute, draft.startMinute)
        let clampedEnd = min(hoursMode.endMinute, draft.endMinute)
        let startX = CGFloat(clampedStart - hoursMode.startMinute) / CGFloat(span) * laneWidth
        let width = max(18, CGFloat(clampedEnd - clampedStart) / CGFloat(span) * laneWidth)
        let isMoving = draft.isSpaceRepositioning

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(isMoving ? 0.34 : 0.26))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            Color.accentColor,
                            style: isMoving
                                ? StrokeStyle(lineWidth: 2)
                                : StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                        )
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("New Mission")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if isMoving && width >= 110 {
                        Text("Moving")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
                Text("\(formatMinute(draft.startMinute)) – \(formatMinute(draft.endMinute)) · \(formatDuration(draft.durationMinutes))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
        }
        .frame(width: width, height: max(36, baseTrackHeight - 6))
        .offset(x: startX, y: 3)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func pendingPresetDropPreview(drop: PendingPresetDrop, laneWidth: CGFloat) -> some View {
        let span = max(1, hoursMode.totalMinutes)
        let clampedStart = max(hoursMode.startMinute, drop.startMinute)
        let clampedEnd = min(hoursMode.endMinute, drop.endMinute)
        let startX = CGFloat(clampedStart - hoursMode.startMinute) / CGFloat(span) * laneWidth
        let width = max(24, CGFloat(clampedEnd - clampedStart) / CGFloat(span) * laneWidth)
        let color = Color(missionHex: drop.preset.colorHex)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6)
                .fill(color.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            color,
                            style: StrokeStyle(lineWidth: 2, dash: [4, 3])
                        )
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(drop.preset.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(formatMinute(drop.startMinute)) – \(formatMinute(drop.endMinute)) · \(formatDuration(drop.endMinute - drop.startMinute))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
        }
        .frame(width: width, height: max(36, baseTrackHeight - 6))
        .offset(x: startX, y: 3)
        .allowsHitTesting(false)
    }

    private struct DayTrackPresetDropDelegate: DropDelegate {
        let day: Date
        let laneWidth: CGFloat
        let otherClips: [PlacedMissionClip]
        let hoursMode: PlanningTimelineHoursMode
        let snapMinutes: Int
        let store: MissionPlanStore
        @Binding var draggingPreset: QuickMissionPreset?
        let onHoverChanged: (PendingPresetDrop?, Int?) -> Void
        let onDropCommitted: (QuickMissionPreset, Int) -> Void

        func validateDrop(info: DropInfo) -> Bool {
            guard info.hasItemsConforming(to: [.photoAgentMissionPreset]) else {
                if draggingPreset != nil {
                    draggingPreset = nil
                }
                onHoverChanged(nil, nil)
                return false
            }
            return true
        }

        func dropEntered(info: DropInfo) {
            updateHover(info: info)
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            guard validateDrop(info: info) else {
                return DropProposal(operation: .cancel)
            }
            updateHover(info: info)
            return DropProposal(operation: .copy)
        }

        func dropExited(info: DropInfo) {
            onHoverChanged(nil, nil)
        }

        func performDrop(info: DropInfo) -> Bool {
            let providers = info.itemProviders(for: [.photoAgentMissionPreset])
            let dropX = info.location.x
            draggingPreset = nil
            onHoverChanged(nil, nil)
            guard let provider = providers.first else {
                return false
            }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.photoAgentMissionPreset.identifier) { data, _ in
                guard let data,
                      let payload = String(data: data, encoding: .utf8),
                      let presetID = QuickMissionPreset.presetID(fromDragPayload: payload) else {
                    Task { @MainActor in
                        onHoverChanged(nil, nil)
                    }
                    return
                }
                Task { @MainActor in
                    guard let preset = store.quickPreset(withID: presetID) else {
                        onHoverChanged(nil, nil)
                        return
                    }
                    let placement = snappedPlacement(for: preset, locationX: dropX)
                    onDropCommitted(preset, placement.start)
                }
            }
            return true
        }

        private func updateHover(info: DropInfo) {
            guard let preset = draggingPreset else {
                onHoverChanged(nil, nil)
                return
            }
            let placement = snappedPlacement(for: preset, locationX: info.location.x)
            let preview = PendingPresetDrop(
                day: day,
                preset: preset,
                startMinute: placement.start,
                endMinute: placement.end
            )
            onHoverChanged(preview, placement.guideMinute)
        }

        private func snappedPlacement(
            for preset: QuickMissionPreset,
            locationX: CGFloat
        ) -> (start: Int, end: Int, guideMinute: Int?) {
            let ratio = min(max(0, locationX / max(1, laneWidth)), 1.0)
            let cursorMinute = hoursMode.startMinute + Int((ratio * Double(hoursMode.totalMinutes)).rounded())
            let duration = min(hoursMode.totalMinutes, max(15, preset.clampedDurationMinutes))
            let rawStart = cursorMinute - duration / 2
            let snapped = MissionClipSnapper.snapMove(
                rawStart: rawStart,
                duration: duration,
                otherClips: otherClips,
                snapMinutes: snapMinutes,
                minMinute: hoursMode.startMinute,
                maxMinute: hoursMode.endMinute
            )
            let endMinute = min(hoursMode.endMinute, snapped.start + duration)
            return (snapped.start, endMinute, snapped.snappedGuideMinute)
        }
    }

    private func shiftWindow(byDays delta: Int) {
        if let shifted = calendar.date(byAdding: .day, value: delta, to: windowStartDay) {
            windowStartDay = shifted
        }
    }

    private func dayLabel(_ date: Date) -> String {
        Self.dayHeaderFormatter.string(from: date)
    }

    private func date(onDay dayStart: Date, minuteOffset: Int) -> Date {
        MissionTrackLayouter.wallClockDate(
            onDayStart: dayStart,
            minuteOffset: minuteOffset,
            calendar: calendar
        )
    }

    private func updateMissionTimes(missionID: UUID, onDay day: Date, startMinute: Int, endMinute: Int) {
        guard var mission = store.mission(withID: missionID) else { return }
        let dayStart = calendar.startOfDay(for: day)
        let nextDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
        let clampedStart = min(max(0, startMinute), 24 * 60 - 15)
        let clampedEnd = min(24 * 60, max(clampedStart + 15, endMinute))
        let startsBeforeDay = mission.startDate < dayStart
        let endsAfterDay = mission.endDate > nextDayStart

        if startsBeforeDay && endsAfterDay {
            return
        } else if startsBeforeDay {
            let newEnd = date(onDay: dayStart, minuteOffset: clampedEnd)
            mission.endDate = max(mission.startDate.addingTimeInterval(15 * 60), newEnd)
        } else if endsAfterDay {
            let newStart = date(onDay: dayStart, minuteOffset: clampedStart)
            mission.startDate = min(mission.endDate.addingTimeInterval(-15 * 60), newStart)
        } else {
            let newStart = date(onDay: dayStart, minuteOffset: clampedStart)
            let newEnd = date(onDay: dayStart, minuteOffset: clampedEnd)
            mission.startDate = newStart
            mission.endDate = max(newStart.addingTimeInterval(15 * 60), newEnd)
        }
        store.upsert(mission)
    }

    private func commitRollingEdit(seam: MissionClipSeam, onDay day: Date, boundaryMinute: Int) {
        guard let bounds = seam.rollingBounds() else { return }
        let clamped = min(max(bounds.lowerBound, boundaryMinute), bounds.upperBound)
        let dayStart = calendar.startOfDay(for: day)
        let boundaryDate = date(onDay: dayStart, minuteOffset: clamped)

        if var left = store.mission(withID: seam.leftClipID) {
            left.endDate = max(left.startDate.addingTimeInterval(15 * 60), boundaryDate)
            store.upsert(left)
        }
        if var right = store.mission(withID: seam.rightClipID) {
            right.startDate = min(right.endDate.addingTimeInterval(-15 * 60), boundaryDate)
            store.upsert(right)
        }
    }
}

// MARK: - NLE Rolling-Edit Seam Indicator (simultaneous out-point / in-point slider)

private struct RollingSeamHandleView: View {
    let seam: MissionClipSeam
    let laneWidth: CGFloat
    let trackHeight: CGFloat
    let hoursMode: PlanningTimelineHoursMode
    let snapMinutes: Int
    let onRollPreview: (Int?) -> Void
    let onRollCommit: (Int) -> Void

    @State private var previewBoundaryMinute: Int?
    @State private var isHovering = false
    @State private var cursorPushed = false
    @GestureState private var isDragging = false

    private var activeMinute: Int {
        previewBoundaryMinute ?? seam.indicatorMinute
    }

    var body: some View {
        let span = max(1, hoursMode.totalMinutes)
        let clamped = min(max(hoursMode.startMinute, activeMinute), hoursMode.endMinute)
        let xCenter = CGFloat(clamped - hoursMode.startMinute) / CGFloat(span) * laneWidth
        let indicatorColor: Color = seam.isOverlapping ? .orange : .cyan

        ZStack(alignment: .top) {
            // Vertical seam line spanning the day track
            Rectangle()
                .fill(indicatorColor.opacity(previewBoundaryMinute != nil || isHovering ? 1.0 : 0.8))
                .frame(width: previewBoundaryMinute != nil || isHovering ? 2.5 : 1.5, height: trackHeight)

            // Top downward triangle handle (matching Aagedal FTP Sync's clip seam pointer)
            SeamPointerTriangle()
                .fill(indicatorColor)
                .frame(width: 10, height: 6)

            // Center sliding grip pill
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(indicatorColor, in: Capsule())
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .offset(y: (trackHeight / 2) - 9)
        }
        .frame(width: 22, height: trackHeight)
        .overlay(alignment: .top) {
            if let liveMinute = previewBoundaryMinute {
                Text(String(format: "%02d:%02d", liveMinute / 60, liveMinute % 60))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 4))
                    .offset(y: -20)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            syncCursor()
        }
        .onChange(of: isDragging) { _, _ in
            syncCursor()
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .help(seam.isOverlapping
              ? String(localized: "Drag to resolve overlap — adjusts left out-point and right in-point together")
              : String(localized: "Rolling edit — drag to adjust left out-point and right in-point together"))
        .highPriorityGesture(
            // Measure drag translation in the stationary global coordinate space so updating
            // `.offset(x:)` during the drag never feeds back into `translation.width`.
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    guard let bounds = seam.rollingBounds() else { return }
                    let rawDelta = Double(value.translation.width / max(1, laneWidth)) * Double(hoursMode.totalMinutes)
                    let rawTarget = seam.indicatorMinute + Int(rawDelta.rounded())
                    let snapped = Int((Double(rawTarget) / Double(snapMinutes)).rounded()) * snapMinutes
                    let clampedTarget = min(max(bounds.lowerBound, snapped), bounds.upperBound)
                    if previewBoundaryMinute != clampedTarget {
                        previewBoundaryMinute = clampedTarget
                        onRollPreview(clampedTarget)
                    }
                }
                .onEnded { _ in
                    let committed = previewBoundaryMinute
                    previewBoundaryMinute = nil
                    onRollPreview(nil)
                    if let committed {
                        onRollCommit(committed)
                    }
                }
        )
        .offset(x: xCenter - 11)
        .zIndex(20)
    }

    private func syncCursor() {
        let shouldPush = isHovering || isDragging
        if shouldPush && !cursorPushed {
            NSCursor.resizeLeftRight.push()
            cursorPushed = true
        } else if !shouldPush && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

nonisolated private struct SeamPointerTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Draggable & Resizable Mission Clip

private struct TimelineMissionClipView: View {
    let placed: PlacedMissionClip
    let otherClips: [PlacedMissionClip]
    let day: Date
    let laneWidth: CGFloat
    let subLaneHeight: CGFloat
    let hoursMode: PlanningTimelineHoursMode
    let snapMinutes: Int
    let isSelected: Bool
    let activeFolderURL: URL?
    var rollingPreviewStartMinute: Int? = nil
    var rollingPreviewEndMinute: Int? = nil
    let onSelect: () -> Void
    let onSnapGuideChanged: (Int?) -> Void
    let onCommitTimeChange: (Int, Int) -> Void
    let onDuplicate: () -> Void
    let onCopyDay: (Int) -> Void
    let onShiftDay: (Int) -> Void
    let onChangeColor: (String) -> Void
    let onOpenFolder: (URL) -> Void
    let onApplyToCurrentFolder: () -> Void
    var onIngest: (() -> Void)? = nil
    let onDelete: () -> Void

    @State private var previewStartMinute: Int?
    @State private var previewEndMinute: Int?

    private var displayedStartMin: Int {
        previewStartMinute ?? rollingPreviewStartMinute ?? placed.startMinuteInDay
    }

    private var displayedEndMin: Int {
        previewEndMinute ?? rollingPreviewEndMinute ?? placed.endMinuteInDay
    }

    private var clipColor: Color {
        Color(missionHex: placed.mission.colorHex)
    }

    private var startsBeforeDay: Bool {
        let dayStart = Calendar.current.startOfDay(for: day)
        return placed.mission.startDate < dayStart
    }

    private var endsAfterDay: Bool {
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: day)
        let nextDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
        return placed.mission.endDate > nextDayStart
    }

    var body: some View {
        let visibleStart = max(hoursMode.startMinute, displayedStartMin)
        let visibleEnd = min(hoursMode.endMinute, displayedEndMin)
        let span = max(1, hoursMode.totalMinutes)
        let xOffset = CGFloat(visibleStart - hoursMode.startMinute) / CGFloat(span) * laneWidth
        let width = max(56, CGFloat(max(15, visibleEnd - visibleStart)) / CGFloat(span) * laneWidth)
        let yOffset = CGFloat(placed.subLaneIndex) * subLaneHeight + 4

        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(clipColor.opacity(isSelected ? 0.85 : 0.68))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isSelected ? Color.white : clipColor, lineWidth: isSelected ? 2 : 1.2)
                }

            VStack(alignment: .leading, spacing: 1) {
                Text(placed.mission.displayTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(secondLineText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)

                if width >= 96 {
                    HStack(spacing: 4) {
                        if !placed.mission.prioritizedPeople.isEmpty {
                            clipBadge(String(localized: "\(placed.mission.prioritizedPeople.count) ppl"))
                        }
                        if let match = placed.mission.matchConfiguration, match.isConfigured {
                            clipBadge(match.mode == .team ? String(localized: "Match") : String(localized: "Bibs"))
                        }
                        if placed.mission.includeGPS,
                           placed.mission.metadata.latitude != nil,
                           placed.mission.metadata.longitude != nil {
                            clipBadge("GPS")
                        }
                        if placed.mission.isIngested {
                            clipBadge(String(localized: "✓ Ingested"))
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)

            // Left & right resize handles (hide/disable edges anchored to another day)
            HStack {
                if !startsBeforeDay {
                    resizeHandle(isLeft: true)
                }
                Spacer(minLength: 0)
                if !endsAfterDay {
                    resizeHandle(isLeft: false)
                }
            }
        }
        .frame(width: min(width, max(56, laneWidth - xOffset)), height: subLaneHeight - 8)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .gesture(
            // Match Aagedal FTP Sync: handle selection and move in a single zero-distance drag
            // attached BEFORE `.offset(...)` so the hit box stays aligned with the clip and
            // clicks never fall through to the empty lane behind it. Use `.global` coordinates so
            // shifting `.offset(x:)` during the drag never feeds back into `translation.width`.
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
                    guard !startsBeforeDay && !endsAfterDay else { return }
                    guard placed.endMinuteInDay > hoursMode.startMinute,
                          placed.startMinuteInDay < hoursMode.endMinute else { return }
                    if !isSelected {
                        onSelect()
                    }
                    let rawDelta = Int((Double(value.translation.width / max(1, laneWidth)) * Double(hoursMode.totalMinutes)).rounded())
                    let duration = placed.endMinuteInDay - placed.startMinuteInDay
                    let moveMin = min(hoursMode.startMinute, placed.startMinuteInDay)
                    let moveMax = max(hoursMode.endMinute, placed.endMinuteInDay)
                    let snapped = MissionClipSnapper.snapMove(
                        rawStart: placed.startMinuteInDay + rawDelta,
                        duration: duration,
                        otherClips: otherClips,
                        snapMinutes: snapMinutes,
                        minMinute: moveMin,
                        maxMinute: moveMax
                    )
                    previewStartMinute = snapped.start
                    previewEndMinute = snapped.start + duration
                    onSnapGuideChanged(snapped.snappedGuideMinute)
                }
                .onEnded { value in
                    let distance = hypot(value.translation.width, value.translation.height)
                    let finalStart = previewStartMinute ?? placed.startMinuteInDay
                    let finalEnd = previewEndMinute ?? placed.endMinuteInDay
                    previewStartMinute = nil
                    previewEndMinute = nil
                    onSnapGuideChanged(nil)
                    if distance < 3 {
                        onSelect()
                    } else if finalStart != placed.startMinuteInDay || finalEnd != placed.endMinuteInDay {
                        onCommitTimeChange(finalStart, finalEnd)
                    }
                }
        )
        .contextMenu {
            if let onIngest {
                Button {
                    onIngest()
                } label: {
                    Label("Ingest This Shoot…", systemImage: "square.and.arrow.down")
                }

                Divider()
            }

            Button {
                onDuplicate()
            } label: {
                Label("Duplicate", systemImage: "doc.on.doc")
            }

            Button {
                onCopyDay(1)
            } label: {
                Label("Copy to Next Day", systemImage: "plus.square.on.square")
            }

            Button {
                onCopyDay(-1)
            } label: {
                Label("Copy to Previous Day", systemImage: "plus.square.on.square")
            }

            Divider()

            Button {
                onShiftDay(-1)
            } label: {
                Label("Move to Previous Day", systemImage: "chevron.left")
            }

            Button {
                onShiftDay(1)
            } label: {
                Label("Move to Next Day", systemImage: "chevron.right")
            }

            Menu {
                ForEach(MissionColorPreset.allCases) { preset in
                    Button {
                        onChangeColor(preset.rawValue)
                    } label: {
                        Label(
                            preset.displayName,
                            systemImage: placed.mission.colorHex == preset.rawValue ? "checkmark.circle.fill" : "circle.fill"
                        )
                    }
                }
            } label: {
                Label("Color", systemImage: "paintpalette")
            }

            if activeFolderURL != nil {
                Button {
                    onApplyToCurrentFolder()
                } label: {
                    Label("Link to Open Folder", systemImage: "link")
                }
            }

            if let folderPath = placed.mission.linkedFolderPaths.last {
                Button {
                    let resolved = MissionPlanStore.resolveLinkedFolder(
                        path: folderPath,
                        bookmarkData: placed.mission.linkedFolderBookmarks?[folderPath]
                    )
                    onOpenFolder(resolved.url)
                } label: {
                    Label("Open Linked Folder", systemImage: "folder")
                }
            }

            Divider()

            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete Mission", systemImage: "trash")
            }
        }
        .offset(x: xOffset, y: yOffset)
    }

    private var secondLineText: String {
        let timeStr = "\(formatMinutes(displayedStartMin))–\(formatMinutes(displayedEndMin))"
        let venue = placed.mission.metadata.sublocation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !venue.isEmpty {
            return "\(timeStr) · \(venue)"
        }
        let city = placed.mission.metadata.city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !city.isEmpty {
            return "\(timeStr) · \(city)"
        }
        return timeStr
    }

    private func clipBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 3))
            .lineLimit(1)
    }

    private func resizeHandle(isLeft: Bool) -> some View {
        ClipEdgeResizeHandle(
            isLeft: isLeft,
            height: max(16, subLaneHeight - 10),
            barHeight: max(12, subLaneHeight - 20),
            onDragChanged: { translationWidth in
                if !isSelected {
                    onSelect()
                }
                let rawDelta = Int((Double(translationWidth / max(1, laneWidth)) * Double(hoursMode.totalMinutes)).rounded())
                let minDuration = max(15, snapMinutes)
                if isLeft {
                    guard !startsBeforeDay else { return }
                    let minBound = min(hoursMode.startMinute, placed.startMinuteInDay)
                    let maxBound = placed.endMinuteInDay - minDuration
                    guard minBound <= maxBound else { return }
                    let snapped = MissionClipSnapper.snapEdge(
                        rawMinute: placed.startMinuteInDay + rawDelta,
                        otherClips: otherClips,
                        snapMinutes: snapMinutes,
                        minBound: minBound,
                        maxBound: maxBound
                    )
                    previewStartMinute = snapped.minute
                    previewEndMinute = placed.endMinuteInDay
                    onSnapGuideChanged(snapped.snappedGuideMinute)
                } else {
                    guard !endsAfterDay else { return }
                    let minBound = placed.startMinuteInDay + minDuration
                    let maxBound = max(hoursMode.endMinute, placed.endMinuteInDay)
                    guard minBound <= maxBound else { return }
                    let snapped = MissionClipSnapper.snapEdge(
                        rawMinute: placed.endMinuteInDay + rawDelta,
                        otherClips: otherClips,
                        snapMinutes: snapMinutes,
                        minBound: minBound,
                        maxBound: maxBound
                    )
                    previewStartMinute = placed.startMinuteInDay
                    previewEndMinute = snapped.minute
                    onSnapGuideChanged(snapped.snappedGuideMinute)
                }
            },
            onDragEnded: {
                let finalStart = previewStartMinute ?? placed.startMinuteInDay
                let finalEnd = previewEndMinute ?? placed.endMinuteInDay
                previewStartMinute = nil
                previewEndMinute = nil
                onSnapGuideChanged(nil)
                if finalStart != placed.startMinuteInDay || finalEnd != placed.endMinuteInDay {
                    onCommitTimeChange(finalStart, finalEnd)
                }
            }
        )
    }

    private func formatMinutes(_ minutes: Int) -> String {
        let clamped = min(max(0, minutes), 24 * 60)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}

private struct ClipEdgeResizeHandle: View {
    let isLeft: Bool
    let height: CGFloat
    let barHeight: CGFloat
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void

    @State private var isHovering = false
    @State private var cursorPushed = false
    @GestureState private var isDragging = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.white.opacity(isHovering || isDragging ? 0.95 : 0.55))
                .frame(width: 3, height: barHeight)
        }
        .frame(width: 11, height: height)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            syncCursor()
        }
        .onChange(of: isDragging) { _, _ in
            syncCursor()
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .help(isLeft ? String(localized: "Drag to adjust start time") : String(localized: "Drag to adjust end time"))
        .highPriorityGesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($isDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    onDragChanged(value.translation.width)
                }
                .onEnded { _ in
                    onDragEnded()
                }
        )
    }

    private func syncCursor() {
        let shouldPush = isHovering || isDragging
        if shouldPush && !cursorPushed {
            NSCursor.resizeLeftRight.push()
            cursorPushed = true
        } else if !shouldPush && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}
