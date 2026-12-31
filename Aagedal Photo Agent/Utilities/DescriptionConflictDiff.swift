import Foundation
import SwiftUI

/// Token-level diff between an XMP `dc:description` value and an IPTC IIM
/// `Caption-Abstract` value, used to highlight differences and surface invisible
/// whitespace or line-ending mismatches in the conflict banner and comparison sheet.
nonisolated struct DescriptionConflictDiff: Sendable, Equatable {
    enum SegmentKind: Sendable, Equatable {
        case unchanged
        case xmpOnly
        case iptcOnly
    }

    struct Segment: Sendable, Equatable {
        let kind: SegmentKind
        let text: String

        var isWhitespaceOnly: Bool {
            !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
        }
    }

    let xmpDescription: String
    let iptcCaptionAbstract: String
    let segments: [Segment]
    let diffBlockCount: Int
    let isWhitespaceOnlyDifference: Bool
    let hasLineEndingDifference: Bool
    let hasCarriageReturnDifference: Bool

    private static let maxDetailedDiffTokens = 3_000

    init(conflict: DescriptionConflict) {
        self.init(xmp: conflict.xmpDescription, iptc: conflict.iptcCaptionAbstract)
    }

    init(xmp: String, iptc: String) {
        self.xmpDescription = xmp
        self.iptcCaptionAbstract = iptc

        let computedSegments = Self.computeSegments(xmp: xmp, iptc: iptc)
        self.segments = computedSegments

        var blocks = 0
        var inDiffBlock = false
        var sawChanged = false
        var allChangedWhitespace = true
        var sawLineEndingDiff = false
        var sawCRDiff = false

        for segment in computedSegments {
            if segment.kind == .unchanged {
                inDiffBlock = false
            } else {
                if !inDiffBlock {
                    blocks += 1
                    inDiffBlock = true
                }
                sawChanged = true
                if !segment.isWhitespaceOnly {
                    allChangedWhitespace = false
                }
                if segment.text.unicodeScalars.contains("\n") || segment.text.unicodeScalars.contains("\r") {
                    sawLineEndingDiff = true
                }
                if segment.text.unicodeScalars.contains("\r") {
                    sawCRDiff = true
                }
            }
        }

        self.diffBlockCount = blocks
        self.isWhitespaceOnlyDifference = sawChanged && allChangedWhitespace
        self.hasLineEndingDifference = sawLineEndingDiff
        self.hasCarriageReturnDifference = sawCRDiff
    }

    var xmpSegments: [Segment] {
        segments.filter { $0.kind != .iptcOnly }
    }

    var iptcSegments: [Segment] {
        segments.filter { $0.kind != .xmpOnly }
    }

    var summary: String {
        guard diffBlockCount > 0 else { return String(localized: "No differences") }

        let base: String
        if isWhitespaceOnlyDifference {
            let hasHorizontalWhitespace = segments.contains { segment in
                segment.kind != .unchanged && segment.text.unicodeScalars.contains { scalar in
                    CharacterSet.whitespaces.contains(scalar)
                }
            }
            if hasLineEndingDifference && hasHorizontalWhitespace {
                base = String(localized: "Differs only in whitespace and line breaks")
            } else if hasLineEndingDifference {
                base = String(localized: "Differs only in line breaks")
            } else {
                base = String(localized: "Differs only in whitespace")
            }
        } else {
            base = diffBlockCount == 1 ? String(localized: "1 difference") : String(localized: "\(diffBlockCount) differences")
        }

        let delta = xmpDescription.count - iptcCaptionAbstract.count
        if delta > 0 {
            return delta == 1
                ? String(localized: "\(base) · XMP +1 char")
                : String(localized: "\(base) · XMP +\(delta) chars")
        } else if delta < 0 {
            let absDelta = -delta
            return absDelta == 1
                ? String(localized: "\(base) · IPTC +1 char")
                : String(localized: "\(base) · IPTC +\(absDelta) chars")
        }
        return base
    }

    // MARK: - Attributed Rendering

    func attributedXMP(showAllWhitespace: Bool = false) -> AttributedString {
        renderAttributed(segments: xmpSegments, showAllWhitespace: showAllWhitespace)
    }

    func attributedIPTC(showAllWhitespace: Bool = false) -> AttributedString {
        renderAttributed(segments: iptcSegments, showAllWhitespace: showAllWhitespace)
    }

    func attributedUnified(showAllWhitespace: Bool = false) -> AttributedString {
        renderAttributed(segments: segments, showAllWhitespace: showAllWhitespace)
    }

    private func renderAttributed(segments: [Segment], showAllWhitespace: Bool) -> AttributedString {
        var result = AttributedString()
        let showCRLabels = hasCarriageReturnDifference

        for segment in segments {
            let hasBoundaryOrSpecialWhitespace = segment.kind != .unchanged && (
                segment.isWhitespaceOnly
                    || segment.text.first?.isWhitespace == true
                    || segment.text.last?.isWhitespace == true
                    || segment.text.contains("\r")
                    || segment.text.contains("\n")
                    || segment.text.contains("\t")
                    || segment.text.contains("  ")
            )
            let showMarkersForSegment = showAllWhitespace || hasBoundaryOrSpecialWhitespace
            let highlightColor: Color?
            let markerTint: Color

            switch segment.kind {
            case .unchanged:
                highlightColor = nil
                markerTint = .secondary
            case .xmpOnly:
                highlightColor = Color.blue.opacity(0.28)
                markerTint = .blue
            case .iptcOnly:
                highlightColor = Color.orange.opacity(0.30)
                markerTint = .orange
            }

            if showMarkersForSegment {
                result.append(
                    Self.renderWithVisibleWhitespace(
                        segment.text,
                        highlightColor: highlightColor,
                        markerTint: markerTint,
                        explicitLineEndingLabels: showCRLabels
                    )
                )
            } else {
                var part = AttributedString(segment.text)
                if let highlightColor {
                    part.backgroundColor = highlightColor
                }
                result.append(part)
            }
        }

        return result
    }

    private static func renderWithVisibleWhitespace(
        _ text: String,
        highlightColor: Color?,
        markerTint: Color,
        explicitLineEndingLabels: Bool
    ) -> AttributedString {
        var output = AttributedString()
        var bufferedPlain = ""

        func flushPlain() {
            guard !bufferedPlain.isEmpty else { return }
            var part = AttributedString(bufferedPlain)
            if let highlightColor {
                part.backgroundColor = highlightColor
            }
            output.append(part)
            bufferedPlain.removeAll(keepingCapacity: true)
        }

        func appendMarker(_ symbol: String, followedByLineBreak: Bool = false) {
            flushPlain()
            var marker = AttributedString(symbol)
            marker.foregroundColor = markerTint
            if let highlightColor {
                marker.backgroundColor = highlightColor
            }
            output.append(marker)
            if followedByLineBreak {
                output.append(AttributedString("\n"))
            }
        }

        for ch in text {
            switch ch {
            case " ":
                appendMarker("·")
            case "\u{00A0}":
                appendMarker("␣")
            case "\t":
                appendMarker("⇥")
            case "\r\n":
                appendMarker(explicitLineEndingLabels ? "CRLF↵" : "↵", followedByLineBreak: true)
            case "\n":
                appendMarker(explicitLineEndingLabels ? "LF↵" : "↵", followedByLineBreak: true)
            case "\r":
                appendMarker(explicitLineEndingLabels ? "CR↵" : "↵", followedByLineBreak: true)
            default:
                if ch.isWhitespace {
                    appendMarker("·")
                } else {
                    bufferedPlain.append(ch)
                }
            }
        }

        flushPlain()
        return output
    }

    // MARK: - Tokenization & Diffing

    private static func tokenize(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var tokens: [String] = []
        var currentWord = ""

        func flushWord() {
            if !currentWord.isEmpty {
                tokens.append(currentWord)
                currentWord.removeAll(keepingCapacity: true)
            }
        }

        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "_" {
                currentWord.append(ch)
            } else {
                flushWord()
                tokens.append(String(ch))
            }
        }

        flushWord()
        return tokens
    }

    private static func computeSegments(xmp: String, iptc: String) -> [Segment] {
        if xmp == iptc {
            return xmp.isEmpty ? [] : [Segment(kind: .unchanged, text: xmp)]
        }

        let xmpTokens = tokenize(xmp)
        let iptcTokens = tokenize(iptc)

        var prefixCount = 0
        let minCount = min(xmpTokens.count, iptcTokens.count)
        while prefixCount < minCount && xmpTokens[prefixCount] == iptcTokens[prefixCount] {
            prefixCount += 1
        }

        var suffixCount = 0
        while suffixCount < (minCount - prefixCount)
            && xmpTokens[xmpTokens.count - 1 - suffixCount] == iptcTokens[iptcTokens.count - 1 - suffixCount]
        {
            suffixCount += 1
        }

        var rawSegments: [Segment] = []

        if prefixCount > 0 {
            rawSegments.append(Segment(kind: .unchanged, text: xmpTokens[..<prefixCount].joined()))
        }

        let xmpMiddle = Array(xmpTokens[prefixCount..<(xmpTokens.count - suffixCount)])
        let iptcMiddle = Array(iptcTokens[prefixCount..<(iptcTokens.count - suffixCount)])

        if xmpMiddle.isEmpty && iptcMiddle.isEmpty {
            // Identical after prefix/suffix (handled above, defensive guard).
        } else if xmpMiddle.isEmpty {
            rawSegments.append(Segment(kind: .iptcOnly, text: iptcMiddle.joined()))
        } else if iptcMiddle.isEmpty {
            rawSegments.append(Segment(kind: .xmpOnly, text: xmpMiddle.joined()))
        } else if xmpMiddle.count + iptcMiddle.count > maxDetailedDiffTokens {
            rawSegments.append(Segment(kind: .xmpOnly, text: xmpMiddle.joined()))
            rawSegments.append(Segment(kind: .iptcOnly, text: iptcMiddle.joined()))
        } else {
            let difference = iptcMiddle.difference(from: xmpMiddle)
            let removedOffsets = Set(difference.removals.compactMap { change -> Int? in
                if case let .remove(offset, _, _) = change { return offset }
                return nil
            })
            let insertedOffsets = Set(difference.insertions.compactMap { change -> Int? in
                if case let .insert(offset, _, _) = change { return offset }
                return nil
            })

            var xi = 0
            var ii = 0
            while xi < xmpMiddle.count || ii < iptcMiddle.count {
                while xi < xmpMiddle.count && removedOffsets.contains(xi) {
                    appendSegment(&rawSegments, kind: .xmpOnly, text: xmpMiddle[xi])
                    xi += 1
                }
                while ii < iptcMiddle.count && insertedOffsets.contains(ii) {
                    appendSegment(&rawSegments, kind: .iptcOnly, text: iptcMiddle[ii])
                    ii += 1
                }
                if xi < xmpMiddle.count && ii < iptcMiddle.count {
                    appendSegment(&rawSegments, kind: .unchanged, text: xmpMiddle[xi])
                    xi += 1
                    ii += 1
                }
            }
        }

        if suffixCount > 0 {
            let suffixText = xmpTokens[(xmpTokens.count - suffixCount)...].joined()
            appendSegment(&rawSegments, kind: .unchanged, text: suffixText)
        }

        return coalesce(rawSegments)
    }

    private static func appendSegment(_ segments: inout [Segment], kind: SegmentKind, text: String) {
        guard !text.isEmpty else { return }
        if let last = segments.last, last.kind == kind {
            segments[segments.count - 1] = Segment(kind: kind, text: last.text + text)
        } else {
            segments.append(Segment(kind: kind, text: text))
        }
    }

    private static func coalesce(_ segments: [Segment]) -> [Segment] {
        var result: [Segment] = []
        result.reserveCapacity(segments.count)
        for segment in segments {
            appendSegment(&result, kind: segment.kind, text: segment.text)
        }
        return result
    }
}
