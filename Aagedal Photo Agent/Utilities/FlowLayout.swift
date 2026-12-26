import SwiftUI

/// Simple wrapping flow layout for tags and chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layoutProposal = ProposedViewSize(width: bounds.width, height: proposal.height)
        let result = arrange(proposal: layoutProposal, subviews: subviews)
        for (index, item) in result.items.enumerated() {
            let childProposal: ProposedViewSize = item.isConstrained
                ? ProposedViewSize(width: item.size.width, height: item.size.height)
                : .unspecified
            subviews[index].place(
                at: CGPoint(x: bounds.minX + item.position.x, y: bounds.minY + item.position.y),
                proposal: childProposal
            )
        }
    }

    private struct ArrangedItem {
        let position: CGPoint
        let size: CGSize
        let isConstrained: Bool
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (items: [ArrangedItem], size: CGSize) {
        let maxWidth = proposal.width ?? .infinity
        var items: [ArrangedItem] = []
        items.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let naturalSize = subview.sizeThatFits(.unspecified)
            let size: CGSize
            let isConstrained: Bool
            if maxWidth.isFinite && naturalSize.width > maxWidth {
                let constrained = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                size = CGSize(width: min(constrained.width, maxWidth), height: constrained.height)
                isConstrained = true
            } else {
                size = naturalSize
                isConstrained = false
            }

            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }

            items.append(ArrangedItem(position: CGPoint(x: x, y: y), size: size, isConstrained: isConstrained))
            rowHeight = max(rowHeight, size.height)
            let rowEnd = x + size.width
            maxRowWidth = max(maxRowWidth, rowEnd)
            x = rowEnd + spacing
        }

        let totalWidth = maxWidth.isFinite ? min(maxRowWidth, maxWidth) : maxRowWidth
        let totalHeight = subviews.isEmpty ? 0 : y + rowHeight
        return (items, CGSize(width: totalWidth, height: totalHeight))
    }
}

typealias MissionFlowChipLayout = FlowLayout
