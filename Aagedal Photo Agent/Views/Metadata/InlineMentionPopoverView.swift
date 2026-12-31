import Observation
import SwiftUI

@Observable
@MainActor
final class InlineMentionPopoverState {
    var kind: InlineMentionTriggerKind = .person
    var query: String = ""
    var matches: [InlineMentionMatch] = []
    var highlightedIndex: Int = 0
    var hasManuallyMovedSelection: Bool = false

    var highlightedMatch: InlineMentionMatch? {
        guard matches.indices.contains(highlightedIndex) else { return nil }
        return matches[highlightedIndex]
    }
}

/// Compact Slack-style caret-anchored suggestion list for `@person` and `#keyword` mentions
/// in Description and Extended Description.
struct InlineMentionPopoverView: View {
    let state: InlineMentionPopoverState
    let onSelect: (InlineMentionMatch, InlineMentionConfirmAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(state.matches.enumerated()), id: \.element.id) { index, match in
                    row(match, index: index)
                }
            }
            .padding(4)

            Divider()

            footerHint
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
        }
        .frame(width: 330)
    }

    private func row(_ match: InlineMentionMatch, index: Int) -> some View {
        let isHighlighted = index == state.highlightedIndex
        return Button {
            onSelect(match, .enter)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let slotBadge = match.slotBadge, !slotBadge.isEmpty {
                        Text(slotBadge)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                (isHighlighted ? Color.accentColor : Color.secondary).opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 3)
                            )
                            .lineLimit(1)
                    } else {
                        Image(systemName: match.kind == .person ? "person.fill" : "number")
                            .font(.caption2)
                            .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)
                            .frame(width: 12)
                    }

                    Text(match.canonicalValue)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(match.metadataPersonNames == nil ? 1 : 2)
                        .truncationMode(.tail)

                    if let title = match.title, !title.isEmpty {
                        Text(title)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    Text(match.sourceLabel)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if let contextPath = match.contextPath, !contextPath.isEmpty {
                    Text(contextPath)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .padding(.leading, 18)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHighlighted ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                if state.highlightedIndex != index {
                    state.highlightedIndex = index
                }
                state.hasManuallyMovedSelection = true
            }
        }
    }

    private var footerHint: some View {
        Group {
            if state.kind == .person {
                if let selected = state.highlightedMatch, selected.metadataPersonNames != nil {
                    Text("Space text · ↵ text+tag all · → keep @")
                } else if let selected = state.highlightedMatch, selected.title != nil {
                    Text("Space name · ↵ title+tag · ⇥ title · → keep @")
                } else {
                    Text("Space name · ↵ name+tag · → keep @")
                }
            } else {
                Text("Space text · ↵ text+tag · → keep #")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }
}

/// Subtle, temporary caret-anchored hint shown when a user types `@` or `#` in Description /
/// Extended Description while no matching list is configured, with a link to Settings.
struct InlineMentionMissingListHintView: View {
    let kind: InlineMentionMissingListKind
    let onHoverChanged: (Bool) -> Void
    let onOpenSettings: (() -> Void)?

    private var iconName: String {
        switch kind {
        case .personNames:
            return "person.text.rectangle"
        case .keywords, .approvedKeywords:
            return "list.bullet.rectangle"
        }
    }

    private var title: String {
        switch kind {
        case .personNames:
            return String(localized: "No person names list")
        case .keywords:
            return String(localized: "No keyword list")
        case .approvedKeywords:
            return String(localized: "Approved keywords list is empty")
        }
    }

    private var message: String {
        switch kind {
        case .personNames:
            return String(localized: "Add a Person Names list in Settings to tag people with @.")
        case .keywords:
            return String(localized: "Add or enable a keyword list in Settings to tag keywords with #.")
        case .approvedKeywords:
            return String(localized: "Add entries in Settings to tag keywords with # while strict mode is on.")
        }
    }

    private var settingsLinkTitle: String {
        switch kind {
        case .personNames:
            return String(localized: "Open Person Names Settings")
        case .keywords:
            return String(localized: "Open Keywords Settings")
        case .approvedKeywords:
            return String(localized: "Open Approved Keywords Settings")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)

                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let onOpenSettings {
                    Button(settingsLinkTitle) {
                        onOpenSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption.weight(.medium))
                    .padding(.top, 2)
                    .accessibilityIdentifier("inlineMention.missingList.openSettings")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: 268, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inlineMention.missingList.hint")
        .onHover(perform: onHoverChanged)
    }
}
