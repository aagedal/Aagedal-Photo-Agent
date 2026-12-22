import SwiftUI

struct StarRatingFilterBar: View {
    @Binding var minimumRating: StarRating

    private let starFrameWidth: CGFloat = 13
    private let starSpacing: CGFloat = 1
    private let totalSlots = 6 // 0 (clear) + 1-5 stars

    var body: some View {
        HStack(spacing: starSpacing) {
            Image(systemName: "star.slash")
                .font(.system(size: 11))
                .frame(width: starFrameWidth, height: 22)
                .foregroundStyle(.secondary.opacity(minimumRating == .none ? 1.0 : 0.5))
                .help("Clear star filter")

            ForEach(1...5, id: \.self) { star in
                Image(systemName: star <= minimumRating.rawValue ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .frame(width: starFrameWidth, height: 22)
                    .foregroundStyle(star <= minimumRating.rawValue ? .yellow : .secondary.opacity(0.5))
                    .help("\(star) stars & up")
            }
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .coordinateSpace(name: "starBar")
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("starBar"))
                .onChanged { value in
                    let rating = ratingAt(x: value.location.x)
                    if rating != minimumRating {
                        minimumRating = rating
                    }
                }
        )
        // The drag gesture is pointer-only; VoiceOver adjusts the minimum rating instead.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Minimum star rating filter")
        .accessibilityValue(minimumRating == .none ? "Off" : "\(minimumRating.rawValue) stars and up")
        .accessibilityAdjustableAction { direction in
            let step: Int
            switch direction {
            case .increment: step = 1
            case .decrement: step = -1
            @unknown default: return
            }
            minimumRating = StarRating(rawValue: min(max(minimumRating.rawValue + step, 0), 5)) ?? .none
        }
    }

    private func ratingAt(x: CGFloat) -> StarRating {
        let itemWidth = starFrameWidth + starSpacing
        let index = Int(x / itemWidth)
        guard index >= 0, index < totalSlots else {
            return index < 0 ? .none : .five
        }
        return StarRating(rawValue: index) ?? .none
    }
}
