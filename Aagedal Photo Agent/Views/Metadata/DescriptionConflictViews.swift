import SwiftUI

// MARK: - Description Conflict Banner

struct DescriptionConflictBanner: View {
    let conflict: DescriptionConflict
    let onShowComparison: () -> Void
    let onResolve: (Bool) -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                            .font(.caption)
                        Text("XMP and IPTC descriptions differ")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    onShowComparison()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Compare XMP and IPTC descriptions in a larger window")
                .accessibilityLabel("Compare XMP and IPTC descriptions")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse description conflict" : "Expand description conflict")
            }

            if isExpanded {
                DescriptionConflictExpandedDetail(
                    conflict: conflict,
                    onShowComparison: onShowComparison,
                    onResolve: onResolve
                )
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.yellow.opacity(0.08))
                .strokeBorder(Color.yellow.opacity(0.3), lineWidth: 0.5)
        )
    }
}

/// Computes and memoizes the Myers description diff only while the banner is expanded,
/// avoiding MainActor recomputation on unrelated `MetadataPanel` renders or when collapsed.
private struct DescriptionConflictExpandedDetail: View {
    let conflict: DescriptionConflict
    let onShowComparison: () -> Void
    let onResolve: (Bool) -> Void

    @State private var cachedConflict: DescriptionConflict
    @State private var cachedDiff: DescriptionConflictDiff

    init(
        conflict: DescriptionConflict,
        onShowComparison: @escaping () -> Void,
        onResolve: @escaping (Bool) -> Void
    ) {
        self.conflict = conflict
        self.onShowComparison = onShowComparison
        self.onResolve = onResolve
        self._cachedConflict = State(initialValue: conflict)
        self._cachedDiff = State(initialValue: DescriptionConflictDiff(conflict: conflict))
    }

    var body: some View {
        let diff = cachedConflict == conflict ? cachedDiff : DescriptionConflictDiff(conflict: conflict)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Text(diff.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    onShowComparison()
                } label: {
                    Label("Compare…", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            conflictValueRow(
                label: "XMP",
                accentColor: .blue,
                characterCount: conflict.xmpDescription.count,
                attributedValue: diff.attributedXMP(),
                keepXMP: true
            )
            conflictValueRow(
                label: "IPTC",
                accentColor: .orange,
                characterCount: conflict.iptcCaptionAbstract.count,
                attributedValue: diff.attributedIPTC(),
                keepXMP: false
            )
        }
        .onChange(of: conflict) { _, newConflict in
            cachedConflict = newConflict
            cachedDiff = DescriptionConflictDiff(conflict: newConflict)
        }
    }

    private func conflictValueRow(
        label: String,
        accentColor: Color,
        characterCount: Int,
        attributedValue: AttributedString,
        keepXMP: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(accentColor.opacity(0.85))
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                (characterCount == 1 ? Text("(1 char)") : Text("(\(characterCount) chars)"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Use This") {
                    onResolve(keepXMP)
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            ConflictScrollableTextBox(attributedText: attributedValue, maxHeight: 180)
        }
    }
}

private struct ConflictScrollableTextBox: View {
    let attributedText: AttributedString
    let maxHeight: CGFloat

    @State private var measuredHeight: CGFloat = 0

    var body: some View {
        let targetHeight = measuredHeight > 0 ? min(measuredHeight, maxHeight) : nil

        ScrollView(.vertical) {
            Text(attributedText)
                .font(.system(size: 12))
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    ceil(proxy.size.height)
                } action: { newHeight in
                    if newHeight > 0, newHeight != measuredHeight {
                        measuredHeight = newHeight
                    }
                }
        }
        .frame(height: targetHeight)
        .frame(minHeight: 32, maxHeight: maxHeight)
        .scrollBounceBehavior(.basedOnSize)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

struct DescriptionConflictComparisonSheet: View {
    private enum ViewMode: String, CaseIterable, Identifiable {
        case sideBySide = "Side by Side"
        case combined = "Combined Diff"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .sideBySide: String(localized: "Side by Side")
            case .combined: String(localized: "Combined Diff")
            }
        }
    }

    let conflict: DescriptionConflict
    let onResolve: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var viewMode: ViewMode = .sideBySide
    @State private var showAllWhitespace: Bool
    @State private var cachedConflict: DescriptionConflict
    @State private var cachedDiff: DescriptionConflictDiff

    init(conflict: DescriptionConflict, onResolve: @escaping (Bool) -> Void) {
        self.conflict = conflict
        self.onResolve = onResolve
        let computedDiff = DescriptionConflictDiff(conflict: conflict)
        _cachedConflict = State(initialValue: conflict)
        _cachedDiff = State(initialValue: computedDiff)
        _showAllWhitespace = State(initialValue: computedDiff.isWhitespaceOnlyDifference)
    }

    private var diff: DescriptionConflictDiff {
        cachedConflict == conflict ? cachedDiff : DescriptionConflictDiff(conflict: conflict)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .font(.title3)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text("XMP and IPTC Descriptions Differ")
                        .font(.headline)
                    Text(diff.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("Comparison Layout", selection: $viewMode) {
                    ForEach(ViewMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
            }

            HStack(spacing: 14) {
                legendBadge(color: .blue, label: "Only in XMP")
                legendBadge(color: .orange, label: "Only in IPTC")
                Spacer()
                Toggle("Show Whitespace", isOn: $showAllWhitespace)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
            }

            Group {
                switch viewMode {
                case .sideBySide:
                    HStack(alignment: .top, spacing: 12) {
                        comparisonPane(
                            title: "XMP",
                            subtitle: "Loaded by default",
                            accentColor: .blue,
                            characterCount: conflict.xmpDescription.count,
                            attributedText: diff.attributedXMP(showAllWhitespace: showAllWhitespace)
                        )
                        comparisonPane(
                            title: "IPTC (Caption-Abstract)",
                            subtitle: nil,
                            accentColor: .orange,
                            characterCount: conflict.iptcCaptionAbstract.count,
                            attributedText: diff.attributedIPTC(showAllWhitespace: showAllWhitespace)
                        )
                    }
                case .combined:
                    comparisonPane(
                        title: "Combined Comparison",
                        subtitle: "Unchanged text with differences highlighted",
                        accentColor: nil,
                        characterCount: nil,
                        attributedText: diff.attributedUnified(showAllWhitespace: showAllWhitespace)
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Use IPTC") {
                    dismiss()
                    onResolve(false)
                }
                .buttonStyle(.bordered)

                Button("Use XMP") {
                    dismiss()
                    onResolve(true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(minWidth: 660, idealWidth: 780, minHeight: 420, idealHeight: 520)
    }

    private func legendBadge(color: Color, label: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 3)
                .fill(color.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(color.opacity(0.75), lineWidth: 0.75)
                )
                .frame(width: 14, height: 10)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func comparisonPane(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey?,
        accentColor: Color?,
        characterCount: Int?,
        attributedText: AttributedString
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let accentColor {
                    Circle()
                        .fill(accentColor.opacity(0.85))
                        .frame(width: 7, height: 7)
                }
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                if let subtitle {
                    Text("· \(Text(subtitle))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let characterCount {
                    (characterCount == 1 ? Text("1 char") : Text("\(characterCount) chars"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            ScrollView(.vertical) {
                Text(attributedText)
                    .font(.body)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
