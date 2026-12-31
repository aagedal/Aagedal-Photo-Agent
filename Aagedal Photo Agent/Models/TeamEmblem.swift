import Foundation

/// A team's flag-like emblem: one of a few layouts in up to three colours, enough to draw most
/// national flags and many club colours without storing images. Shown wherever the team appears,
/// in place of the plain kit-colour dot. The kit colours stay what shirt matching uses.
nonisolated struct TeamEmblem: Codable, Equatable, Sendable {
    enum Layout: String, Codable, CaseIterable, Sendable {
        case solid
        case horizontalBicolor
        case verticalBicolor
        case horizontalTriband
        /// Three horizontal bands with the middle one twice as tall, as on Spain's flag.
        case horizontalTribandWideCenter
        case verticalTriband
        case nordicCross
        /// A Nordic cross with a border around it, as on Norway's or Iceland's flag.
        case borderedNordicCross
        case cross
        case saltire
        case disc
        case diagonal

        var displayName: String {
            switch self {
            case .solid: String(localized: "Solid")
            case .horizontalBicolor: String(localized: "Two bands")
            case .verticalBicolor: String(localized: "Two vertical bands")
            case .horizontalTriband: String(localized: "Three bands")
            case .horizontalTribandWideCenter: String(localized: "Three bands, wide middle")
            case .verticalTriband: String(localized: "Three vertical bands")
            case .nordicCross: String(localized: "Nordic cross")
            case .borderedNordicCross: String(localized: "Nordic cross with border")
            case .cross: String(localized: "Cross")
            case .saltire: String(localized: "Diagonal cross")
            case .disc: String(localized: "Disc")
            case .diagonal: String(localized: "Diagonal split")
            }
        }

        /// What each colour paints, in order; their count is how many colours the layout uses.
        var colorRoles: [String] {
            switch self {
            case .solid: [String(localized: "Colour")]
            case .horizontalBicolor: [String(localized: "Top"), String(localized: "Bottom")]
            case .verticalBicolor: [String(localized: "Left"), String(localized: "Right")]
            case .horizontalTriband, .horizontalTribandWideCenter: [String(localized: "Top"), String(localized: "Middle"), String(localized: "Bottom")]
            case .verticalTriband: [String(localized: "Left"), String(localized: "Middle"), String(localized: "Right")]
            case .nordicCross, .cross, .saltire: [String(localized: "Field", comment: "Team emblem colour role: the background of a flag"), String(localized: "Cross")]
            case .borderedNordicCross: [String(localized: "Field", comment: "Team emblem colour role: the background of a flag"), String(localized: "Border"), String(localized: "Cross")]
            case .disc: [String(localized: "Field", comment: "Team emblem colour role: the background of a flag"), String(localized: "Disc")]
            case .diagonal: [String(localized: "Upper"), String(localized: "Lower")]
            }
        }

        var colorCount: Int { colorRoles.count }
    }

    static let maxColors = 3

    var layout: Layout
    /// The layout's colours in `colorRoles` order. Missing ones repeat the last, extras are ignored.
    var colors: [TeamKitColor]

    init(layout: Layout, colors: [TeamKitColor]) {
        self.layout = layout
        self.colors = Array(colors.prefix(Self.maxColors))
    }

    /// The colour for each of the layout's roles.
    var resolvedColors: [TeamKitColor] {
        let fallback = colors.last ?? TeamKitColor(r: 0.5, g: 0.5, b: 0.5)
        return (0..<layout.colorCount).map { $0 < colors.count ? colors[$0] : fallback }
    }

    /// One coloured shape of the emblem, in a unit square (x right, y down) that is stretched to
    /// the emblem's frame. Pure geometry, so drawing and tests share it.
    enum Shape: Equatable {
        case rect(x: Double, y: Double, width: Double, height: Double)
        /// A triangle covering the upper-left half, from the top-right to the bottom-left corner.
        case upperLeftTriangle
        /// Both diagonals, as bands `thickness` wide (relative to the height).
        case saltire(thickness: Double)
        /// A centred disc whose diameter is `diameter` times the height.
        case disc(diameter: Double)
    }

    /// The shapes to paint in order, each with the index of its colour.
    var shapes: [(shape: Shape, colorIndex: Int)] {
        let full = Shape.rect(x: 0, y: 0, width: 1, height: 1)
        switch layout {
        case .solid:
            return [(full, 0)]
        case .horizontalBicolor:
            return [(full, 1), (.rect(x: 0, y: 0, width: 1, height: 0.5), 0)]
        case .verticalBicolor:
            return [(full, 1), (.rect(x: 0, y: 0, width: 0.5, height: 1), 0)]
        case .horizontalTriband:
            return [(full, 2), (.rect(x: 0, y: 0, width: 1, height: 2.0 / 3), 1), (.rect(x: 0, y: 0, width: 1, height: 1.0 / 3), 0)]
        case .horizontalTribandWideCenter:
            return [(full, 2), (.rect(x: 0, y: 0, width: 1, height: 0.75), 1), (.rect(x: 0, y: 0, width: 1, height: 0.25), 0)]
        case .verticalTriband:
            return [(full, 2), (.rect(x: 0, y: 0, width: 2.0 / 3, height: 1), 1), (.rect(x: 0, y: 0, width: 1.0 / 3, height: 1), 0)]
        case .nordicCross:
            // Denmark's proportions: the upright sits left of centre.
            return [(full, 0),
                    (.rect(x: 12.0 / 37, y: 0, width: 4.0 / 37, height: 1), 1),
                    (.rect(x: 0, y: 12.0 / 28, width: 1, height: 4.0 / 28), 1)]
        case .borderedNordicCross:
            // Norway's proportions (22 × 16).
            return [(full, 0),
                    (.rect(x: 6.0 / 22, y: 0, width: 4.0 / 22, height: 1), 1),
                    (.rect(x: 0, y: 6.0 / 16, width: 1, height: 4.0 / 16), 1),
                    (.rect(x: 7.0 / 22, y: 0, width: 2.0 / 22, height: 1), 2),
                    (.rect(x: 0, y: 7.0 / 16, width: 1, height: 2.0 / 16), 2)]
        case .cross:
            return [(full, 0),
                    (.rect(x: 0.5 - 0.2 / 3, y: 0, width: 0.4 / 3, height: 1), 1),
                    (.rect(x: 0, y: 0.4, width: 1, height: 0.2), 1)]
        case .saltire:
            return [(full, 0), (.saltire(thickness: 0.2), 1)]
        case .disc:
            return [(full, 0), (.disc(diameter: 0.6), 1)]
        case .diagonal:
            return [(full, 1), (.upperLeftTriangle, 0)]
        }
    }
}
