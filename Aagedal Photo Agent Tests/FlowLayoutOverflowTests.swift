import AppKit
import SwiftUI
import Testing
@testable import Aagedal_Photo_Agent

@Suite("FlowLayout overflow containment")
@MainActor
struct FlowLayoutOverflowTests {
    private let overlyLongKeyword =
        "HELSEDIREKTORATET: Linda Granlund i Helsedirektoratet forsvarer reglene som skulle beskytte barn mot markedsføring av usunn mat."

    @Test("FlowLayout constrains width when a single chip exceeds the proposed width")
    func flowLayoutClampsLongChipWidth() {
        let panelWidth: CGFloat = 260
        let root = FlowLayout(spacing: 4) {
            Text("short")
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            Text(overlyLongKeyword)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            Text("after")
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
        }

        let host = NSHostingController(rootView: root)
        let size = host.sizeThatFits(in: CGSize(width: panelWidth, height: 2000))

        #expect(size.width <= panelWidth)
        #expect(size.width > 0)
        // Three items where the middle one takes a full row must wrap into 3 rows.
        let singleRowHost = NSHostingController(
            rootView: Text("short")
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
        )
        let singleRowHeight = singleRowHost.sizeThatFits(in: CGSize(width: panelWidth, height: 2000)).height
        #expect(size.height >= singleRowHeight * 3)
    }

    @Test("KeywordsEditorWithDiff stays within panel width for long regular and partial keywords")
    func keywordsEditorStaysWithinPanelWidth() {
        let panelWidth: CGFloat = 280
        let root = VStack(alignment: .leading, spacing: 10) {
            KeywordsEditorWithDiff(
                label: "Keywords",
                keywords: .constant(["short", overlyLongKeyword, "tail"]),
                hasMultipleValues: true,
                partialKeywords: [overlyLongKeyword + " (partial)", "another"],
                selectedCount: 24
            )
        }
        .padding()

        let host = NSHostingController(rootView: root)
        let size = host.sizeThatFits(in: CGSize(width: panelWidth, height: 2000))

        #expect(size.width <= panelWidth)
        #expect(size.height > 0)
    }

    @Test("MissionFlowChipLayout constrains width when a chip exceeds the proposed width")
    func missionFlowChipLayoutClampsLongChipWidth() {
        let panelWidth: CGFloat = 260
        let root = MissionFlowChipLayout(spacing: 5) {
            Text("Ada")
                .font(.caption)
                .lineLimit(1)
            Text(overlyLongKeyword)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
        }

        let host = NSHostingController(rootView: root)
        let size = host.sizeThatFits(in: CGSize(width: panelWidth, height: 2000))

        #expect(size.width <= panelWidth)
        #expect(size.width > 0)
    }

    @Test("FlowLayout does not exceed proposed width due to trailing spacing")
    func flowLayoutOmitsTrailingSpacingFromWidth() {
        let maxWidth: CGFloat = 100
        let root = FlowLayout(spacing: 12) {
            Color.clear.frame(width: 96, height: 16)
            Color.clear.frame(width: 40, height: 16)
        }

        let host = NSHostingController(rootView: root)
        let size = host.sizeThatFits(in: CGSize(width: maxWidth, height: 2000))

        #expect(size.width <= maxWidth)
        #expect(size.width == 96)
        #expect(size.height == 44) // 16 + 12 + 16
    }
}

/// `ForEach($rows)` bindings address rows by position; a row field that commits after the array
/// was reshaped trapped (Teams editor, 3.0.0 build 756) or wrote onto another row.
@Suite("Identity-keyed ForEach row bindings")
@MainActor
struct IdentifiedElementBindingTests {
    private struct Row: Identifiable, Equatable {
        let id: Int
        var text: String
    }

    private final class Storage {
        var rows: [Row]
        init(_ rows: [Row]) { self.rows = rows }
    }

    @Test("Stale row bindings never trap and never write onto another row")
    func staleBindingsNeverTrapOrMisdirect() {
        let storage = Storage([Row(id: 1, text: "a"), Row(id: 2, text: "b"), Row(id: 3, text: "c")])
        let rows = Binding(get: { storage.rows }, set: { storage.rows = $0 })

        // Another, shorter item is loaded while row 3's field is still editing.
        let third = rows.identifiedElements()[2]
        storage.rows = [Row(id: 10, text: "x")]
        #expect(third.wrappedValue == Row(id: 3, text: "c"))
        third.wrappedValue.text = "late commit"
        #expect(storage.rows == [Row(id: 10, text: "x")])

        // Reordered rows: a write follows its row, not the position it had.
        storage.rows = [Row(id: 1, text: "a"), Row(id: 2, text: "b")]
        let first = rows.identifiedElements()[0]
        storage.rows.reverse()
        first.wrappedValue.text = "edited"
        #expect(storage.rows == [Row(id: 2, text: "b"), Row(id: 1, text: "edited")])

        // Key-path projections (what `TextField(text: $row.text)` uses) resolve the same way.
        let projected = rows.identifiedElements()[0].text
        storage.rows.removeFirst()
        projected.wrappedValue = "dropped"
        #expect(storage.rows == [Row(id: 1, text: "edited")])
        rows.identifiedElements()[0].text.wrappedValue = "kept"
        #expect(storage.rows == [Row(id: 1, text: "kept")])
    }
}
