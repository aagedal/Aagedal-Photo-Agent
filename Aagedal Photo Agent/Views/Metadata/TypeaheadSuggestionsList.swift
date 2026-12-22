import SwiftUI

/// Shared rows for metadata typeahead and face-group naming.
struct TypeaheadSuggestionsList: View {
    let suggestions: [ApprovedListSuggestion]
    @Binding var highlightedIndex: Int?
    let onSelect: (ApprovedListSuggestion) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.canonical) { index, suggestion in
                        Button {
                            onSelect(suggestion)
                        } label: {
                            HStack(spacing: 6) {
                                Text(suggestion.canonical)
                                    .font(.body)
                                    .foregroundStyle(suggestion.isDimmed ? .secondary : .primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                if let badge = suggestion.badge, !badge.isEmpty {
                                    Text(badge)
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(suggestion.isDimmed ? Color.secondary : Color.accentColor)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            (suggestion.isDimmed ? Color.secondary : Color.accentColor).opacity(0.14),
                                            in: Capsule()
                                        )
                                }
                                if suggestion.matchKind == .substring {
                                    Image(systemName: "text.magnifyingglass")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(highlightedIndex == index ? Color.accentColor.opacity(0.2) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .id(index)
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { hovering in if hovering { highlightedIndex = index } }
                        .accessibilityLabel(suggestion.canonical)
                    }
                }
            }
            .onChange(of: highlightedIndex) { _, newIndex in
                guard let newIndex, suggestions.indices.contains(newIndex) else { return }
                proxy.scrollTo(newIndex, anchor: nil)
            }
        }
        .frame(minWidth: 220, idealWidth: 280, maxWidth: 320, maxHeight: 280)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 2)
    }
}
