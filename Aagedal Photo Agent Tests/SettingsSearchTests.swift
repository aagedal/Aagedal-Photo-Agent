import CoreGraphics
import Testing
@testable import Aagedal_Photo_Agent

@MainActor
@Suite("Settings search")
struct SettingsSearchTests {
    private typealias Section = SettingsView.SettingsSection

    @Test("Empty and whitespace queries restore every category")
    func emptySearch() {
        for section in Section.allCases {
            #expect(section.matches(""))
            #expect(section.matches(" \n\t "))
            #expect(section.matchingTerms(for: " ").isEmpty)
        }
    }

    @Test("Search finds control labels and aliases beyond category titles")
    func controlLabels() {
        #expect(Section.metadata.matches("place-name language"))
        #expect(Section.general.matches("thumbnails"))
        #expect(Section.general.matches("sub-folders"))
        #expect(Section.transcription.matches("whisper"))
        #expect(Section.signing.matches("certificate"))
        #expect(Section.automation.matches("MCP"))
        #expect(Section.keywordLists.matches("IPTC Media Topics"))
        #expect(Section.developControls.matches("halation"))
        #expect(Section.metadata.matches("minimum length"))
        #expect(!Section.general.matches("certificate"))
    }

    @Test("Visible control and format names are searchable")
    func visibleTerms() {
        #expect(Section.format.matches("HEIC"))
        #expect(Section.format.matches("AVIF"))
        #expect(Section.format.matches("Gain Map"))
        #expect(Section.format.matchingTerms(for: "XL") == ["JPEG XL"])
        #expect(Section.webDownloads.matches("gallery-dl"))
        #expect(Section.webDownloads.matches("Instagram"))
        #expect(Section.watermarks.matches("text watermark"))
        #expect(Section.watermarks.matches("Margin"))
        #expect(Section.watermarks.matches("Placement"))
        #expect(Section.templates.matches("templates folder"))
        #expect(Section.templates.matches("Storage"))
        #expect(Section.descriptionModels.matches("remove downloaded model"))
    }

    @Test("Search opens the category that actually shows the control")
    func controlsLiveInTheirCategory() {
        #expect(Section.structuredPersonShown.matches("Structured Person Shown"))
        #expect(!Section.knownPeople.matches("Structured Person Shown"))
        #expect(!Section.keywordLists.matches("Structured Person Shown"))
        #expect(Section.structuredPersonShown.matches("category names"))
        #expect(Section.keywordLists.matches("restore backup"))
        #expect(!Section.quickLists.matches("backup"))
        #expect(Section.faceRecognition.matches("min face size"))
        #expect(Section.faceRecognition.matches("thorough"))
        #expect(Section.faceRecognition.matches("detection confidence"))
        #expect(Section.knownPeople.matches("auto-match"))
        #expect(Section.metadata.matches("professional"))
        #expect(Section.locations.matches("save RAW archives"))
    }

    @Test("Search does not promise controls that don't exist")
    func noPhantomTerms() {
        #expect(!Section.watermarks.matches("Opacity"))
        #expect(!Section.watermarks.matches("Position"))
        #expect(!Section.webDownloads.matches("FFmpeg"))
        #expect(!Section.descriptionModels.matches("Model storage"))
        #expect(!Section.format.matches("HEIF"))
    }

    @Test("Search ignores case, accents, repeated whitespace and word order")
    func normalizedSearch() {
        #expect(Section.rawDecoding.matches("  hdr RAW \n"))
        #expect(Section.templates.matches("témplates"))
        #expect(Section.metadata.matches("LANGUAGE place-name"))
        #expect(!Section.rawDecoding.matches("HDR certificate"))
    }

    @Test("Results explain matched controls without hints for a title-only match")
    func matchHints() {
        #expect(Section.metadata.matchingTerms(for: "place-name") == ["Place-name language"])
        #expect(Section.general.matchingTerms(for: "thumbnails").contains("Always show original thumbnails"))
        #expect(Section.metadata.matchingTerms(for: "metadata").isEmpty)
    }

    @Test("Selection stays on a matching category and moves away from hidden ones")
    func selection() {
        #expect(Section.searchSelection(current: .general, query: "whisper") == .transcription)
        #expect(Section.searchSelection(current: .format, query: "HDR") == .format)
        #expect(Section.searchSelection(current: .format, query: " ") == .format)
        #expect(Section.searchSelection(current: .general, query: "no-such-setting") == nil)
        #expect(Section.searchSelection(current: nil, query: "") == .general)
    }

    @Test("Subtab search routing handles multi-token queries and newly surfaced labels")
    func subtabSearchRouting() {
        #expect(Section.keywordLists.matches("Import & Backup"))
        #expect(Section.keywordLists.matches("Always allow keywords from a structured list"))
        #expect(Section.keywordLists.matches("List & IPTC Options"))
        #expect(Section.metadata.matches("Creator Contact Information"))

        #expect(Section.recommendedKeywordsSubtab(for: "approved list") == .approved)
        #expect(Section.recommendedKeywordsSubtab(for: "keywords backup") == .backup)
        #expect(Section.recommendedKeywordsSubtab(for: "Import & Backup") == .backup)
        #expect(Section.recommendedKeywordsSubtab(for: "export lists") == .backup)
        #expect(Section.recommendedKeywordsSubtab(for: "IPTC Media Topics") == .structured)

        #expect(Section.recommendedMetadataSubtab(for: "Creator Contact Information") == .fields)
        #expect(Section.recommendedMetadataSubtab(for: "minimum length") == .fields)
        #expect(Section.recommendedMetadataSubtab(for: "Initials") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "Conditional Prefixes") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "List Variable Separators") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "Separator") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "Before last item") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "Title After") == .variables)
        #expect(Section.recommendedMetadataSubtab(for: "place-name language") == .general)

        #expect(Section.developControls.title == "Develop")
        #expect(Section.developControls.matches("BiRefNet"))
        #expect(Section.developControls.matches("SkySeg"))
        #expect(Section.developControls.matches("SAM 2.1 Large"))
        #expect(Section.developControls.matches("Masking Models"))
        #expect(Section.recommendedDevelopSubtab(for: "BiRefNet") == .maskingModels)
        #expect(Section.recommendedDevelopSubtab(for: "SkySeg") == .maskingModels)
        #expect(Section.recommendedDevelopSubtab(for: "Masking Models") == .maskingModels)
        #expect(Section.recommendedDevelopSubtab(for: "halation") == .sliders)
        #expect(Section.recommendedDevelopSubtab(for: "Develop Sliders") == .sliders)
    }

