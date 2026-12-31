import AppKit
import SwiftUI

/// Editor sheet for splitting one capture-date group into multiple shoots.
///
/// Two modes:
/// - **Split by time** (default): photos are shown chronologically; large time gaps
///   are pre-marked as suggested shoot boundaries. Click a photo to toggle whether it
///   starts a new shoot. Produces contiguous segments via `onSplit(boundaries:)`.
/// - **Select & move**: click to multi-select arbitrary photos and move them into a
///   new shoot via `onMove(fileURLs:)` — for the rare interleaved case.
///
/// Each cell is one exposure: a RAW+JPEG pair is shown, split and moved as one photo.
struct ImportSplitEditorView: View {
    let group: ImportDateGroup
    let thumbnailService: ThumbnailService
    let plannedMissions: [PlannedMission]
    let onSplit: ([Int]) -> Void
    let onMove: (Set<URL>) -> Void

    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable, Identifiable {
        case byTime = "Split by time"
        case select = "Select & move"
        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .byTime: String(localized: "Split by time")
            case .select: String(localized: "Select & move")
            }
        }
    }

    /// One cell per exposure, in capture order; `ordered[i]` is the exposure's first file.
    private let exposures: [[URL]]
    private let ordered: [URL]
    /// Index in `group.chronologicalFiles` of each exposure's first file.
    private let fileIndexOfExposure: [Int]
    private let gapThreshold: TimeInterval

    @State private var mode: Mode = .byTime
    /// Chronological indices (> 0) that start a new shoot.
    @State private var boundaries: Set<Int>
    /// Chronological indices selected for "move to new shoot".
    @State private var selection: Set<Int> = []
    /// Last index clicked without Shift — the pivot for Shift-click range selection.
    @State private var selectionAnchor: Int?

    init(
        group: ImportDateGroup,
        thumbnailService: ThumbnailService,
        plannedMissions: [PlannedMission] = [],
        onSplit: @escaping ([Int]) -> Void,
        onMove: @escaping (Set<URL>) -> Void
    ) {
        self.group = group
        self.thumbnailService = thumbnailService
        self.plannedMissions = plannedMissions
        self.onSplit = onSplit
        self.onMove = onMove
        let chronological = group.chronologicalFiles
        let exposures = ImportViewModel.exposures(inChronologicalFiles: chronological)
        self.exposures = exposures
        self.ordered = exposures.compactMap(\.first)
        var firstIndex: [URL: Int] = [:]
        for (index, file) in chronological.enumerated() where firstIndex[file] == nil {
            firstIndex[file] = index
        }
        let fileIndexOfExposure = exposures.map { $0.first.flatMap { firstIndex[$0] } ?? 0 }
        self.fileIndexOfExposure = fileIndexOfExposure
        let threshold = ImportViewModel.defaultShootGapThreshold
        self.gapThreshold = threshold
        // Combine time-gap boundaries with planned-mission time-window boundaries so
        // back-to-back planned shoots on the same day are suggested automatically too.
        var suggested = Set(ImportViewModel.suggestedSplitBoundaries(for: group, gapThreshold: threshold))
        suggested.formUnion(ImportViewModel.missionSuggestedSplitBoundaries(for: group, missions: plannedMissions))
        let suggestedExposures = fileIndexOfExposure.enumerated()
            .filter { $0.offset > 0 && suggested.contains($0.element) }
            .map(\.offset)
        self._boundaries = State(initialValue: Set(suggestedExposures))
    }

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 10)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(Array(ordered.enumerated()), id: \.element) { index, url in
                        cell(index: index, url: url)
                    }
                }
                .padding(16)
            }
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 480)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Split “\(group.folderName)”")
                .font(.headline)
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(mode == .byTime
                 ? String(localized: "Photos are in capture order. Click a photo to mark it as the start of a new shoot. Large time gaps are suggested for you.")
                 : String(localized: "Click photos to select them (Shift-click to select a range), then move them into a new shoot."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    // MARK: - Cell

    @ViewBuilder
    private func cell(index: Int, url: URL) -> some View {
        let isBoundary = mode == .byTime && boundaries.contains(index)
        let isSelected = mode == .select && selection.contains(index)
        let segment = segmentIndex(for: index)

        Button {
            handleTap(index: index, shiftHeld: NSEvent.modifierFlags.contains(.shift))
        } label: {
            VStack(spacing: 3) {
                ImportSplitCellThumb(url: url, thumbnailService: thumbnailService)
                    .frame(height: 78)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .topLeading) {
                        if isBoundary {
                            Image(systemName: "scissors")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(Color.accentColor, in: Circle())
                                .padding(3)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let gap = gapLabel(at: index) {
                            Text(gap)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(.orange, in: Capsule())
                                .padding(3)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(
                                isSelected ? Color.accentColor
                                    : (isBoundary ? Color.accentColor.opacity(0.7) : Color.clear),
                                lineWidth: isSelected ? 3 : 2
                            )
                    }

                Text(timeLabel(for: url))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(mode == .byTime ? segmentTint(segment) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(mode == .byTime && index == 0)
        .accessibilityLabel("Photo \(index + 1), \(timeLabel(for: url))")
        .accessibilityValue(
            mode == .byTime
                ? (index == 0 ? String(localized: "First shoot start") : (isBoundary ? String(localized: "Starts a new shoot") : String(localized: "Same shoot")))
                : (isSelected ? String(localized: "Selected") : String(localized: "Not selected"))
        )
        .accessibilityHint(
            mode == .byTime
                ? String(localized: "Toggle whether this photo starts a new shoot")
                : String(localized: "Toggle this photo for moving to a new shoot")
        )
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        HStack(alignment: .center) {
            if mode == .byTime {
                Text(resultSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text(selection.isEmpty
                     ? String(localized: "No photos selected")
                     : selection.count == 1
                        ? String(localized: "1 photo selected")
                        : String(localized: "\(selection.count) photos selected"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if mode == .byTime {
                Button("Split into \(boundaries.count + 1) Shoots") {
                    onSplit(boundaries.sorted().compactMap {
                        fileIndexOfExposure.indices.contains($0) ? fileIndexOfExposure[$0] : nil
                    })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(boundaries.isEmpty)
            } else {
                Button("Move to New Shoot") {
                    let moved = Set(selection.flatMap { exposures.indices.contains($0) ? exposures[$0] : [] })
                    onMove(moved)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty || selection.count >= ordered.count)
            }
        }
        .padding(16)
    }

    // MARK: - Interaction

    private func handleTap(index: Int, shiftHeld: Bool) {
        switch mode {
        case .byTime:
            guard index > 0 else { return } // index 0 always starts the first shoot
            if boundaries.contains(index) { boundaries.remove(index) } else { boundaries.insert(index) }
        case .select:
            if shiftHeld, let anchor = selectionAnchor, anchor != index {
                // Select the whole contiguous range between the anchor and this click.
                // The anchor stays fixed so the range can be re-extended.
                for i in min(anchor, index)...max(anchor, index) {
                    selection.insert(i)
                }
            } else {
                if selection.contains(index) { selection.remove(index) } else { selection.insert(index) }
                selectionAnchor = index
            }
        }
    }

    // MARK: - Derived

    /// Zero-based shoot segment that `index` belongs to.
    private func segmentIndex(for index: Int) -> Int {
        boundaries.reduce(0) { $0 + ($1 <= index ? 1 : 0) }
    }

    private func segmentTint(_ segment: Int) -> Color {
        segment.isMultiple(of: 2) ? Color.accentColor.opacity(0.08) : Color.accentColor.opacity(0.16)
    }

    private var resultSummary: String {
        let count = boundaries.count + 1
        if count == 1 { return String(localized: "No split — click photos where a new shoot begins.") }
        let names = resultNames.joined(separator: ", ")
        return String(localized: "Will create \(count) shoots: \(names)")
    }

    private var resultNames: [String] {
        (0..<(boundaries.count + 1)).map { i in
            "\(group.folderName) – Shoot \(i + 1)"
        }
    }

    private func gapLabel(at index: Int) -> String? {
        guard index > 0,
              let prev = group.captureTimes[ordered[index - 1]],
              let cur = group.captureTimes[ordered[index]] else { return nil }
        let gap = cur.timeIntervalSince(prev)
        guard gap > gapThreshold else { return nil }
        return Self.formatGap(gap)
    }

    private func timeLabel(for url: URL) -> String {
        guard let date = group.captureTimes[url] else { return "—" }
        return Self.timeFormatter.string(from: date)
    }

    private static func formatGap(_ seconds: TimeInterval) -> String {
        let totalMinutes = Int(seconds / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 { return minutes > 0 ? String(localized: "\(hours)h \(minutes)m gap") : String(localized: "\(hours)h gap") }
        return String(localized: "\(minutes)m gap")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// Lazily-loaded thumbnail for a split-editor grid cell.
private struct ImportSplitCellThumb: View {
    let url: URL
    let thumbnailService: ThumbnailService

    @State private var thumbnail: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color(nsColor: .controlBackgroundColor))
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            thumbnail = await thumbnailService.loadThumbnail(for: url)
        }
    }
}
