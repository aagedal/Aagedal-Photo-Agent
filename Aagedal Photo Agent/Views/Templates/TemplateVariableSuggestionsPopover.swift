import SwiftUI

/// Focus-safe variable autocomplete list shown in an `instantPopover` when typing `{`
/// inside a Metadata Template field.
struct TemplateVariableSuggestionsPopover: View {
    let suggestions: [VariableDefinition]
    @Binding var highlightedIndex: Int
    let onSelect: (VariableDefinition) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, item in
                            suggestionRow(item: item, index: index, isHighlighted: index == highlightedIndex)
                                .id(index)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .onChange(of: highlightedIndex) { _, newIndex in
                    guard suggestions.indices.contains(newIndex) else { return }
                    proxy.scrollTo(newIndex, anchor: nil)
                }
            }
            .frame(maxHeight: 240)

            Divider()

            HStack(spacing: 8) {
                Text("↑↓ Navigate")
                Text("·")
                Text("↩ / ⇥ Insert")
                Text("·")
                Text("Esc Dismiss")
                Spacer()
                Text("\(suggestions.count)")
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("templateEditor.variableAutocompletePopover")
    }

    private func suggestionRow(
        item: VariableDefinition,
        index: Int,
        isHighlighted: Bool
    ) -> some View {
        Button {
            onSelect(item)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.variable)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text(item.category)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                let subtitle = item.example.isEmpty ? item.description : item.example
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHighlighted ? Color.accentColor.opacity(0.18) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            if hovering {
                highlightedIndex = index
            }
        }
        .help(item.description)
        .accessibilityLabel("\(item.variable), \(item.category)")
    }
}
