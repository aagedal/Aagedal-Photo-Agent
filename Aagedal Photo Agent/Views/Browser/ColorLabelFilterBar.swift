import SwiftUI

struct ColorLabelFilterBar: View {
    @Binding var selectedLabels: Set<ColorLabel>

    @State private var isDragging = false
    @State private var dragSetMode = true
    @State private var visitedDuringDrag: Set<ColorLabel> = []
    @State private var lastDraggedIndex: Int?

    private let circleSize: CGFloat = 11
    private let circleSpacing: CGFloat = 3
    private let allLabels = ColorLabel.allCases

    var body: some View {
        HStack(spacing: circleSpacing) {
            ForEach(allLabels, id: \.self) { label in
                accessibilityChip(for: label)
            }
        }
        .frame(height: 22)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color label filter")
        .contentShape(Rectangle())
        .coordinateSpace(name: "colorBar")
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("colorBar"))
                .onChanged { value in
                    guard let currentIndex = labelIndexAt(x: value.location.x) else { return }
                    let currentLabel = allLabels[currentIndex]

                    if !isDragging {
                        isDragging = true
                        dragSetMode = !selectedLabels.contains(currentLabel)
                        visitedDuringDrag = []
                    }

                    let startIndex = lastDraggedIndex ?? currentIndex
                    let low = min(startIndex, currentIndex)
                    let high = max(startIndex, currentIndex)
                    for idx in low...high {
                        let label = allLabels[idx]
                        if !visitedDuringDrag.contains(label) {
                            visitedDuringDrag.insert(label)
                            if dragSetMode {
                                selectedLabels.insert(label)
                            } else {
                                selectedLabels.remove(label)
                            }
                        }
                    }
                    lastDraggedIndex = currentIndex
                }
                .onEnded { _ in
                    isDragging = false
                    visitedDuringDrag = []
                    lastDraggedIndex = nil
                }
        )
    }

    @ViewBuilder
    private func colorCircle(for label: ColorLabel) -> some View {
        let isActive = selectedLabels.contains(label)

        if let color = label.color {
            Circle()
                .fill(color.opacity(isActive ? 1.0 : 0.42))
                .frame(width: circleSize, height: circleSize)
                .overlay(
                    Circle()
                        .strokeBorder(.white.opacity(0.85), lineWidth: isActive ? 1.25 : 0)
                )
                .help(label.displayName)
        } else {
            // "None" label — hollow circle. Semantic colour so it shows in light mode too.
            Circle()
                .fill(isActive ? Color.primary : Color.clear)
                .frame(width: circleSize, height: circleSize)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isActive ? Color.primary : Color.primary.opacity(0.45),
                            lineWidth: isActive ? 0 : 1.15
                        )
                )
                .help("None")
        }
    }

    /// The drag gesture is pointer-only; expose each chip as a toggle for VoiceOver.
    private func accessibilityChip(for label: ColorLabel) -> some View {
        colorCircle(for: label)
            .accessibilityElement()
            .accessibilityLabel("\(label.displayName) label filter")
            .accessibilityAddTraits(selectedLabels.contains(label) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction {
                if selectedLabels.contains(label) {
                    selectedLabels.remove(label)
                } else {
                    selectedLabels.insert(label)
                }
            }
    }

    private func labelIndexAt(x: CGFloat) -> Int? {
        guard x >= 0 else { return nil }
        let itemWidth = circleSize + circleSpacing
        let index = Int(floor(x / itemWidth))
        guard index >= 0, index < allLabels.count else { return nil }
        return index
    }
}
