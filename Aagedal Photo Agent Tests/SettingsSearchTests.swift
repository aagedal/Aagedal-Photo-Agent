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
    }
}
