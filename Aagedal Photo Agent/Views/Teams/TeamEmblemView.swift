import SwiftUI

/// Draws a `TeamEmblem` as a small 3:2 flag.
struct TeamEmblemView: View {
    let emblem: TeamEmblem
    var height: CGFloat = 14

    var body: some View {
        let colors = emblem.resolvedColors.map { Color($0) }
        let corner = max(2, height * 0.18)
        Canvas { context, size in
            for (shape, index) in emblem.shapes {
                let color = colors[min(index, colors.count - 1)]
                context.fill(Self.path(for: shape, in: size), with: .color(color))
            }
        }
        .frame(width: height * 1.5, height: height)
        .clipShape(RoundedRectangle(cornerRadius: corner))
        .overlay(RoundedRectangle(cornerRadius: corner).strokeBorder(.secondary.opacity(0.45), lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    static func path(for shape: TeamEmblem.Shape, in size: CGSize) -> Path {
        let (w, h) = (size.width, size.height)
        switch shape {
        case .rect(let x, let y, let width, let height):
            return Path(CGRect(x: x * w, y: y * h, width: width * w, height: height * h))
        case .upperLeftTriangle:
            var path = Path()
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: w, y: 0))
            path.addLine(to: CGPoint(x: 0, y: h))
            path.closeSubpath()
            return path
        case .saltire(let thickness):
            var lines = Path()
            lines.move(to: .zero)
            lines.addLine(to: CGPoint(x: w, y: h))
            lines.move(to: CGPoint(x: w, y: 0))
            lines.addLine(to: CGPoint(x: 0, y: h))
            return lines.strokedPath(StrokeStyle(lineWidth: thickness * h))
        case .disc(let diameter):
            let d = diameter * h
            return Path(ellipseIn: CGRect(x: (w - d) / 2, y: (h - d) / 2, width: d, height: d))
        }
    }
}

/// A team's mark wherever it is listed: its emblem when it has one, else its kit colour as a dot.
/// Always the emblem's width, so names line up whichever a team has.
struct TeamBadge: View {
    let team: Team
    var height: CGFloat = 14

    var body: some View {
        Group {
            if let emblem = team.emblem {
                TeamEmblemView(emblem: emblem, height: height)
            } else {
                Circle()
                    .fill(Color(team.primaryColor))
                    .overlay(Circle().strokeBorder(.secondary.opacity(0.4)))
                    .frame(width: height, height: height)
                    .frame(width: height * 1.5)
            }
        }
        .accessibilityHidden(true)
    }
}