    @Test("Develop section drag reordering moves items cleanly before and after targets")
    func developSectionDragReorder() {
        let initial: [DevelopPanelSection] = [.color, .exposure, .detail, .toneCurve, .filmEmulation]
        // Dragging downward before a later section places it immediately before that target.
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .color, before: .toneCurve)
                == [.exposure, .detail, .color, .toneCurve, .filmEmulation]
        )
        // Dragging upward after an earlier section places it immediately after that target.
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .filmEmulation, after: .color)
                == [.color, .filmEmulation, .exposure, .detail, .toneCurve]
        )
        // Moving onto self is a no-op.
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .detail, before: .detail) == initial
        )

        // Insertion-index moves map divider slots directly to the reordered array.
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .color, toInsertionIndex: 3)
                == [.exposure, .detail, .color, .toneCurve, .filmEmulation]
        )
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .filmEmulation, toInsertionIndex: 1)
                == [.color, .filmEmulation, .exposure, .detail, .toneCurve]
        )
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .filmEmulation, toInsertionIndex: 0)
                == [.filmEmulation, .color, .exposure, .detail, .toneCurve]
        )
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .color, toInsertionIndex: initial.count)
                == [.exposure, .detail, .toneCurve, .filmEmulation, .color]
        )
        // Slots directly above or below the dragged section are no-ops.
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .detail, toInsertionIndex: 2) == initial
        )
        #expect(
            SettingsViewModel.developSectionOrder(initial, moving: .detail, toInsertionIndex: 3) == initial
        )
    }

    @Test("Develop section drop resolver centers each slot on the divider between rows with no dead zones")
    func developSectionDropResolverDividerTargeting() {
        let sections: [DevelopPanelSection] = [.color, .exposure, .detail, .toneCurve]
        // Simulate 4 rows of height 34 with 1pt dividers at y=34.5, 69.5, 104.5.
        let frames: [DevelopPanelSection: CGRect] = [
            .color: CGRect(x: 0, y: 0, width: 400, height: 34),      // midY = 17
            .exposure: CGRect(x: 0, y: 35, width: 400, height: 34),  // midY = 52
            .detail: CGRect(x: 0, y: 70, width: 400, height: 34),    // midY = 87
            .toneCurve: CGRect(x: 0, y: 105, width: 400, height: 34) // midY = 122
        ]

        // Dragging Tone Curve upward onto the divider between Color and Exposure (y=34.5),
        // as well as the bottom half of Color (y=20) and top half of Exposure (y=48), all resolve to slot 1.
        for y in [20.0, 34.0, 34.5, 35.0, 48.0] {
            #expect(
                SettingsViewModel.developSectionDropInsertionIndex(
                    forY: y,
                    rowFrames: frames,
                    orderedSections: sections,
                    draggingSection: .toneCurve
                ) == 1
            )
        }

        // Top half of first row targets slot 0.
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 10,
                rowFrames: frames,
                orderedSections: sections,
                draggingSection: .toneCurve
            ) == 0
        )

        // Dragging Color downward onto the divider between Exposure and Detail (y=69.5) targets slot 2.
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 69.5,
                rowFrames: frames,
                orderedSections: sections,
                draggingSection: .color
            ) == 2
        )

        // Bottom half of last row targets slot 4 (end of list).
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 130,
                rowFrames: frames,
                orderedSections: sections,
                draggingSection: .color
            ) == 4
        )

        // Adjacent no-op slots (above/below dragged section) return nil.
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 34.5,
                rowFrames: frames,
                orderedSections: sections,
                draggingSection: .color
            ) == nil
        )
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 104.5,
                rowFrames: frames,
                orderedSections: sections,
                draggingSection: .toneCurve
            ) == nil
        )

        // Expanded tall row still targets dividers cleanly above and below it.
        let expandedFrames: [DevelopPanelSection: CGRect] = [
            .color: CGRect(x: 0, y: 0, width: 400, height: 34),       // midY = 17
            .exposure: CGRect(x: 0, y: 35, width: 400, height: 160),  // midY = 115
            .detail: CGRect(x: 0, y: 196, width: 400, height: 34),    // midY = 213
            .toneCurve: CGRect(x: 0, y: 231, width: 400, height: 34)  // midY = 248
        ]
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 34.5,
                rowFrames: expandedFrames,
                orderedSections: sections,
                draggingSection: .toneCurve
            ) == 1
        )
        #expect(
            SettingsViewModel.developSectionDropInsertionIndex(
                forY: 195.5,
                rowFrames: expandedFrames,
                orderedSections: sections,
                draggingSection: .toneCurve
            ) == 2
        )
    }
}
