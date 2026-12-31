import SwiftUI

/// Women / Men / Mixed, next to a team name. Nothing when unspecified.
struct TeamCategoryBadge: View {
    let category: TeamCategory?

    var body: some View {
        if let category {
            Label(category.displayName, systemImage: category.symbolName)
                .labelStyle(.titleAndIcon)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.07), in: Capsule())
                .fixedSize()
                .help(category.displayName)
        }
    }
}
