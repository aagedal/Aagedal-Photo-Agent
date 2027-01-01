import SwiftUI

struct OpenSettingsDestinationAction: Equatable {
    private let ownerID: ObjectIdentifier
    private let action: @MainActor (SettingsDestination) -> Void

    init(owner: AnyObject, action: @escaping @MainActor (SettingsDestination) -> Void) {
        self.ownerID = ObjectIdentifier(owner)
        self.action = action
    }

    @MainActor
    func callAsFunction(_ destination: SettingsDestination) {
        action(destination)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ownerID == rhs.ownerID
    }
}

extension EnvironmentValues {
    /// Opens Settings at a pane. Provided by the main window; nil elsewhere, where callers
    /// omit their "Open Settings" buttons.
    @Entry var openSettingsDestination: OpenSettingsDestinationAction? = nil
}
import AppKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @State private var nativeInvocation = AutomationNativeInvocationController.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(AppCommandRouter.self) private var commandRouter
    @Environment(KnownPeopleInterchangeController.self) private var interchangeController
    @State private var settingsViewModel: SettingsViewModel
    @AppStorage(UserDefaultsKeys.creatorInitials) private var creatorInitials = ""
    @State private var variableAffixRules: [VariableAffixRule] = VariableAffixSettingsStore.loadRules()
    @AppStorage(UserDefaultsKeys.captionDirectionPhrase) private var captionDirectionPhrase = ""
    @AppStorage(UserDefaultsKeys.captionNameConjunction) private var captionNameConjunction = ""
    @AppStorage(UserDefaultsKeys.descriptionAssistantLanguage) private var captionLanguage: DescriptionAssistantLanguage = .systemDefault()
    @State private var variableListSeparators: VariableListSeparatorSettings = VariableListSeparatorSettingsStore.load()
    @State private var ftpViewModel = FTPViewModel()
    @AppStorage(UserDefaultsKeys.ftpAlwaysRenderRAW) private var ftpAlwaysRenderRAW = true
    @State private var aiMaskModels = AIMaskModelManager.shared
    @AppStorage(UserDefaultsKeys.knownPeopleRetainUpgradeSources) private var retainKnownPeopleUpgradeSources = false
    @State private var templateViewModel: TemplateViewModel
    @State private var developTemplateViewModel: DevelopTemplateViewModel
    @State private var selectedTemplateKind: TemplateKind = .metadata
    @StateObject private var sparkle = SparkleUpdaterService.shared
    @StateObject private var auraFaceComponent = AuraFaceComponentManager.shared
    @State private var showAuraFaceDownloadConfirmation = false
    @State private var showAuraFaceRemovalConfirmation = false

    // Known People state
    @State private var interchangePresenterID = UUID()
    /// Nil until the first off-main count finishes; the tab shows "Loading…" meanwhile.
    @State private var knownPeopleStats: (peopleCount: Int, embeddingCount: Int)?
    @State private var upgradeSourceInventory: KnownPeopleUpgradeSourceInventory?
    @State private var isLegacyImporting = false
    @State private var isLegacyExporting = false
    @State private var isClearingKnownPeople = false
    @State private var knownPeopleClearNoticeID: UUID?
    @State private var showClearConfirmation = false
    @State private var showUpgradeSourceClearConfirmation = false
    @State private var showCropSyncConsentConfirmation = false
    @State private var isClearingUpgradeSources = false
    @State private var knownPeopleMessage: String?
    @State private var knownPeopleDataSummary = KnownPeopleDataSummary(
        peopleCount: 0,
        sampleCount: 0,
        storedBytes: nil,
        syncEnabled: false
    )
    @State private var knownPeopleDataSummaryTask: Task<Void, Never>?
    @State private var knownPeopleDataSummaryRequestID: UUID?
    @State private var showKnownPeopleDisclosure = false
    @State private var pendingKnownPeopleSyncRequest: KnownPeopleSyncRequest?

    // Approved Keywords state
    @State private var approvedKeywordsErrorMessage: String?
    @State private var approvedKeywordsImportTask: Task<Void, Never>?
    @State private var approvedKeywordsImportRequestID: UUID?
    @State private var editingApprovedKeywords = false
    @State private var showClearApprovedKeywordsConfirmation = false
    @State private var pendingApprovedKeywordsImportURL: URL?

    // Person Names state
    @State private var structuredPersonShownErrorMessage: String?
    @State private var structuredPersonShownReloadTrigger = 0
    @State private var structuredPersonShownHasUnsavedChanges = false
    @State private var showClearStructuredPersonShownConfirmation = false
    @AppStorage(UserDefaultsKeys.browserAlwaysShowSubfolders) private var browserAlwaysShowSubfolders = false
    @AppStorage(UserDefaultsKeys.structuredPersonShownCategoriesAsKeywords) private var structuredPersonShownCategoriesAsKeywords = false

    enum MetadataSettingsSubtab: String, CaseIterable, Identifiable {
        case general
        case fields
        case variables

        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .fields: String(localized: "Metadata Fields")
            case .variables: String(localized: "Variables")
            }
        }
    }

    enum KeywordsSettingsSubtab: String, CaseIterable, Identifiable {
        case structured
        case approved
        case backup

        var id: String { rawValue }
        var title: String {
            switch self {
            case .structured: String(localized: "Structured Keywords")
            case .approved: String(localized: "Approved Keywords")
            case .backup: String(localized: "Import & Backup")
            }
        }
    }

    enum DevelopSettingsSubtab: String, CaseIterable, Identifiable {
        case sliders
        case maskingModels

        var id: String { rawValue }
        var title: String {
            switch self {
            case .sliders: String(localized: "Sliders")
            case .maskingModels: String(localized: "Masking Models")
            }
        }
    }

    @State private var developSubtab: DevelopSettingsSubtab = .sliders
    @State private var draggingDevelopSection: DevelopPanelSection?
    @State private var developDragOffsetY: CGFloat = 0
    @State private var developDropInsertionIndex: Int?
    @GestureState private var isDevelopSectionDragging = false
    @State private var developRowFrames: [DevelopPanelSection: CGRect] = [:]
    @State private var expandedDevelopSections: Set<DevelopPanelSection> = []
    @State private var metadataSubtab: MetadataSettingsSubtab = .general
    @State private var keywordsSubtab: KeywordsSettingsSubtab = .structured

    // Quick Lists state
    @State private var editingQuickList: QuickListType?
    /// Import/export outcome per tab, so a Keywords result never shows on Quick Lists.
    @State private var keywordListsArchiveStatus: ListArchiveStatus?
    @State private var quickListsArchiveStatus: ListArchiveStatus?
    @State private var showingExportSheet = false
    @State private var importSource: ImportSource?
    @State private var showingBackupsSheet = false

    private struct ListArchiveStatus {
        let text: String
        let isError: Bool

        enum Action { case importing, exporting }

        init(_ result: Result<Int, Error>, action: Action) {
            switch result {
            case .success(let count):
                switch (action, count == 1) {
                case (.exporting, true): text = String(localized: "Exported 1 list")
                case (.exporting, false): text = String(localized: "Exported \(count) lists")
                case (.importing, true): text = String(localized: "Imported 1 list")
                case (.importing, false): text = String(localized: "Imported \(count) lists")
                }
                isError = false
            case .failure(let error):
                switch action {
                case .exporting: text = String(localized: "Export failed: \(error.localizedDescription)")
                case .importing: text = String(localized: "Import failed: \(error.localizedDescription)")
                }
                isError = true
            }
        }
    }

    /// Wrapper so we can drive `.sheet(item:)` from a URL, which is not
    /// Identifiable on its own.
    private struct ImportSource: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    init(settingsViewModel: SettingsViewModel) {
        _settingsViewModel = State(initialValue: settingsViewModel)
        // Reuse the existing opt-in smoke-test root so native editor/recovery
        // validation cannot touch the user's template library.
        let testRoot = UITestLaunchConfiguration.current.templateRootURL
        _templateViewModel = State(initialValue: TemplateViewModel(
            storage: TemplateStorageService(directoryURL: testRoot)
        ))
        _developTemplateViewModel = State(initialValue: DevelopTemplateViewModel(
            storage: DevelopTemplateStorageService(directoryURL: testRoot?.appendingPathComponent("Develop"))
        ))
    }

    private enum TemplateKind: String, CaseIterable, Identifiable {
        case metadata = "Metadata"
        case develop = "Develop"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .metadata: String(localized: "Metadata")
            case .develop: String(localized: "Develop")
            }
        }
    }

    private enum KnownPeopleSyncRequest {
        case knownPeopleOnly
        case allCategories
        case replaceCloudWithKnownPeople
        case replaceCloudWithAllCategories

        var replacesCloudLibrary: Bool {
            switch self {
            case .replaceCloudWithKnownPeople, .replaceCloudWithAllCategories: true
            case .knownPeopleOnly, .allCategories: false
            }
        }
    }

    // MARK: - Sidebar Sections

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general
        case rawDecoding
        case transcription
        case descriptionAssistant
        case descriptionModels
        case developControls
        case metadata
        case keywordLists
        case structuredPersonShown
        case quickLists
        case faceRecognition
        case knownPeople
        case teams
        case events
        case locations
        case format
        case templates
        case watermarks
        case ftp
        case signing
        case sync
        case updates
        case webDownloads
        case automation
        case licenses

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return String(localized: "General")
            case .transcription: return String(localized: "Transcription")
            case .descriptionAssistant: return String(localized: "Description Assistant")
            case .descriptionModels: return String(localized: "Description Models")
            case .rawDecoding: return String(localized: "RAW Decoding")
            case .developControls: return String(localized: "Develop")
            case .metadata: return String(localized: "Metadata")
            case .keywordLists: return String(localized: "Keywords")
            case .structuredPersonShown: return String(localized: "Person Names")
            case .quickLists: return String(localized: "Quick Lists")
            case .faceRecognition: return String(localized: "Face Recognition")
            case .knownPeople: return String(localized: "Known People")
            case .teams: return String(localized: "Teams")
            case .events: return String(localized: "Events")
            case .locations: return String(localized: "Locations")
            case .format: return String(localized: "Format")
            case .templates: return String(localized: "Templates")
            case .watermarks: return String(localized: "Watermarks")
            case .ftp: return "FTP"
            case .signing: return String(localized: "Signing")
            case .sync: return String(localized: "iCloud Sync")
            case .webDownloads: return String(localized: "Web Downloads")
            case .updates: return String(localized: "Updates")
            case .automation: return String(localized: "Automation")
            case .licenses: return String(localized: "Licenses")
            }
        }

        /// Search terms in the UI language. The literals below are the English keys of visible
        /// labels, so each resolves through the string catalog at runtime; English still matches
        /// (see `matches(_:)`), so an English query keeps working in a localized UI.
        var searchTerms: [String] {
            Self.localizedTerms(englishSearchTerms)
        }

        /// Resolves English label keys through the app's string catalog.
        static func localizedTerms(_ terms: [String]) -> [String] {
            terms.map { Bundle.main.localizedString(forKey: $0, value: $0, table: nil) }
        }

        /// English keys plus their translations, for subtab routing.
        static func bilingualTerms(_ terms: [String]) -> [String] {
            let localized = localizedTerms(terms)
            return localized == terms ? terms : terms + localized
        }

        /// Search only built-in labels; never inspect private libraries or saved credentials.
        private var englishSearchTerms: [String] {
            switch self {
            case .general: ["Language", "App Language", "External Editor", "Open in Editor", "Command+E", "Default Editor", "Browser", "File visibility", "Always show sub-folders in browser", "Sub-folders", "Preview", "Always show original thumbnails", "Content Search", "Image Content", "Describe the photo", "MobileCLIP", "Query language"]
            case .rawDecoding: ["Decode Profile", "Dynamic Range", "Render RAW images as HDR", "Apple RAW Decoder", "Decoder version"]
            case .transcription: ["Transcription provider", "Apple Speech", "Speech language", "Voice memo", "Whisper model", "Download models", "Remove Downloaded Model", "Custom FFmpeg Whisper", "Transcription language", "Translate speech into English", "Request GPU acceleration"]
            case .descriptionAssistant: ["AI caption", "Local language model", "Description generation", "Description Model", "Provider", "Installed model", "Description Presets", "Preset name", "Model setup", "GPU acceleration"]
            case .descriptionModels: ["Download models", "Local language model", "GGUF", "MLX folder", "Models Already on This Mac", "Remove Downloaded Model"] + DescriptionAssistantDownloadModel.allCases.map(\.title)
            case .developControls:
                Self.developSlidersSubtabTerms + (AIMaskEngine.samExperimentEnabled ? Self.developMaskingModelsSubtabTerms : [])
            case .metadata: ["Multi-Select Behavior", "Visible and required fields", "Write Behavior", "Simple", "Professional", "Custom", "Standard Images", "RAW Images", "XMP sidecars", "C2PA-Protected Images", "Color Labels", "Label names", "Photo Mechanic", "Adobe Bridge", "Variable Processing", "Initials", "List Variable Separators", "Left-to-Right Names", "From left", "Fra venstre", "Phrase", "Separator", "Before last item", "Title After", "Conditional Prefixes", "Conditional Suffixes", "Prefix", "Suffix", "Reverse Geocoding", "Place-name language", "Work offline", "Metadata Fields", "Headline minimum length", "Description minimum length", "Reset Layout to Defaults"] + MetadataFieldID.userSelectable.map(\.displayName) + StructuredEditorialSection.allCases.map(\.displayName)
            case .keywordLists: Self.structuredKeywordsSubtabTerms + Self.approvedKeywordsSubtabTerms + Self.backupKeywordsSubtabTerms
            case .structuredPersonShown: ["Person Names", "Person Shown", "Title", "Add category names as keywords", "Alternate spellings", "Related keywords", "Import from File", "Export to File", "Clear"]
            case .quickLists: ["Quick Lists", "Metadata autocomplete", "Import / Export"]
            case .faceRecognition:
                (AuraFaceComponentManager.shared.source == .bundled
                    ? ["AuraFace Model"]
                    : ["AuraFace Model", "Download model"])
                    + ["Detection", "Scan Mode", "Fast", "Thorough", "Min Detection Confidence", "Min Face Size", "Sports Tagging", "Folder Face Data", "Auto-delete face data"]
            case .knownPeople: ["Known People Database", "People Library", "Auto-match Min Confidence", "Import / Export", "Clear Database", "Future Face Model Upgrades", "Keep reusable face crops", "Data Management", "Stored size", "Privacy"]
            case .teams: ["Sports Tagging", "Team roster", "Players", "Jersey numbers", "Team colors", "Import / Export"]
            case .events: ["Guest list", "Guests", "Red Carpet", "Premiere", "Awards", "Gala", "Festival", "Duplicate as Next Edition", "Paste Guests…"]
            case .locations: ["Export Location", "Save Exported Files", "Sub-folder Name", "RAW Archive Location", "Save RAW Archives", "Main Ingest Folder", "Separate Archive Root"]
            case .format: Self.uniqued(["SDR Format", "HDR Format", "Default Format", "Quality", "Color Gamut", "Output Resolution", "Maximum Long Edge", "TIFF Options", "Compression"]
                + ExportFormatSDR.allCases.map(\.displayName)
                + ExportFormatHDR.allCases.map(\.displayName)
                + TargetColorGamut.allCases.map(\.displayName))
            case .templates: ["Storage", "Templates folder", "Choose folder", "iCloud Drive", "Template Type", "Metadata templates", "Develop templates", "Import / Export", "Export All", "Move to Trash"]
            case .watermarks: ["Watermark image", "PNG watermark", "Text watermark", "Create Text", "Default Placement", "Dimension", "Width", "Height", "Size", "Margin", "Percent", "Pixels"]
            case .ftp: ["FTP connections", "Server", "Upload", "Credentials", "Always render RAW files to JPEG before upload"]
            case .signing: ["Signing Certificate", "C2PA", "Content Credentials", "Claim Defaults", "Default Author", "Signer Trust", "Identity"]
            case .sync: ["Sync everything", "App preferences", "Keyword lists", "Templates", "Known People database", "Teams", "Watermarks", "iCloud Drive"]
            case .updates: ["Current Version", "Automatic Updates", "Automatically check for updates", "Check frequency"]
            case .webDownloads: ["Web Download Tools", "gallery-dl", "yt-dlp", "Instagram and X post import", "Check for Updates", "Update Packages", "Restore Bundled Versions"]
            case .automation: ["Local MCP Server", "Allow team creation", "Authorized Folders", "Client Setup", "Proofreading Plan Review", "Transcription Intent Review", "Operation History", "Develop Template Review", "Prepare Develop Review", "Develop Capture History", "Review Cancelled Capture Cleanup", "Retire Cancelled Captures", "Develop Batch Recovery", "Face Scan Receipts", "Interrupted XMP Publication", "Privacy and activity", "Codex"]
            case .licenses: ["Third-party licenses", "Open source", "Acknowledgments"]
            }
        }

        /// Format names repeat across the SDR and HDR pickers; list each match hint once.
        private static func uniqued(_ terms: [String]) -> [String] {
            var seen = Set<String>()
            return terms.filter { seen.insert($0).inserted }
        }

        private static func tokens(for query: String) -> [String] {
            query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }

        func matches(_ query: String) -> Bool {
            let searchableText = ([title] + searchTerms + englishSearchTerms).joined(separator: " ")
            return Self.tokens(for: query).allSatisfy {
                searchableText.localizedStandardContains($0)
            }
        }

        func matchingTerms(for query: String) -> [String] {
            let tokens = Self.tokens(for: query)
            guard !tokens.isEmpty,
                  !tokens.allSatisfy({ title.localizedStandardContains($0) }) else { return [] }
            return zip(searchTerms, englishSearchTerms).filter { localized, english in
                tokens.contains { localized.localizedStandardContains($0) || english.localizedStandardContains($0) }
            }.map { $0.0 }
        }

        static func searchSelection(current: Self?, query: String) -> Self? {
            if let current, current.matches(query) { return current }
            return allCases.first { $0.matches(query) }
        }

        var icon: String {
            switch self {
            case .general: return "gear"
            case .transcription: return "waveform"
            case .descriptionAssistant: return "wand.and.stars"
            case .descriptionModels: return "arrow.down.circle"
            case .rawDecoding: return "camera.aperture"
            case .developControls: return "slider.horizontal.3"
            case .metadata: return "tag"
            case .keywordLists: return "list.bullet.rectangle"
            case .structuredPersonShown: return "person.text.rectangle"
            case .quickLists: return "bolt"
            case .faceRecognition: return "person.crop.rectangle.stack"
            case .knownPeople: return "person.crop.square"
            case .teams: return "tshirt"
            case .events: return "ticket"
            case .locations: return "folder"
            case .format: return "doc.richtext"
            case .templates: return "doc.on.clipboard"
            case .watermarks: return "seal"
            case .ftp: return "arrow.up.to.line"
            case .signing: return "signature"
            case .sync: return "icloud"
            case .webDownloads: return "arrow.down.circle"
            case .updates: return "arrow.triangle.2.circlepath"
            case .automation: return "terminal"
            case .licenses: return "doc.text"
            }
        }

        static let metadataFieldsSubtabTerms: [String] = [
            "Visible and required fields",
            "Metadata Fields",
            "Headline minimum length",
            "Description minimum length",
            "Reset Layout to Defaults"
        ] + MetadataFieldID.userSelectable.map(\.displayName) + StructuredEditorialSection.allCases.map(\.displayName)

        static let metadataVariablesSubtabTerms: [String] = [
            "Variables",
            "Variable Processing",
            "Initials",
            "Conditional Prefixes",
            "Conditional Suffixes",
            "Prefix",
            "Suffix",
            "List Variable Separators",
            "Left-to-Right Names",
            "From left",
            "Fra venstre",
            "Phrase",
            "Separator",
            "Before last item",
            "Title After"
        ]

        static let structuredKeywordsSubtabTerms: [String] = [
            "Structured Keywords",
            "Structured Keyword Lists",
            "IPTC Media Topics",
            "Automatically update IPTC Media Topics",
            "IPTC language",
            "My Keywords",
            "List & IPTC Options",
            "Active lists"
        ]

        static let approvedKeywordsSubtabTerms: [String] = [
            "Approved Keywords",
            "When typing a non-approved keyword",
            "Always allow keywords from a structured list"
        ]

        static let backupKeywordsSubtabTerms: [String] = [
            "Import & Backup",
            "Import / Export",
            "Restore from Backup",
            "Backup"
        ]

        private static let developSlidersSubtabTerms: [String] = [
            "Sliders", "Develop Controls", "Develop Sliders", "Exposure", "White balance", "Crop",
            "Show All", "Reset Order",
        ] + DevelopPanelSection.allCases.map(\.title) + DevelopSlider.allCases.map(\.displayName)

        private static let developMaskingModelsSubtabTerms: [String] = [
            "Masking Models", "AI Mask Models", "AI Mask Engine", "SAM 2.1", "SAM 2.1 Large",
            "Segment Anything", "BiRefNet", "BiRefNet Lite", "SkySeg", "Subject & Background",
            "Sky", "Object Selection", "Download All", "Remove All",
        ]

        static func recommendedDevelopSubtab(for query: String) -> DevelopSettingsSubtab {
            guard AIMaskEngine.samExperimentEnabled else { return .sliders }
            let tokens = normalizedQueryTokens(query, ignoring: ["develop"])
            guard !tokens.isEmpty else { return .sliders }
            let maskingScore = tokens.filter { token in
                bilingualTerms(developMaskingModelsSubtabTerms).contains { $0.localizedStandardContains(token) }
            }.count
            let slidersScore = tokens.filter { token in
                bilingualTerms(developSlidersSubtabTerms).contains { $0.localizedStandardContains(token) }
            }.count
            if maskingScore == tokens.count && maskingScore > slidersScore {
                return .maskingModels
            }
            if maskingScore > slidersScore {
                return .maskingModels
            }
            return .sliders
        }

        static func recommendedMetadataSubtab(for query: String) -> MetadataSettingsSubtab {
            let tokens = normalizedQueryTokens(query, ignoring: ["metadata"])
            guard !tokens.isEmpty else { return .general }
            let matchesVariables = tokens.allSatisfy { token in
                bilingualTerms(metadataVariablesSubtabTerms).contains { $0.localizedStandardContains(token) }
            }
            if matchesVariables {
                return .variables
            }
            let matchesFields = tokens.allSatisfy { token in
                bilingualTerms(metadataFieldsSubtabTerms).contains { $0.localizedStandardContains(token) }
            }
            return matchesFields ? .fields : .general
        }

        static func recommendedKeywordsSubtab(for query: String) -> KeywordsSettingsSubtab {
            let tokens = normalizedQueryTokens(query, ignoring: ["keywords", "keyword", "lists", "list"])
            guard !tokens.isEmpty else { return .structured }
            let approvedScore = tokens.filter { token in
                bilingualTerms(approvedKeywordsSubtabTerms).contains { $0.localizedStandardContains(token) }
            }.count
            let backupScore = tokens.filter { token in
                bilingualTerms(backupKeywordsSubtabTerms).contains { $0.localizedStandardContains(token) }
            }.count
            let structuredScore = tokens.filter { token in
                bilingualTerms(structuredKeywordsSubtabTerms).contains { $0.localizedStandardContains(token) }
            }.count
            if approvedScore == tokens.count && approvedScore > structuredScore {
                return .approved
            }
            if backupScore == tokens.count && backupScore > structuredScore {
                return .backup
            }
            if approvedScore > structuredScore && approvedScore >= backupScore {
                return .approved
            }
            if backupScore > structuredScore && backupScore > approvedScore {
                return .backup
            }
            return .structured
        }

        private static func normalizedQueryTokens(_ query: String, ignoring stopWords: Set<String>) -> [String] {
            let raw = query
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            let filtered = raw.filter { token in
                let lower = token.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                return lower != "&" && !stopWords.contains(lower)
            }
            return filtered.isEmpty ? raw : filtered
        }
    }

    @State private var selection: SettingsSection? = .general
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    private let sidebarGroups: [(title: String, sections: [SettingsSection])] = [
        (String(localized: "General", comment: "Settings sidebar group"),
         [.general, .rawDecoding, .transcription]
            + (DescriptionAssistantAvailability.isAvailable ? [.descriptionAssistant, .descriptionModels] : [])
            + [.developControls]),
        (String(localized: "Library & Metadata", comment: "Settings sidebar group"), [.metadata, .keywordLists, .structuredPersonShown, .quickLists, .templates, .watermarks]),
        (String(localized: "People and Groups", comment: "Settings sidebar group"), [.faceRecognition, .knownPeople, .teams, .events]),
        (String(localized: "Export & Publishing", comment: "Settings sidebar group"), [.locations, .format, .ftp, .webDownloads, .signing]),
        (String(localized: "Application", comment: "Settings sidebar group"), [.sync, .updates, .automation, .licenses])
    ]

    private var sidebarSelection: Binding<SettingsSection?> {
        Binding(
            get: { selection },
            set: { newSelection in
                // List can clear selection as filtered rows are replaced. Query
                // reconciliation owns the empty state; keep the chosen destination.
                if let newSelection {
                    selection = newSelection
                    syncSubtabForSearch(query: searchText, section: newSelection)
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search Settings", text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($isSearchFocused)
                        .accessibilityIdentifier("settingsSearchField")
                        .onExitCommand { searchText = "" }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            isSearchFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear settings search")
                    }
                }
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(10)

                List(selection: sidebarSelection) {
                    ForEach(sidebarGroups, id: \.title) { group in
                        let matches = group.sections.filter { $0.matches(searchText) }
                        if !matches.isEmpty {
                            Section(group.title) {
                                ForEach(matches) { section in row(section) }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            if let section = SettingsSection.searchSelection(current: selection, query: searchText) {
                detailView(for: section)
            } else {
                ContentUnavailableView.search(text: searchText)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("settingsSearchEmptyState")
            }
        }
        .onChange(of: searchText) { _, query in
            let nextSelection = SettingsSection.searchSelection(current: selection, query: query)
            selection = nextSelection
            syncSubtabForSearch(query: query, section: nextSelection)
        }
        .background {
            Button("Search Settings") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
        .navigationSplitViewStyle(.balanced)
        .frame(
            minWidth: SettingsWindowResizability.minContentSize.width,
            idealWidth: 760,
            maxWidth: .infinity,
            minHeight: SettingsWindowResizability.minContentSize.height,
            idealHeight: 620,
            maxHeight: .infinity
        )
        .background(SettingsWindowResizabilityEnabler())
        .onAppear {
            applyRequestedDestination()
            if nativeInvocation.pendingReview != nil
                || nativeInvocation.pendingFaceReview != nil
                || nativeInvocation.pendingAutoDraftReview != nil
                || nativeInvocation.pendingIngestReview != nil
                || nativeInvocation.pendingExportReview != nil {
                showDestination(.automation)
            }
            ftpViewModel.loadConnections()
            templateViewModel.loadTemplates()
            developTemplateViewModel.loadTemplates()
            ICloudSyncCoordinator.shared.refreshICloudAvailability()
        }
        .onDisappear {
            cancelApprovedKeywordsImport()
        }
        .onChange(of: settingsViewModel.requestedDestination) { _, _ in
            applyRequestedDestination()
        }
        .onChange(of: nativeInvocation.pendingReview?.id) { _, id in
            if id != nil { showDestination(.automation) }
        }
        .onChange(of: nativeInvocation.pendingFaceReview?.id) { _, id in
            if id != nil { showDestination(.automation) }
        }
        .onChange(of: nativeInvocation.pendingAutoDraftReview?.id) { _, id in
            if id != nil { showDestination(.automation) }
        }
        .onChange(of: nativeInvocation.pendingIngestReview?.id) { _, id in
            if id != nil { showDestination(.automation) }
        }
        .onChange(of: nativeInvocation.pendingExportReview?.id) { _, id in
            if id != nil { showDestination(.automation) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .templatesStorageDidChange)) { _ in
            templateViewModel.loadTemplates()
            developTemplateViewModel.loadTemplates()
        }
        .onReceive(NotificationCenter.default.publisher(for: .knownPeopleDatabaseDidChange)) { _ in
            refreshKnownPeopleStats()
        }
        .onChange(of: interchangeController.isBusy) { wasBusy, isBusy in
            if wasBusy && !isBusy { refreshKnownPeopleStats() }
        }
        .knownPeopleInterchangePresentation(presenterID: interchangePresenterID)
        .sheet(isPresented: $showKnownPeopleDisclosure) {
            KnownPeoplePrivacyDisclosureView {
                KnownPeoplePrivacyLifecycle.acknowledgeDisclosure()
                showKnownPeopleDisclosure = false
            }
            .interactiveDismissDisabled()
        }
    }

    private func applyRequestedDestination() {
        guard let destination = settingsViewModel.requestedDestination else { return }
        switch destination {
        case .general: showDestination(.general)
        case .metadata: showDestination(.metadata)
        case .metadataFields:
            metadataSubtab = .fields
            showDestination(.metadata)
        case .metadataTemplates:
            selectedTemplateKind = .metadata
            showDestination(.templates)
        case .developTemplates:
            selectedTemplateKind = .develop
            showDestination(.templates)
        case .structuredPersonShown(let request):
            settingsViewModel.pendingStructuredPersonShownRequest = request
            showDestination(.structuredPersonShown)
        case .structuredKeywords(let listID, let request):
            keywordsSubtab = .structured
            settingsViewModel.pendingStructuredKeywordsListID = listID
            settingsViewModel.pendingStructuredKeywordsRequest = request
            showDestination(.keywordLists)
        case .approvedKeywords:
            keywordsSubtab = .approved
            showDestination(.keywordLists)
        case .faceRecognition: showDestination(.faceRecognition)
        case .transcription: showDestination(.transcription)
        case .descriptionAssistant: showDestination(.descriptionAssistant)
        case .descriptionModels: showDestination(.descriptionModels)
        case .watermarks: showDestination(.watermarks)
        case .signing: showDestination(.signing)
        }
        settingsViewModel.requestedDestination = nil
    }

    private func showDestination(_ section: SettingsSection) {
        searchText = ""
        selection = section
        isSearchFocused = false
    }

    @ViewBuilder
    private func row(_ section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(section.title, systemImage: section.icon)
            let hints = section.matchingTerms(for: searchText)
            if !hints.isEmpty {
                Text(hints.prefix(2).joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .tag(section)
        .accessibilityIdentifier("settingsCategory-\(section.rawValue)")
    }

    private func developSliderVisibilityBinding(_ slider: DevelopSlider) -> Binding<Bool> {
        Binding(
            get: { settingsViewModel.isDevelopSliderVisible(slider) },
            set: { settingsViewModel.setDevelopSlider(slider, visible: $0) }
        )
    }

    private func developPanelSectionVisibilityBinding(
        _ section: DevelopPanelSection
    ) -> Binding<Bool> {
        Binding(
            get: { settingsViewModel.isDevelopPanelSectionVisible(section) },
            set: { settingsViewModel.setDevelopPanelSection(section, visible: $0) }
        )
    }

    @ViewBuilder
    private func detailView(for section: SettingsSection) -> some View {
        switch section {
        case .transcription: TranscriptionSettingsView()
        case .descriptionAssistant: Form { DescriptionAssistantModelSetupView() }.formStyle(.grouped)
        case .descriptionModels: DescriptionAssistantModelDownloadsView()
        case .webDownloads: WebDownloadsSettingsView()
        case .general: generalTab
        case .rawDecoding: rawDecodingTab
        case .developControls: developControlsTab
        case .metadata: metadataTab
        case .keywordLists: keywordsTab
        case .structuredPersonShown: structuredPersonShownTab
        case .quickLists: quickListsTab
        case .faceRecognition: faceRecognitionTab
        case .knownPeople: knownPeopleTab
        case .teams: teamsTab
        case .events: eventsTab
        case .locations: locationsTab
        case .format: formatTab
        case .templates: templatesTab
        case .watermarks: watermarksTab
        case .ftp: ftpTab
        case .signing: signingTab
        case .sync: syncTab
        case .updates: updatesTab
        case .automation: AutomationSettingsView()
        case .licenses: LicensesSettingsView()
        }
    }

    // MARK: - General Tab

    /// The Open in Editor shortcut is remappable in Shortcuts; name the current key.
    private var openInEditorPickerTitle: String {
        guard let chord = KeyboardShortcutProfileRegistry.shared.selectedProfile.chord(for: .openInEditor) else {
            return String(localized: "Open in Editor")
        }
        return String(localized: "Open in Editor (\(chord.displayName))")
    }

    @ViewBuilder
    private var generalTab: some View {
        Form {
            AppLanguageSection()

            Section("External Editor") {
                Picker(openInEditorPickerTitle, selection: $settingsViewModel.defaultEditDestination) {
                    ForEach(DefaultEditDestination.allCases) { destination in
                        Text(destination.displayName).tag(destination)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Default Editor", selection: $settingsViewModel.defaultExternalEditor) {
                    Text("Not set").tag("")
                    if !settingsViewModel.detectedEditors.isEmpty {
                        Divider()
                        ForEach(settingsViewModel.detectedEditors) { editor in
                            Text(editor.name).tag(editor.path)
                        }
                    }
                    if !settingsViewModel.defaultExternalEditor.isEmpty,
                       !settingsViewModel.detectedEditors.contains(where: { $0.path == settingsViewModel.defaultExternalEditor }) {
                        Divider()
                        Text(settingsViewModel.defaultExternalEditorName).tag(settingsViewModel.defaultExternalEditor)
                    }
                }
                .disabled(settingsViewModel.defaultEditDestination == .internalEditor)
                HStack {
                    Spacer()
                    Button("Browse...") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.allowsMultipleSelection = false
                        panel.allowedContentTypes = [.application]
                        if panel.runModal() == .OK, let url = panel.url {
                            settingsViewModel.defaultExternalEditor = url.path
                        }
                    }
                }
                .disabled(settingsViewModel.defaultEditDestination == .internalEditor)
            }

            Section("Browser") {
                Picker("Show", selection: $settingsViewModel.fileVisibility) {
                    ForEach(BrowserFileVisibility.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                }
                Text("Media includes photos, Photoshop documents (PSD/PSB), and videos. Other files appear with their system icon.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Always show sub-folders in browser", isOn: $browserAlwaysShowSubfolders)
                Text("Shows a sub-folder strip above the image grid whenever the open folder contains sub-folders. When off, sub-folders are still suggested whenever an open folder has no images.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Preview") {
                Toggle("Always show original thumbnails", isOn: $settingsViewModel.showOriginalThumbnails)
                Text("When enabled, browser thumbnails always show the original image without develop edits. Edited thumbnails are still rendered in the background for quick toggling.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ContentSearchSettingsSection()
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Develop Tab

    @ViewBuilder
    private var developControlsTab: some View {
        VStack(spacing: 0) {
            if AIMaskEngine.samExperimentEnabled {
                HStack {
                    Spacer()
                    Picker("Develop Settings", selection: $developSubtab) {
                        ForEach(DevelopSettingsSubtab.allCases) { subtab in
                            Text(subtab.title).tag(subtab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 300)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()
            }

            switch AIMaskEngine.samExperimentEnabled ? developSubtab : .sliders {
            case .sliders:
                developSlidersForm
            case .maskingModels:
                developMaskingModelsForm
            }
        }
    }

    @ViewBuilder
    private var developSlidersForm: some View {
        Form {
            Section("Develop Controls") {
                Text("Arrange the Global Develop sections and choose which optional controls they contain. Drag rows or use the move buttons to reorder, and expand a section to edit individual controls. Exposure, white balance, and Crop always remain available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                let orderedSections = settingsViewModel.developSectionOrder
                developSectionReorderList(orderedSections: orderedSections)

                HStack {
                    Spacer()
                    Button("Show All") {
                        settingsViewModel.hiddenDevelopSliders.removeAll()
                    }
                    .disabled(settingsViewModel.hiddenDevelopSliders.isEmpty)

                    Button("Reset Order") {
                        settingsViewModel.resetDevelopSectionOrder()
                    }
                    .disabled(
                        settingsViewModel.developSectionOrder == DevelopPanelSection.defaultOrder
                    )
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onDisappear {
            draggingDevelopSection = nil
            developDragOffsetY = 0
            developDropInsertionIndex = nil
        }
        .onChange(of: isDevelopSectionDragging) { _, active in
            if !active, draggingDevelopSection != nil {
                withAnimation(.easeInOut(duration: 0.16)) {
                    draggingDevelopSection = nil
                    developDragOffsetY = 0
                    developDropInsertionIndex = nil
                }
            }
        }
    }

    @ViewBuilder
    private var developMaskingModelsForm: some View {
        Form {
            aiMaskEngineSection
        }
        .formStyle(.grouped)
        .padding()
    }

    private var aiMaskEngineSection: some View {
        Section("AI Mask Models") {
            Text("Apple Vision is built in for Subject, Background, Person, and Object masks. Download these optional open-source Core ML models on demand for high-resolution hair edges, one-click Sky masking, and click/drag-box Object selection. Saved masks are engine-agnostic.")
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent("Optional Models") {
                HStack(spacing: 8) {
                    if aiMaskModels.anyDownloading {
                        Button("Cancel All") { aiMaskModels.cancelAll() }
                    } else if !aiMaskModels.allInstalled {
                        Button("Download All (\(aiMaskModels.missingDownloadSizeText))") {
                            aiMaskModels.downloadAll()
                        }
                    }
                    if aiMaskModels.anyInstalled && !aiMaskModels.anyDownloading {
                        Button("Remove All") { aiMaskModels.removeAll() }
                    }
                }
            }

            ForEach(AIMaskModelKind.allCases) { kind in
                aiMaskModelRow(for: kind)
            }

            Text("Models are downloaded directly from Hugging Face and verified against pinned SHA-256 checksums. The first mask after download compiles for the Neural Engine and may take a few seconds.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func aiMaskModelRow(for kind: AIMaskModelKind) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                switch aiMaskModels.state(for: kind) {
                case .notInstalled:
                    Button("Download (\(kind.downloadSizeText))") {
                        aiMaskModels.download(kind)
                    }
                case .downloading(let fraction):
                    HStack(spacing: 8) {
                        ProgressView(value: fraction).frame(width: 120)
                        Button("Cancel") { aiMaskModels.cancel(kind) }
                    }
                case .installed:
                    HStack(spacing: 8) {
                        Label("Installed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Button("Remove") { aiMaskModels.remove(kind) }
                    }
                case .failed:
                    Button("Try Again") { aiMaskModels.download(kind) }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title)
                    Text("\(kind.modelTitle) · \(kind.licenseName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(kind.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            if case .failed(let message) = aiMaskModels.state(for: kind) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    nonisolated private static let developReorderCoordinateSpace = "developControlsReorderList"

    @ViewBuilder
    private func developSectionReorderList(
        orderedSections: [DevelopPanelSection]
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(orderedSections.enumerated()), id: \.element) { index, section in
                let isDragging = draggingDevelopSection == section
                developControlsRow(section, at: index, totalCount: orderedSections.count, orderedSections: orderedSections)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.developReorderCoordinateSpace))
                    } action: { newFrame in
                        if draggingDevelopSection == nil {
                            developRowFrames[section] = newFrame
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isDragging ? Color(nsColor: .controlBackgroundColor).opacity(0.95) : Color.clear)
                            .shadow(color: isDragging ? .black.opacity(0.18) : .clear, radius: 6, y: 2)
                    )
                    .opacity(isDragging ? 0.92 : 1)
                    .offset(y: isDragging ? developDragOffsetY : 0)
                    .zIndex(isDragging ? 10 : 0)

                if index < orderedSections.count - 1 {
                    Divider()
                        .overlay {
                            if developDropInsertionIndex == index + 1 {
                                DevelopSectionInsertionIndicator()
                            }
                        }
                }
            }
        }
        .overlay(alignment: .top) {
            if developDropInsertionIndex == 0 {
                DevelopSectionInsertionIndicator()
            }
        }
        .overlay(alignment: .bottom) {
            if developDropInsertionIndex == orderedSections.count {
                DevelopSectionInsertionIndicator()
            }
        }
        .coordinateSpace(name: Self.developReorderCoordinateSpace)
    }

    private func developRowDragGesture(
        for section: DevelopPanelSection,
        orderedSections: [DevelopPanelSection]
    ) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.developReorderCoordinateSpace))
            .updating($isDevelopSectionDragging) { _, state, _ in
                state = true
            }
            .onChanged { value in
                if draggingDevelopSection != section {
                    draggingDevelopSection = section
                }
                developDragOffsetY = value.translation.height
                developDropInsertionIndex = SettingsViewModel.developSectionDropInsertionIndex(
                    forY: value.location.y,
                    rowFrames: developRowFrames,
                    orderedSections: orderedSections,
                    draggingSection: section
                )
            }
            .onEnded { value in
                let targetSlot = SettingsViewModel.developSectionDropInsertionIndex(
                    forY: value.location.y,
                    rowFrames: developRowFrames,
                    orderedSections: orderedSections,
                    draggingSection: section
                )
                withAnimation(.easeInOut(duration: 0.16)) {
                    if let targetSlot {
                        settingsViewModel.moveDevelopSection(section, toInsertionIndex: targetSlot)
                    }
                    draggingDevelopSection = nil
                    developDragOffsetY = 0
                    developDropInsertionIndex = nil
                }
            }
    }

    @ViewBuilder
    private func developControlsRow(
        _ section: DevelopPanelSection,
        at index: Int,
        totalCount: Int,
        orderedSections: [DevelopPanelSection]
    ) -> some View {
        let isExpandable = section.optionalSliders.count > 1 || !section.alwaysVisibleControlNames.isEmpty
        let isExpanded = isExpandable && expandedDevelopSections.contains(section)
        let topPadding: CGFloat = index == 0 ? 6 : 8
        let bottomPadding: CGFloat = index == totalCount - 1 ? 6 : 8
        let dragGesture = developRowDragGesture(for: section, orderedSections: orderedSections)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(draggingDevelopSection == section ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .accessibilityHidden(true)
                    .gesture(dragGesture)

                if isExpandable {
                    Button {
                        if isExpanded {
                            expandedDevelopSections.remove(section)
                        } else {
                            expandedDevelopSections.insert(section)
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? String(localized: "Collapse \(section.title)") : String(localized: "Expand \(section.title)"))
                } else {
                    Color.clear
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                }

                if section.alwaysVisibleControlNames.isEmpty {
                    Toggle(
                        "",
                        isOn: developPanelSectionVisibilityBinding(section)
                    )
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .accessibilityLabel(section.title)
                    .help(
                        isExpandable
                            ? String(localized: "Show or hide every control in \(section.title)")
                            : String(localized: "Show or hide \(section.title)")
                    )

                    HStack(spacing: 0) {
                        Text(section.title)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(dragGesture)
                } else {
                    HStack(spacing: 6) {
                        Label(section.title, systemImage: "lock.fill")
                            .help("\(section.title) contains controls that are always shown")
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(dragGesture)
                }

                developSectionOrderButtons(section, at: index)
            }
            .padding(.top, topPadding)
            .padding(.bottom, isExpanded ? 6 : bottomPadding)
            .contentShape(Rectangle())
            .gesture(dragGesture)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if !section.alwaysVisibleControlNames.isEmpty {
                        Label {
                            HStack {
                                Text(section.alwaysVisibleControlNames.joined(separator: ", "))
                                Spacer()
                                Text("Always shown")
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }

                    ForEach(section.optionalSliders) { slider in
                        Toggle(
                            slider.displayName,
                            isOn: developSliderVisibilityBinding(slider)
                        )
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(.leading, 44)
                .padding(.top, 2)
                .padding(.bottom, bottomPadding)
            }
        }
    }

    @ViewBuilder
    private func developSectionOrderButtons(
        _ section: DevelopPanelSection,
        at index: Int
    ) -> some View {
        Button {
            settingsViewModel.moveDevelopSection(section, by: -1)
        } label: {
            Image(systemName: "chevron.up")
        }
        .buttonStyle(.borderless)
        .disabled(index == 0)
        .help("Move \(section.title) up")
        .accessibilityLabel("Move \(section.title) up")

        Button {
            settingsViewModel.moveDevelopSection(section, by: 1)
        } label: {
            Image(systemName: "chevron.down")
        }
        .buttonStyle(.borderless)
        .disabled(index == settingsViewModel.developSectionOrder.count - 1)
        .help("Move \(section.title) down")
        .accessibilityLabel("Move \(section.title) down")
    }

    // MARK: - RAW Decoding Tab

    @ViewBuilder
    private var rawDecodingTab: some View {
        Form {
            Section("Decode Profile") {
                Picker("Profile", selection: $settingsViewModel.rawDecodeProfile) {
                    ForEach(RAWDecodeProfile.allCases) { profile in
                        Text(profile.title).tag(profile)
                    }
                }
                .pickerStyle(.segmented)

                Text(settingsViewModel.rawDecodeProfile.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Develop sliders are unaffected and start from this profile's baseline. Requires re-opening the folder or image to take effect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Dynamic Range") {
                Toggle("Render RAW images as HDR", isOn: $settingsViewModel.rawRenderAsHDR)
                Text("Display RAW files using Extended Dynamic Range. Requires re-opening the folder or image to take effect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Apple RAW Decoder") {
                Picker("Decoder", selection: $settingsViewModel.rawDecoderVersionPreference) {
                    ForEach(RAWDecoderVersionPreference.allCases) { preference in
                        Text(preference.title).tag(preference)
                    }
                }

                Text("Auto explicitly selects the newest decoder supported for each file, including RAW 9 on macOS 27 where supported. Choose Version 8 to retain the older processing. Unsupported selections fall back to Auto.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Applies to Apple sensor decoding in Develop and rendered previews/exports, not embedded camera JPEG previews. Restart the app after changing this setting to clear existing decoded images.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Face Recognition Tab

    @ViewBuilder
    private var faceRecognitionTab: some View {
        Form {
            Section("AuraFace Model") {
                Label(
                    auraFaceComponent.availability.title,
                    systemImage: auraFaceComponent.availability.isAvailable
                        ? "checkmark.circle.fill"
                        : "person.crop.circle.badge.exclamationmark"
                )
                Text(auraFaceComponent.availability.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                switch auraFaceComponent.source {
                case .bundled:
                    Text("AuraFace is included with this build, works offline, and cannot be removed separately. No download is required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .downloaded:
                    if auraFaceComponent.canRemove {
                        Text("Removing the downloaded AuraFace component disables face matching but does not delete your photos or Known People data. You can download it again later; face matching works offline while it is installed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Remove AuraFace…", role: .destructive) {
                            showAuraFaceRemovalConfirmation = true
                        }
                    }
                case .none:
                    if case .downloading(let progress) = auraFaceComponent.availability {
                        ProgressView(value: progress)
                            .accessibilityLabel("AuraFace download progress")
                    } else if auraFaceComponent.canDownload {
                        Text(FaceRecognitionModelAvailability.downloadExplanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Download AuraFace…") {
                            showAuraFaceDownloadConfirmation = true
                        }
                    }
                }

                if let error = auraFaceComponent.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Detection") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Scan Mode", selection: $settingsViewModel.faceTiledDetection) {
                        Text("Fast").tag(false)
                        Text("Thorough").tag(true)
                    }
                    .pickerStyle(.segmented)

                    Text(settingsViewModel.faceTiledDetection
                         ? String(localized: "Thorough scans overlapping image regions to find more small and off-angle faces in group photos.")
                         : String(localized: "Fast scans each photo once and is recommended for most shoots."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Min Detection Confidence")
                        Spacer()
                        Text(String(format: "%.2f", settingsViewModel.faceMinConfidence))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settingsViewModel.faceMinConfidence, in: 0.5...0.95, step: 0.01)
                        .accessibilityLabel("Min Detection Confidence")
                        .accessibilityValue(String(format: "%.2f", settingsViewModel.faceMinConfidence))
                    Text("Higher values filter out uncertain detections")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Min Face Size (pixels)")
                        Spacer()
                        Text("\(settingsViewModel.faceMinFaceSize)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { Double(settingsViewModel.faceMinFaceSize) },
                        set: { settingsViewModel.faceMinFaceSize = Int($0) }
                    ), in: 30...150, step: 5)
                    .accessibilityLabel("Min Face Size")
                    .accessibilityValue("\(settingsViewModel.faceMinFaceSize) pixels")
                    Text("Faces smaller than this will be ignored")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Changes apply to new scans. Use a full rescan to apply the selected mode to photos already scanned.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sports Tagging (Experimental)") {
                Text("Face scans skip jersey-number OCR. Turn on the jersey button next to Scan when you need sports tagging; it can also add numbers to faces you have already scanned. Detected numbers show in the full-screen face overlay (press F): orange beside a face, red for back-turned players.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Folder Face Data") {
                Picker("Auto-delete face data", selection: $settingsViewModel.faceCleanupPolicy) {
                    ForEach(FaceCleanupPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .alert("Download AuraFace?", isPresented: $showAuraFaceDownloadConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Download") {
                auraFaceComponent.downloadConfirmed()
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text(FaceRecognitionModelAvailability.downloadExplanation)
        }
        .alert("Remove AuraFace?", isPresented: $showAuraFaceRemovalConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                auraFaceComponent.removeConfirmed()
            }
        } message: {
            Text("The on-device model and its rollback copy will be removed. Your photos and Known People data are not deleted. Face matching will remain unavailable offline until you download the model again.")
        }
    }

    // MARK: - Known People Tab

    // MARK: - Teams Tab

    @ViewBuilder
    private var teamsTab: some View {
        TeamsLibraryContent()
    }

    // MARK: - Events Tab

    @ViewBuilder
    private var eventsTab: some View {
        EventsLibraryContent()
    }

    // MARK: - Watermarks Tab

    @ViewBuilder
    private var watermarksTab: some View {
        WatermarksLibraryContent()
    }

    @ViewBuilder
    private var knownPeopleTab: some View {
        Form {
            Section("Known People Database") {
                Text("After each scan, face groups are matched against your known people automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Group {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Auto-match Min Confidence")
                            Spacer()
                            Text(String(format: "%.2f", settingsViewModel.knownPeopleMinConfidence))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        // A candidate must already be closer than knownPeopleMatchThreshold
                        // (0.68), so every match scores above 0.32; lower values did nothing.
                        Slider(value: $settingsViewModel.knownPeopleMinConfidence, in: 0.32...0.65, step: 0.01)
                            .accessibilityLabel("Auto-match Min Confidence")
                            .accessibilityValue(String(format: "%.2f", settingsViewModel.knownPeopleMinConfidence))
                        Text("Lower values match more often; higher values reduce false matches.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent("Database") {
                        HStack {
                            if let knownPeopleStats {
                                Text(knownPeopleStats.peopleCount == 0
                                     ? String(localized: "Empty")
                                     : String(localized: "\(knownPeopleStats.peopleCount) people, \(knownPeopleStats.embeddingCount) samples"))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Loading…")
                                    .foregroundStyle(.secondary)
                            }

                            Button("Browse...") {
                                openWindow(id: KnownPeopleWindow.id)
                                NSApp.activate(ignoringOtherApps: true)
                            }
                            .disabled((knownPeopleStats?.peopleCount ?? 0) == 0)
                        }
                    }

                    HStack {
                        KnownPeopleInterchangeMenu(
                            presenterID: interchangePresenterID,
                            legacyImport: importLegacyKnownPeople,
                            legacyExport: exportLegacyKnownPeople
                        )
                        .disabled(isLegacyImporting || isLegacyExporting || isClearingKnownPeople)

                        if let request = interchangeController.activeRequest,
                           request.presenterID == interchangePresenterID {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("People Library operation in progress")
                            Button("Cancel") {
                                interchangeController.cancelActiveRequest()
                            }
                            .accessibilityIdentifier("known-people-cancel-interchange")
                        }

                        Spacer()

                        Button("Clear Database", role: .destructive) {
                            showClearConfirmation = true
                        }
                        .disabled(isLibraryOperationBusy || (knownPeopleStats?.peopleCount ?? 0) == 0)
                    }

                    Text("People Library import replaces the complete local library after confirmation. Legacy ZIP import only adds unseen UUIDs and does not restore renames or removals.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let message = knownPeopleMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }

            Section("Future Face Model Upgrades") {
                Toggle("Keep reusable face crops", isOn: Binding(
                    get: { retainKnownPeopleUpgradeSources },
                    set: { requested in
                        if requested {
                            if ICloudSyncCoordinator.shared.knownPeopleEnabled,
                               !KnownPeoplePrivacyLifecycle.hasConfirmedICloudTransfer() {
                                showCropSyncConsentConfirmation = true
                            } else {
                                retainKnownPeopleUpgradeSources = true
                            }
                        }
                        else { showUpgradeSourceClearConfirmation = true }
                    }
                ))
                .disabled(isClearingUpgradeSources)
                if retainKnownPeopleUpgradeSources,
                   ICloudSyncCoordinator.shared.knownPeopleEnabled,
                   !KnownPeoplePrivacyLifecycle.hasConfirmedICloudTransfer() {
                    Button("Confirm iCloud Crop Sync") {
                        showCropSyncConsentConfirmation = true
                    }
                    Text("When you turned on iCloud sync, you allowed face data and thumbnails, not reusable face crops. Crops won't upload until you confirm.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                LabeledContent("Saved face crops") {
                    if let upgradeSourceInventory, let knownPeopleStats {
                        Text("\(upgradeSourceInventory.retainedCount) of \(knownPeopleStats.embeddingCount) examples · \(ByteCountFormatter.string(fromByteCount: upgradeSourceInventory.retainedBytes, countStyle: .file))")
                            .monospacedDigit()
                    } else {
                        Text("Calculating…").foregroundStyle(.secondary)
                    }
                }
                Text("Off by default. When on, new Known People enrollments keep a wider 320-pixel crop from each available original photo, in addition to the small display thumbnail. Expect roughly 30–100 KB per retained example. This may let a future face recognition model update Known People without reopening the original photos; it doesn't change recognition today.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("When on, the crops are included in People Library exports (folder or ZIP) and in Known People iCloud sync. Older apps that read People Library exports may not understand exports with crops. An export can hold up to 500 MB of files. Turning this off removes the crops on this Mac and in iCloud, but ZIPs you already exported and older iCloud copies keep theirs. People added before you turn this on don't get crops automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            knownPeopleDataManagementSection
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            refreshKnownPeopleStats()
            if !KnownPeoplePrivacyLifecycle.hasAcknowledgedDisclosure() {
                showKnownPeopleDisclosure = true
            }
        }
        .onDisappear {
            cancelKnownPeopleDataSummaryRefresh()
        }
        .alert("Clear Known People Database?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Clear", role: .destructive) {
                clearKnownPeopleDatabase()
            }
        } message: {
            Text("This will permanently delete all \(knownPeopleStats?.peopleCount ?? 0) known people and their reference images. This cannot be undone.")
        }
        .alert("Delete Reusable Face Crops?", isPresented: $showUpgradeSourceClearConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Turn Off and Delete", role: .destructive) {
                retainKnownPeopleUpgradeSources = false
                isClearingUpgradeSources = true
                Task {
                    do {
                        try await KnownPeopleService.shared.deleteRetainedUpgradeSourcesInBackground()
                        refreshKnownPeopleStats()
                    } catch {
                        retainKnownPeopleUpgradeSources = true
                        knownPeopleMessage = String(localized: "Could not delete all reusable face crops: \(error.localizedDescription)")
                    }
                    isClearingUpgradeSources = false
                }
            }
        } message: {
            Text("This deletes the optional face crops on this Mac and in iCloud. ZIPs you already exported and older iCloud copies may still contain them. Names, face data and thumbnails are kept.")
        }
        .alert("Sync Reusable Face Crops with iCloud?", isPresented: $showCropSyncConsentConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Confirm and Sync") {
                retainKnownPeopleUpgradeSources = true
                ICloudSyncCoordinator.shared.setKnownPeopleEnabled(true, confirmedFirstEnable: true)
            }
        } message: {
            Text("This adds the optional wider face crops to Known People iCloud sync so they can reach your other Macs. Names, embeddings, and display thumbnails are already synced.")
        }
    }

    @ViewBuilder
    private var knownPeopleDataManagementSection: some View {
        Section("Data Management") {
            LabeledContent("Known People") {
                Text(knownPeopleStats == nil ? String(localized: "Loading…") :
                    String(localized: "\(knownPeopleDataSummary.peopleCount) people, \(knownPeopleDataSummary.sampleCount) face samples"))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            LabeledContent("Stored size") {
                Text(knownPeopleDataSummaryTask != nil ? String(localized: "Calculating…") :
                    knownPeopleDataSummary.storedBytes.map {
                        ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
                    } ?? String(localized: "Unavailable"))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }

            if knownPeopleDataSummaryTask == nil && knownPeopleDataSummary.storedBytes == nil {
                Text("The storage folder could not be measured completely. Check that it is available and try again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Reload Stored Size") {
                    refreshKnownPeopleStats()
                }
            }

            LabeledContent("Known People storage") {
                Text(knownPeopleDataSummary.storageDestination)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            LabeledContent("Folder scan storage") {
                Text("A hidden .face_data folder inside each scanned photo folder")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            Text("Face detection and matching run on this Mac. Folder scan data includes face positions, face and optional clothing features, groups, and thumbnails. It remains until you use Delete Face Data in the Faces view or the auto-delete policy removes it after that folder is opened again.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("People Library export creates a complete directory package or ZIP archive with names, removals, face samples, reference thumbnails, and supported editor metadata. Legacy ZIP export is provided for additive transfer to older versions. Clear Database removes the active names, face samples, and reference thumbnails; it does not delete folder scan data or exported packages.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if knownPeopleDataSummary.syncEnabled {
                Text("Known People is currently stored in iCloud Drive. Clear it while sync is on to remove the active synced database. Turning sync off copies data back to this Mac but does not itself delete the existing iCloud files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Locations Tab

    @ViewBuilder
    private var locationsTab: some View {
        Form {
            Section("Export Location") {
                Picker("Save Exported Files", selection: $settingsViewModel.exportLocationMode) {
                    ForEach(ExportLocationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(settingsViewModel.exportLocationMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settingsViewModel.exportLocationMode == .specificFolder {
                    LabeledContent("Export Folder") {
                        HStack {
                            Text(
                                settingsViewModel.exportSpecificFolderPath.isEmpty
                                    ? String(localized: "Not Selected")
                                    : settingsViewModel.exportSpecificFolderPath
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(
                                settingsViewModel.exportSpecificFolderPath.isEmpty
                                    ? .red
                                    : .secondary
                            )
                            Button("Choose…") {
                                chooseExportSpecificFolder()
                            }
                        }
                    }
                }

                if settingsViewModel.exportLocationMode == .customSubfolder {
                    TextField("Sub-folder Name", text: $settingsViewModel.exportCustomSubfolderName)
                        .textFieldStyle(.roundedBorder)
                    if !EditedImageRenderer.isUsableSubfolderName(settingsViewModel.exportCustomSubfolderName) {
                        Label(
                            "Enter a folder name inside the photo’s folder. Until then, exports go to “Exports”.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }

            Section("RAW Archive Location") {
                Picker(
                    "Save RAW Archives",
                    selection: $settingsViewModel.rawArchiveLocationMode
                ) {
                    ForEach(RAWArchiveLocationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(settingsViewModel.rawArchiveLocationMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Matching XMP sidecars are copied unchanged. Develop edits are not baked into archive pixels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("For C2PA-protected RAW files, a configured identity in Signing adds a new archive signature and retains the source credential as a parent ingredient. Otherwise, you will be warned before creating unsigned archives.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settingsViewModel.rawArchiveLocationMode == .mirroredArchiveRoot {
                    LabeledContent("Main Ingest Folder") {
                        HStack {
                            Text(settingsViewModel.rawArchiveSourceRootPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Choose…") {
                                chooseRAWArchiveSourceRoot()
                            }
                            if settingsViewModel.rawArchiveUsesSourceRootOverride {
                                Button("Use Import Folder") {
                                    settingsViewModel.resetRAWArchiveSourceRoot()
                                }
                            }
                        }
                    }

                    LabeledContent("Separate Archive Root") {
                        HStack {
                            Text(
                                settingsViewModel.rawArchiveRootPath.isEmpty
                                    ? String(localized: "Not Selected")
                                    : settingsViewModel.rawArchiveRootPath
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(
                                settingsViewModel.rawArchiveRootPath.isEmpty
                                    ? .red
                                    : .secondary
                            )
                            Button("Choose…") {
                                chooseRAWArchiveRoot()
                            }
                            if !settingsViewModel.rawArchiveRootPath.isEmpty {
                                Button("Clear") {
                                    settingsViewModel.clearRAWArchiveRoot()
                                }
                            }
                        }
                    }

                    Text("For example, Photos/2026/07/Shoot/RAW becomes Archive/2026/07/Shoot/RAW.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("The main ingest folder follows the Import destination unless you choose an override here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            settingsViewModel.refreshRAWArchivePaths()
            settingsViewModel.refreshExportSpecificFolderPath()
        }
    }

    private func chooseRAWArchiveSourceRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose the main ingest folder whose structure should be mirrored.")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settingsViewModel.setRAWArchiveSourceRootURL(url)
    }

    private func chooseExportSpecificFolder() {
        guard let url = ExportDestinationPrompt.chooseFolder(
            startingAt: EditedImageRenderer.specificExportFolderURL,
            message: String(localized: "Choose the folder all exports are saved to.")
        ) else { return }
        settingsViewModel.setExportSpecificFolderURL(url)
    }

    private func chooseRAWArchiveRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose the separate root folder for RAW archives.")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settingsViewModel.setRAWArchiveRootURL(url)
    }

    // MARK: - Format Tab

    @ViewBuilder
    private var formatTab: some View {
        Form {
            Section("SDR Format") {
                Picker("Default Format", selection: $settingsViewModel.exportFormatSDR) {
                    ForEach(ExportFormatSDR.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }

                Text(settingsViewModel.exportFormatSDR.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settingsViewModel.exportFormatSDR.supportsQuality {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Quality")
                            Spacer()
                            Text("\(Int(settingsViewModel.exportQualitySDR * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: $settingsViewModel.exportQualitySDR,
                            in: AdvancedExportConfiguration.minimumQuality...1,
                            step: 0.01
                        )
                        .accessibilityLabel("SDR Export Quality")
                        .accessibilityValue("\(Int(settingsViewModel.exportQualitySDR * 100)) percent")
                        HStack {
                            Text("Smaller file")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Higher quality")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Picker("Color Gamut", selection: $settingsViewModel.exportColorGamutSDR) {
                    ForEach(TargetColorGamut.allCases) { gamut in
                        Text(gamut.displayName).tag(gamut)
                    }
                }

                Text(settingsViewModel.exportColorGamutSDR.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("HDR Format") {
                Picker("Default Format", selection: $settingsViewModel.exportFormatHDR) {
                    ForEach(ExportFormatHDR.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }

                Text(settingsViewModel.exportFormatHDR.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("HDR brightness may vary across viewers due to inconsistent HDR support.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settingsViewModel.exportFormatHDR.supportsQuality {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Quality")
                            Spacer()
                            Text("\(Int(settingsViewModel.exportQualityHDR * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: $settingsViewModel.exportQualityHDR,
                            in: AdvancedExportConfiguration.minimumQuality...1,
                            step: 0.01
                        )
                        .accessibilityLabel("HDR Export Quality")
                        .accessibilityValue("\(Int(settingsViewModel.exportQualityHDR * 100)) percent")
                        HStack {
                            Text("Smaller file")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Higher quality")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Picker("Color Gamut", selection: $settingsViewModel.exportColorGamutHDR) {
                    ForEach(TargetColorGamut.allCases) { gamut in
                        Text(gamut.displayName).tag(gamut)
                    }
                }

                Text(settingsViewModel.exportColorGamutHDR.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let note = settingsViewModel.exportFormatHDR.gamutFallbackNote(
                    for: settingsViewModel.exportColorGamutHDR
                ) {
                    Label(note, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Output Resolution") {
                Picker("Maximum Long Edge", selection: $settingsViewModel.exportResolutionLimit) {
                    ForEach(ExportResolutionLimit.allCases) { limit in
                        Text(limit.displayName).tag(limit)
                    }
                }

                Text("Applies to Export, Develop Save and signed renders. Save As and FTP uploads keep the full resolution. The aspect ratio is preserved, and smaller images are never enlarged.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Edit Versions") {
                Picker("Export Versions", selection: $settingsViewModel.exportEditVersionsMode) {
                    ForEach(ExportEditVersionsMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(settingsViewModel.exportEditVersionsMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if settingsViewModel.exportFormatSDR == .tiff || settingsViewModel.exportFormatHDR == .tiff16bit {
                Section("TIFF Options") {
                    Picker("Compression", selection: $settingsViewModel.exportTIFFCompression) {
                        ForEach(TIFFCompression.allCases) { compression in
                            Text(compression.displayName).tag(compression)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(settingsViewModel.exportTIFFCompression.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Metadata Tab

    @ViewBuilder
    private var metadataTab: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("Metadata Settings", selection: $metadataSubtab) {
                    ForEach(MetadataSettingsSubtab.allCases) { subtab in
                        Text(subtab.title).tag(subtab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 400)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            switch metadataSubtab {
            case .general:
                metadataGeneralForm
            case .fields:
                Form {
                    RequiredMetadataFieldsSection(settingsViewModel: settingsViewModel)
                }
                .formStyle(.grouped)
                .padding()
            case .variables:
                metadataVariablesForm
            }
        }
    }

    @ViewBuilder
    private var metadataGeneralForm: some View {
        Form {
            Section("Multi-Select Behavior") {
                Picker("Keywords", selection: $settingsViewModel.multiSelectKeywordsMode) {
                    ForEach(MultiSelectFieldMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Person Shown", selection: $settingsViewModel.multiSelectPersonShownMode) {
                    ForEach(MultiSelectFieldMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text("Add: new items are merged into each image's existing values. Overwrite: all images get exactly the entered values.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Write Behavior") {
                Picker("Mode", selection: $settingsViewModel.metadataWritePreset) {
                    ForEach(MetadataWritePreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Text(settingsViewModel.metadataWritePreset.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ColorLabelNamesSection()

            if settingsViewModel.metadataWritePreset == .custom {
                Section("Standard Images") {
                    Picker("Standard Images", selection: $settingsViewModel.metadataWriteModeNonC2PA) {
                        ForEach(MetadataWriteMode.standardOptions) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(String(localized: "JPEG, HEIC, TIFF and other non-RAW files without content credentials.") + " " + settingsViewModel.metadataWriteModeNonC2PA.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("RAW Images") {
                    Picker("RAW Images", selection: $settingsViewModel.metadataWriteModeRaw) {
                        ForEach(MetadataWriteMode.rawOptions) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(settingsViewModel.metadataWriteModeRaw.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("C2PA-Protected Images") {
                    Picker("C2PA-Protected Images", selection: $settingsViewModel.metadataWriteModeC2PA) {
                        ForEach(MetadataWriteMode.c2paOptions) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(String(localized: "Custom never writes into C2PA-protected files, so their content credentials stay valid. Use the Simple preset if you want metadata embedded regardless.") + " " + settingsViewModel.metadataWriteModeC2PA.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Text("Simple writes into C2PA-protected files, which invalidates their content credentials. Professional and Custom leave those files untouched and use sidecars instead.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Section("Reverse Geocoding") {
                Picker("Place-name language", selection: $settingsViewModel.reverseGeocodeLanguage) {
                    ForEach(ReverseGeocodeLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }

                Toggle("Work offline", isOn: $settingsViewModel.reverseGeocodeOffline)

                Text(settingsViewModel.reverseGeocodeOffline
                     ? String(localized: "Fills City and Country from GPS using an offline database — instant and network-free. The country name is localized to the chosen language; city names stay in English (Rome).")
                     : String(localized: "Fills City and Country from GPS using Apple's online geocoder, localizing both city and country to the chosen language (Roma, Frankrike). Requires a network connection."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    @ViewBuilder
    private var metadataVariablesForm: some View {
        Form {
            Section("Variable Processing") {
                TextField("Initials", text: $creatorInitials)
                Text("Used by the {initials} variable in metadata fields and keywords (e.g. a keyword {initials}{date:yyMMdd}).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("List Variable Separators") {
                VariableListSeparatorsEditor(
                    settings: $variableListSeparators,
                    onChanged: {
                        if variableListSeparators != VariableListSeparatorSettingsStore.load() {
                            VariableListSeparatorSettingsStore.save(variableListSeparators)
                        }
                    }
                )
                .onAppear {
                    variableListSeparators = VariableListSeparatorSettingsStore.load()
                }
                .onReceive(NotificationCenter.default.publisher(for: PreferencesSyncService.didChangeRemotely)) { _ in
                    variableListSeparators = VariableListSeparatorSettingsStore.load()
                }
            }

            Section("Left-to-Right Names") {
                if !DescriptionAssistantAvailability.isAvailable {
                    // The Description Assistant, where this is otherwise chosen, is hidden.
                    Picker("Language", selection: $captionLanguage) {
                        ForEach(DescriptionAssistantLanguage.allCases) { language in
                            Text(language.displayName).tag(language)
                        }
                    }
                }
                let standard = CaptionNameListStyle(language: captionLanguage)
                let style = CaptionNameListStyle(
                    language: captionLanguage,
                    customDirectionPhrase: captionDirectionPhrase,
                    customConjunction: captionNameConjunction
                )
                TextField("Phrase", text: $captionDirectionPhrase, prompt: Text(standard.directionPhrase))
                TextField("Before last name", text: $captionNameConjunction, prompt: Text(standard.conjunction))
                LabeledContent("Example") {
                    Text("\(style.directionPhrase) Kari Hansen, Per Olsen \(style.conjunction) Anders Bakke")
                }
                Group {
                    if DescriptionAssistantAvailability.isAvailable {
                        Text("Used when you type @lr in a caption and by the Description Assistant. Leave the fields empty to follow the assistant's caption language, now \(captionLanguage.displayName).")
                    } else {
                        Text("Used when you type @lr in a caption. Leave the fields empty to use the usual words in the language above.")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section("Conditional Prefixes & Suffixes") {
                VariableAffixRulesEditor(
                    rules: $variableAffixRules,
                    onChanged: {
                        if variableAffixRules != VariableAffixSettingsStore.loadRules() {
                            VariableAffixSettingsStore.saveRules(variableAffixRules)
                        }
                    }
                )
                .onAppear {
                    variableAffixRules = VariableAffixSettingsStore.loadRules()
                }
                .onReceive(NotificationCenter.default.publisher(for: PreferencesSyncService.didChangeRemotely)) { _ in
                    variableAffixRules = VariableAffixSettingsStore.loadRules()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    // MARK: - Approved Keywords Section

    @ViewBuilder
    private var approvedKeywordsSection: some View {
        let field = ApprovedListField.keywords
        let service = settingsViewModel.approvedLists
        let enabled = service.isEnabled(field)
        let listConfigured = service.hasListConfigured(for: field)
        let displayPath = service.displayPath(for: field)
        let count = service.entryCount(for: field)

        Section("Approved Keywords") {
            Toggle("Use approved keywords list", isOn: Binding(
                get: { service.isEnabled(field) },
                set: { service.setEnabled($0, for: field) }
            ))

            HStack {
                if let displayPath {
                    Text((displayPath as NSString).lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(displayPath)
                } else {
                    Text("No file chosen").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Edit…") {
                    editingApprovedKeywords = true
                }
                .help("Edit the approved keywords list in-app")
                Button(listConfigured ? String(localized: "Import…") : String(localized: "Import File…")) {
                    chooseApprovedKeywordsFile()
                }
                if listConfigured {
                    Button(role: .destructive) {
                        showClearApprovedKeywordsConfirmation = true
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Clear approved list")
                    .accessibilityLabel("Clear approved list")
                }
            }
            .disabled(!enabled)
            .alert("Clear Approved Keywords?", isPresented: $showClearApprovedKeywordsConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) {
                    cancelApprovedKeywordsImport()
                    Task { @MainActor in
                        await service.clearList(for: field)
                        approvedKeywordsErrorMessage = service.loadError
                    }
                }
            } message: {
                Text(count > 0
                     ? String(localized: "All \(count.formatted()) approved keywords will be removed. Export the list first if you may need it again.")
                     : String(localized: "The approved keywords list will be removed."))
            }
            .alert(
                "Replace Approved Keywords?",
                isPresented: Binding(
                    get: { pendingApprovedKeywordsImportURL != nil },
                    set: { if !$0 { pendingApprovedKeywordsImportURL = nil } }
                ),
                presenting: pendingApprovedKeywordsImportURL
            ) { url in
                Button("Cancel", role: .cancel) {}
                Button("Replace", role: .destructive) {
                    importApprovedKeywords(from: url)
                }
            } message: { url in
                Text("The \(count.formatted()) existing approved keywords will be replaced with the contents of \u{201C}\(url.lastPathComponent)\u{201D}. To add entries instead, use Edit\u{2026} \u{2192} Import from File\u{2026}.")
            }

            if listConfigured, count > 0 {
                Text("\(count.formatted()) entries")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Always allow keywords from a structured list", isOn: Binding(
                get: { service.allowStructuredBypass(field) },
                set: { service.setAllowStructuredBypass($0, for: field) }
            ))
            .disabled(!enabled)
            Text("When on, keywords picked from the structured-keywords tree bypass approved-list validation. When off, they are validated like any other source.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let loadError = service.loadError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(loadError)
                        .foregroundStyle(.orange)
                }
                .font(.caption)
            }

            if let approvedKeywordsErrorMessage {
                Text(approvedKeywordsErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Picker("When typing a non-approved keyword", selection: Binding(
                get: { service.mode(for: field) },
                set: { service.setMode($0, for: field) }
            )) {
                ForEach(ApprovedListMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            .disabled(!enabled)

            Text(service.mode(for: field).description)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("Accepts .txt (one keyword per line) and .csv (first column only). Lines starting with # are treated as comments.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func chooseApprovedKeywordsFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .commaSeparatedText]
        panel.message = String(localized: "Choose an approved keywords list (.txt or .csv)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // The approved list is an authoritative vocabulary, so a file import replaces it.
        // Confirm before discarding existing entries.
        if settingsViewModel.approvedLists.entryCount(for: .keywords) > 0 {
            pendingApprovedKeywordsImportURL = url
        } else {
            importApprovedKeywords(from: url)
        }
    }

    private func importApprovedKeywords(from url: URL) {
        cancelApprovedKeywordsImport()
        let requestID = UUID()
        approvedKeywordsImportRequestID = requestID
        approvedKeywordsErrorMessage = nil
        approvedKeywordsImportTask = Task { @MainActor in
            do {
                try await settingsViewModel.approvedLists.importListURL(url, for: .keywords)
                guard approvedKeywordsImportRequestID == requestID else { return }
                approvedKeywordsErrorMessage = nil
            } catch {
                guard approvedKeywordsImportRequestID == requestID else { return }
                let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                approvedKeywordsErrorMessage = description
            }
            guard approvedKeywordsImportRequestID == requestID else { return }
            approvedKeywordsImportRequestID = nil
            approvedKeywordsImportTask = nil
        }
    }

    private func cancelApprovedKeywordsImport() {
        approvedKeywordsImportRequestID = nil
        approvedKeywordsImportTask?.cancel()
        approvedKeywordsImportTask = nil
        settingsViewModel.approvedLists.cancelImport(for: .keywords)
    }

    // MARK: - Structured Keywords Section

    private var structuredKeywordsSection: some View {
        StructuredKeywordLibrarySettings(
            pendingListID: settingsViewModel.pendingStructuredKeywordsListID,
            navigationRequest: settingsViewModel.pendingStructuredKeywordsRequest,
            onConsumeListSelection: { settingsViewModel.pendingStructuredKeywordsListID = nil },
            onConsumeNavigationRequest: { settingsViewModel.pendingStructuredKeywordsRequest = nil }
        )
    }

    // MARK: - Structured Person Shown Tab

    @ViewBuilder
    private var structuredPersonShownTab: some View {
        let service = settingsViewModel.structuredPersonShown
        let isLoaded = service.isLoaded
        let nameCount = service.keywordCount

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Toggle("Add category names as keywords", isOn: $structuredPersonShownCategoriesAsKeywords)
                        .controlSize(.small)
                        .help("When picking a person from Person Names, also add the parent category path as Keywords.")

                    PersonNamesCategoryLanguagePicker(roots: service.roots, label: String(localized: "New categories in"))
                        .controlSize(.small)

                    Spacer(minLength: 8)

                    if isLoaded {
                        Button(role: .destructive) {
                            showClearStructuredPersonShownConfirmation = true
                        } label: {
                            Label("Clear", systemImage: "trash")
                        }
                        .controlSize(.small)
                        .help("Clear Person Names")
                        .accessibilityLabel("Clear Person Names")
                    }
                }

                Text("Group names under [Categories], add @titles for caption variables, {Synonyms} for alternate spellings, and attach #keywords that should be applied alongside a person.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let loadError = service.loadError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(loadError)
                            .foregroundStyle(.orange)
                    }
                    .font(.caption)
                }

                if let structuredPersonShownErrorMessage {
                    Text(structuredPersonShownErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

            Divider()

            StructuredKeywordEditor(
                service: .personShown,
                title: String(localized: "Person Names"),
                leafNoun: "Name",
                exportFilename: "Person Names.txt",
                supportsRelatedKeywords: true,
                supportsTitles: true,
                isEmbedded: true,
                reloadTrigger: structuredPersonShownReloadTrigger,
                onUnsavedChangesChanged: { structuredPersonShownHasUnsavedChanges = $0 },
                navigationRequest: settingsViewModel.pendingStructuredPersonShownRequest,
                onConsumeNavigationRequest: { settingsViewModel.pendingStructuredPersonShownRequest = nil }
            )
        }
        .onChange(of: service.version) { _, _ in
            if !structuredPersonShownHasUnsavedChanges {
                structuredPersonShownReloadTrigger &+= 1
            }
        }
        .alert("Clear Person Names?", isPresented: $showClearStructuredPersonShownConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task {
                    do {
                        try await service.clearList()
                        structuredPersonShownErrorMessage = nil
                        structuredPersonShownReloadTrigger &+= 1
                    } catch {
                        structuredPersonShownErrorMessage = error.localizedDescription
                    }
                }
            }
        } message: {
            Text(nameCount > 0
                 ? String(localized: "All Person Names (\(nameCount.formatted()) names) will be removed. Export first if you may need them again.")
                 : String(localized: "All Person Names will be removed."))
        }
    }

    // MARK: - Keywords Tab

    @ViewBuilder
    private var keywordsTab: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("Keyword Settings", selection: $keywordsSubtab) {
                    ForEach(KeywordsSettingsSubtab.allCases) { subtab in
                        Text(subtab.title).tag(subtab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 420)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            switch keywordsSubtab {
            case .structured:
                structuredKeywordsSection

            case .approved:
                Form {
                    Section {
                        Text("Optional controlled vocabulary for newsrooms and agencies. When enabled, non-approved keywords can be suggested, flagged with a warning, or blocked.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    approvedKeywordsSection
                }
                .formStyle(.grouped)
                .padding()

            case .backup:
                Form {
                    Section("Import / Export") {
                        HStack {
                            Button("Export Lists…") {
                                showingExportSheet = true
                            }
                            Button("Import Lists…") {
                                chooseImportSource()
                            }
                            Button("Restore from Backup…") {
                                showingBackupsSheet = true
                            }
                            Spacer()
                        }
                        listArchiveStatusText(keywordListsArchiveStatus)
                        Text("Bundles your approved keywords and structured keyword/Person Shown trees into a single .zip with a manifest. On import you can replace or append per list — useful for merging collaborators' lists or restoring from a backup. Quick lists have their own Import / Export on the Quick Lists tab.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Restore from Backup recovers earlier versions of any list (including quick lists) from automatic local backups kept on this Mac — handy if a list ever comes back empty after an iCloud sync.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
                .padding()
            }
        }
        .sheet(isPresented: $showingBackupsSheet) {
            KeywordListBackupsSheet(recoverableKeys: KeywordListsBackupService.shared.recoverableKeys)
        }
        .sheet(isPresented: $editingApprovedKeywords) {
            KeywordListEditor(
                title: String(localized: "Approved Keywords"),
                storeKey: .approved(.keywords)
            )
        }
        .sheet(isPresented: $showingExportSheet) {
            KeywordListsExportSheet(scope: .keywords) { result in
                keywordListsArchiveStatus = ListArchiveStatus(result, action: .exporting)
            }
        }
        .sheet(item: $importSource) { source in
            KeywordListsImportSheet(source: source.url, scope: .keywords) { result in
                keywordListsArchiveStatus = ListArchiveStatus(result, action: .importing)
            }
        }
    }

    private func syncSubtabForSearch(query: String, section: SettingsSection?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let section else { return }
        switch section {
        case .developControls:
            developSubtab = SettingsSection.recommendedDevelopSubtab(for: trimmed)
        case .metadata:
            metadataSubtab = SettingsSection.recommendedMetadataSubtab(for: trimmed)
        case .keywordLists:
            keywordsSubtab = SettingsSection.recommendedKeywordsSubtab(for: trimmed)
        default:
            break
        }
    }

    // MARK: - Quick Lists Tab

    @ViewBuilder
    private var quickListsTab: some View {
        Form {
            Section("Quick Lists") {
                ForEach(QuickListType.allCases, id: \.self) { type in
                    HStack {
                        Text(type.displayName)
                        Spacer()
                        Text("\(settingsViewModel.entries(for: type).count) entries")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Edit…") {
                            editingQuickList = type
                        }
                    }
                }
            }

            Section("Import / Export") {
                HStack {
                    Button("Export Lists…") {
                        showingExportSheet = true
                    }
                    Button("Import Lists…") {
                        chooseImportSource()
                    }
                    Spacer()
                }
                listArchiveStatusText(quickListsArchiveStatus)
                Text("Bundles the selected quick lists into a single .zip with a manifest. On import you can replace or append per list — useful for merging collaborators' lists or restoring from a backup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editingQuickList) { type in
            KeywordListEditor(
                title: String(localized: "\(type.displayName) Quick List"),
                storeKey: .quick(type)
            )
        }
        .sheet(isPresented: $showingExportSheet) {
            KeywordListsExportSheet(scope: .quickLists) { result in
                quickListsArchiveStatus = ListArchiveStatus(result, action: .exporting)
            }
        }
        .sheet(item: $importSource) { source in
            KeywordListsImportSheet(source: source.url, scope: .quickLists) { result in
                quickListsArchiveStatus = ListArchiveStatus(result, action: .importing)
            }
        }
    }

    @ViewBuilder
    private func listArchiveStatusText(_ status: ListArchiveStatus?) -> some View {
        if let status {
            Text(status.text)
                .font(.caption)
                .foregroundStyle(status.isError ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func chooseImportSource() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        panel.message = String(localized: "Choose a keyword list bundle (.zip) to import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSource = ImportSource(url: url)
    }

    // MARK: - iCloud Sync Tab

    @ViewBuilder
    private var syncTab: some View {
        let coordinator = ICloudSyncCoordinator.shared
        Form {
            Section {
                Toggle("Sync everything", isOn: Binding(
                    get: { coordinator.allEnabled },
                    set: {
                        requestAllCategoriesSync($0, coordinator: coordinator)
                    }
                ))
                .toggleStyle(.switch)
                .disabled(interchangeController.isBusy)
                Text("Turn every category below on or off at once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("App preferences", isOn: Binding(
                    get: { coordinator.preferencesEnabled },
                    set: { coordinator.setPreferencesEnabled($0) }
                ))
                Text("Portable settings like browser, metadata, face-recognition, and export options. Machine-specific values (file paths, certificates, FTP servers) are never synced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Keyword lists", isOn: Binding(
                    get: { coordinator.keywordListsEnabled },
                    set: { coordinator.setKeywordListsEnabled($0) }
                ))
                Text("Approved, structured, and all quick lists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Templates", isOn: Binding(
                    get: { coordinator.templatesEnabled },
                    set: { coordinator.setTemplatesEnabled($0) }
                ))
                Text("Metadata and develop templates. Overrides any custom templates folder while enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Known People database", isOn: Binding(
                    get: { coordinator.knownPeopleEnabled },
                    set: { requestKnownPeopleSync($0, coordinator: coordinator) }
                ))
                .disabled(interchangeController.isBusy)
                Text("Names, face-only feature vectors, reference thumbnails, and opt-in reusable face crops. Folder .face_data, including clothing features, is not synced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Teams", isOn: Binding(
                    get: { coordinator.teamsEnabled },
                    set: { coordinator.setTeamsEnabled($0) }
                ))
                Text("Team names, kit colours, and player rosters used by Sports mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Watermarks", isOn: Binding(
                    get: { coordinator.watermarksEnabled },
                    set: { coordinator.setWatermarksEnabled($0) }
                ))
                Text("Named watermark images used by the watermark develop layer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Events", isOn: Binding(
                    get: { coordinator.eventsEnabled },
                    set: { coordinator.setEventsEnabled($0) }
                ))
                Text("Events and their guest lists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Sync with iCloud")
            } footer: {
                if let error = coordinator.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if coordinator.iCloudAvailability == .checking {
                    Label(
                        "Checking iCloud Drive availability…",
                        systemImage: "icloud"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if coordinator.iCloudAvailability == .unavailable {
                    Label(
                        "iCloud Drive is not available. Sign in to iCloud in System Settings and enable iCloud Drive for this app.",
                        systemImage: "icloud.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if coordinator.iCloudAvailability == .available {
                    Text("Each category is stored in Photo Agent's iCloud Drive folder so it follows you to your other Macs. Passwords and signing keys stay on this device and are never synced.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Label(
                        "iCloud Drive availability has not been checked yet.",
                        systemImage: "icloud"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .alert(
            pendingKnownPeopleSyncRequest?.replacesCloudLibrary == true
                ? String(localized: "Replace the iCloud Known People Library?")
                : String(localized: "Sync Known People with iCloud?"),
            isPresented: Binding(
                get: { pendingKnownPeopleSyncRequest != nil },
                set: { if !$0 { pendingKnownPeopleSyncRequest = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                pendingKnownPeopleSyncRequest = nil
            }
            Button(pendingKnownPeopleSyncRequest?.replacesCloudLibrary == true
                   ? String(localized: "Replace iCloud Library and Sync") : String(localized: "Sync Known People")) {
                confirmKnownPeopleSync(coordinator: coordinator)
            }
            .tint(pendingKnownPeopleSyncRequest?.replacesCloudLibrary == true ? .red : nil)
            .keyboardShortcut(.defaultAction)
        } message: {
            if pendingKnownPeopleSyncRequest?.replacesCloudLibrary == true {
                Text("The Known People library on this Mac was replaced (for example by an import) while iCloud sync was off, so it can't be combined with the one in iCloud. Continuing uploads it as a new iCloud library that completely replaces the one in iCloud, including people you removed, even if this library is empty. The two libraries aren't merged. Names, face data (not the photos), reference thumbnails and any reusable face crops you allowed are uploaded. Folder scan and clothing data stay in each photo folder.")
            } else {
                Text("This uploads names, face data (not the photos), reference thumbnails and any reusable face crops you allowed from Known People to Photo Agent’s iCloud Drive folder so they can reach your other Macs. Folder scan data and clothing features stay in each photo folder and are not uploaded by this setting. Turning sync off later does not itself delete the existing iCloud files.")
            }
        }
    }

    // MARK: - Known People Actions

    private func refreshKnownPeopleStats() {
        upgradeSourceInventory = nil
        let coordinator = ICloudSyncCoordinator.shared

        knownPeopleDataSummaryTask?.cancel()
        let requestID = UUID()
        knownPeopleDataSummaryRequestID = requestID
        knownPeopleDataSummaryTask = Task {
            // Counting must not run `loadDatabase()` on the main actor: a cold load decodes
            // every embedding, runs migrations and coordinated iCloud reads.
            let statistics = await KnownPeopleService.shared.statisticsForDisplay()
            guard knownPeopleDataSummaryRequestID == requestID, !Task.isCancelled else { return }
            knownPeopleStats = statistics
            knownPeopleDataSummary = KnownPeopleDataSummary(
                peopleCount: statistics.peopleCount,
                sampleCount: statistics.embeddingCount,
                storedBytes: nil,
                syncEnabled: coordinator.knownPeopleEnabled
            )
            let storage = await coordinator.knownPeopleStorageSnapshot()
            guard knownPeopleDataSummaryRequestID == requestID, !Task.isCancelled else { return }
            let evidence = await KnownPeopleDataSummaryService.shared.summarize(
                peopleCount: statistics.peopleCount,
                sampleCount: statistics.embeddingCount,
                storageURL: storage.url,
                syncEnabled: storage.syncEnabled
            )
            guard knownPeopleDataSummaryRequestID == requestID, !Task.isCancelled else { return }
            let retained = try? await KnownPeopleService.shared.retainedUpgradeSourceInventory()
            guard knownPeopleDataSummaryRequestID == requestID, !Task.isCancelled else { return }
            knownPeopleDataSummaryTask = nil
            upgradeSourceInventory = retained
            if case .complete(let summary) = evidence {
                knownPeopleDataSummary = summary
            }
        }
    }

    private func cancelKnownPeopleDataSummaryRefresh() {
        knownPeopleDataSummaryRequestID = nil
        knownPeopleDataSummaryTask?.cancel()
        knownPeopleDataSummaryTask = nil
    }

    private func requestKnownPeopleSync(_ on: Bool, coordinator: ICloudSyncCoordinator) {
        guard !interchangeController.isBusy else { return }
        if on, coordinator.knownPeopleCloudEnableRequirement == .explicitLocalReplacement {
            pendingKnownPeopleSyncRequest = .replaceCloudWithKnownPeople
            return
        }
        if KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: on,
            currentlyEnabled: coordinator.knownPeopleEnabled
        ) {
            pendingKnownPeopleSyncRequest = .knownPeopleOnly
            return
        }
        coordinator.setKnownPeopleEnabled(on)
        refreshKnownPeopleStats()
    }

    private func requestAllCategoriesSync(_ on: Bool, coordinator: ICloudSyncCoordinator) {
        guard !interchangeController.isBusy else { return }
        if on, coordinator.knownPeopleCloudEnableRequirement == .explicitLocalReplacement {
            pendingKnownPeopleSyncRequest = .replaceCloudWithAllCategories
            return
        }
        if KnownPeoplePrivacyLifecycle.requiresICloudConfirmation(
            enabling: on,
            currentlyEnabled: coordinator.knownPeopleEnabled
        ) {
            pendingKnownPeopleSyncRequest = .allCategories
            return
        }
        coordinator.setAllEnabled(on)
        refreshKnownPeopleStats()
    }

    private func confirmKnownPeopleSync(coordinator: ICloudSyncCoordinator) {
        guard !interchangeController.isBusy else {
            pendingKnownPeopleSyncRequest = nil
            return
        }
        let request = pendingKnownPeopleSyncRequest
        pendingKnownPeopleSyncRequest = nil
        switch request {
        case .knownPeopleOnly:
            coordinator.setKnownPeopleEnabled(true, confirmedFirstEnable: true)
        case .allCategories:
            coordinator.setAllEnabled(true, confirmedKnownPeopleFirstEnable: true)
        case .replaceCloudWithKnownPeople:
            coordinator.replaceKnownPeopleCloudWithLocalAndEnable(confirmedFirstEnable: true)
        case .replaceCloudWithAllCategories:
            coordinator.setAllEnabled(true, confirmedKnownPeopleFirstEnable: true,
                                      replacingKnownPeopleCloud: true)
        case nil:
            return
        }
        refreshKnownPeopleStats()
    }

    private var isLibraryOperationBusy: Bool {
        interchangeController.isBusy || isLegacyImporting || isLegacyExporting || isClearingKnownPeople
    }

    private func importLegacyKnownPeople() {
        guard !isLibraryOperationBusy else { return }
        guard let url = KnownPeopleInterchangePanels.chooseLegacyImportSource() else { return }

        isLegacyImporting = true
        knownPeopleClearNoticeID = nil
        knownPeopleMessage = nil

        Task {
            do {
                let count = try await KnownPeopleService.shared.importFromZip(sourceURL: url)
                isLegacyImporting = false
                knownPeopleMessage = String(localized: "Legacy ZIP added \(count) people")
                refreshKnownPeopleStats()

                try? await Task.sleep(for: .seconds(3))
                knownPeopleMessage = nil
            } catch {
                isLegacyImporting = false
                knownPeopleMessage = String(localized: "Legacy import failed: \(error.localizedDescription)")
            }
        }
    }

    private func exportLegacyKnownPeople() {
        guard !isLibraryOperationBusy else { return }
        guard let url = KnownPeopleInterchangePanels.chooseLegacyExportDestination() else { return }

        isLegacyExporting = true
        knownPeopleClearNoticeID = nil
        knownPeopleMessage = nil

        Task {
            do {
                try await KnownPeopleService.shared.exportToZip(destinationURL: url)
                isLegacyExporting = false
                knownPeopleMessage = String(localized: "Legacy ZIP export complete")
                refreshKnownPeopleStats()

                try? await Task.sleep(for: .seconds(3))
                knownPeopleMessage = nil
            } catch {
                isLegacyExporting = false
                knownPeopleMessage = String(localized: "Legacy export failed: \(error.localizedDescription)")
            }
        }
    }

    private func clearKnownPeopleDatabase() {
        guard !isLibraryOperationBusy else { return }
        let noticeID = UUID()
        knownPeopleClearNoticeID = noticeID
        isClearingKnownPeople = true
        knownPeopleMessage = String(localized: "Clearing database…")
        Task {
            do {
                try await KnownPeopleService.shared.clearDatabaseInBackground()
                refreshKnownPeopleStats()
                isClearingKnownPeople = false
                knownPeopleMessage = String(localized: "Database cleared")
                try? await Task.sleep(for: .seconds(3))
                if knownPeopleClearNoticeID == noticeID {
                    knownPeopleMessage = nil
                    knownPeopleClearNoticeID = nil
                }
            } catch {
                isClearingKnownPeople = false
                refreshKnownPeopleStats()
                knownPeopleMessage = String(localized: "Clear failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Signing Tab

    @State private var isImportingCertificate = false
    @State private var p12Password = ""
    @State private var showP12PasswordPrompt = false
    @State private var showC2PARemovalConfirmation = false
    @State private var pendingP12URL: URL?
    @State private var signingMessage: String?
    @State private var c2paTrustListStatus: C2PATrustListStatus?
    @State private var isRefreshingC2PATrustList = false
    @State private var c2paOperationRequestID: UUID?
    @State private var c2paOperationTask: Task<Void, Never>?

    @ViewBuilder
    private var signingTab: some View {
        Form {
            Section {
                Label("C2PA signing is experimental and may change in a future release.", systemImage: "flask")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Signing Certificate") {
                if settingsViewModel.c2paUseTestCertificate {
                    LabeledContent("Credential") {
                        Text("Built-in test credential")
                            .foregroundStyle(.secondary)
                    }
                    Label("Signatures can be checked cryptographically, but are not trusted C2PA credentials.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)

                    HStack {
                        Button("Use Imported Certificate") {
                            settingsViewModel.c2paUseTestCertificate = false
                        }
                        Spacer()
                        Button("Disable Test Signing", role: .destructive) {
                            settingsViewModel.c2paUseTestCertificate = false
                            signingMessage = String(localized: "Test signing disabled")
                        }
                    }
                } else if settingsViewModel.c2paHasCertificate {
                    LabeledContent("Subject") {
                        Text(settingsViewModel.c2paCertificateSubject)
                            .foregroundStyle(.secondary)
                    }

                    if !settingsViewModel.c2paCertificateExpiry.isEmpty {
                        LabeledContent("Expires") {
                            Text(settingsViewModel.c2paCertificateExpiry)
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("File") {
                        Text(settingsViewModel.c2paCertificatePath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    HStack {
                        Button("Replace...") {
                            isImportingCertificate = true
                        }
                        Spacer()
                        Button("Remove…", role: .destructive) {
                            showC2PARemovalConfirmation = true
                        }
                        .disabled(c2paOperationTask != nil)
                    }
                } else {
                    Text("No signing certificate configured")
                        .foregroundStyle(.secondary)
                    Button("Import Certificate...") {
                        isImportingCertificate = true
                    }
                }

                Text("Import a .pem or .p12 certificate for C2PA signing. Private keys are stored in the macOS Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !settingsViewModel.c2paUseTestCertificate {
                    Button("Enable Test Signing (Untrusted)") {
                        settingsViewModel.c2paUseTestCertificate = true
                        signingMessage = String(localized: "Test signing enabled — signatures will not be trusted")
                    }
                }
            }

            Section("Claim Defaults") {
                TextField("Default Author", text: $settingsViewModel.c2paDefaultAuthor)
                    .textFieldStyle(.roundedBorder)
                Text("Author name embedded in C2PA claims. Falls back to the Creator IPTC field if empty.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Signer Trust") {
                if let c2paTrustListStatus, c2paTrustListStatus.isAvailable {
                    LabeledContent("Trust List") {
                        Text(c2paTrustListStatus.hasLegacyCompatibilityList
                             ? String(localized: "Official C2PA + legacy compatibility")
                             : String(localized: "Official C2PA Trust List"))
                            .foregroundStyle(.secondary)
                    }
                    if let date = c2paTrustListStatus.lastRefreshed {
                        LabeledContent("Last Updated") {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Label("Signer trust has not been checked yet.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("Signature integrity can still be checked, but a trusted signer cannot be identified until the official C2PA trust list is downloaded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    refreshC2PATrustList()
                } label: {
                    if isRefreshingC2PATrustList {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refreshing Trust List…")
                        }
                    } else {
                        Text("Refresh Trust List")
                    }
                }
                .disabled(isRefreshingC2PATrustList)

                Text("The official public C2PA trust list is refreshed automatically in the background on first launch and then weekly. A frozen legacy compatibility list is also checked for older credentials. The last known-good lists remain in use while offline.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let error = c2paTrustListStatus?.lastError {
                    Text("Last refresh failed: \(error)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let signingMessage {
                Section {
                    Text(signingMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .task {
            await refreshC2PACertificateStatus()
            await loadC2PATrustListStatus()
        }
        .onDisappear { cancelC2PACertificateOperation() }
        .fileImporter(
            isPresented: $isImportingCertificate,
            allowedContentTypes: [.x509Certificate, .pkcs12, .data],
            allowsMultipleSelection: false
        ) { result in
            handleCertificateImport(result)
        }
        .alert("Certificate Password", isPresented: $showP12PasswordPrompt) {
            SecureField("Password", text: $p12Password)
            Button("Import") {
                guard let url = pendingP12URL else { return }
                importC2PACertificate(from: url, password: p12Password)
                p12Password = ""
                pendingP12URL = nil
            }
            Button("Cancel", role: .cancel) {
                p12Password = ""
                pendingP12URL = nil
            }
        } message: {
            Text("Enter the password you set when exporting this certificate (.p12 or .pfx file).")
        }
        .alert("Remove Signing Certificate?", isPresented: $showC2PARemovalConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                removeC2PACertificate()
            }
        } message: {
            Text("The app’s copy of the certificate and its private key in the macOS Keychain are deleted from this Mac. This cannot be undone; you will need the original .pem or .p12 file to sign again.")
        }
    }

    private func handleCertificateImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let ext = url.pathExtension.lowercased()
            if ext == "p12" || ext == "pfx" {
                pendingP12URL = url
                showP12PasswordPrompt = true
            } else {
                importC2PACertificate(from: url)
            }
        case .failure(let error):
            signingMessage = String(localized: "File selection failed: \(error.localizedDescription)")
        }
    }

    private func importC2PACertificate(from url: URL, password: String? = nil) {
        cancelC2PACertificateOperation()
        let requestID = UUID()
        c2paOperationRequestID = requestID
        signingMessage = nil
        c2paOperationTask = Task {
            do {
                let result = try await settingsViewModel.importC2PACertificate(
                    from: url,
                    password: password,
                    requestID: requestID
                )
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                switch result {
                case .committed:
                    signingMessage = String(localized: "Certificate imported successfully")
                case .cancelledBeforeRead, .cancelledAfterRead:
                    signingMessage = String(localized: "Certificate import cancelled")
                }
            } catch is CancellationError {
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                signingMessage = String(localized: "Certificate import cancelled")
            } catch {
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                // Certificate-import failures already carry a complete sentence; don't show
                // them under the "Signing failed." prefix that the signing path uses.
                if case .processFailed(let message)? = error as? C2PASigningError {
                    signingMessage = message
                } else {
                    signingMessage = String(localized: "Couldn't import the certificate. \(error.localizedDescription)")
                }
            }
        }
    }

    private func removeC2PACertificate() {
        cancelC2PACertificateOperation()
        let requestID = UUID()
        c2paOperationRequestID = requestID
        signingMessage = nil
        c2paOperationTask = Task {
            do {
                let result = try await settingsViewModel.removeC2PACertificate(
                    requestID: requestID
                )
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                switch result {
                case .committed:
                    signingMessage = String(localized: "Certificate removed")
                case .cancelledBeforeCommit:
                    signingMessage = String(localized: "Certificate removal cancelled")
                }
            } catch is CancellationError {
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                signingMessage = String(localized: "Certificate removal cancelled")
            } catch {
                guard c2paOperationRequestID == requestID else { return }
                c2paOperationTask = nil
                c2paOperationRequestID = nil
                signingMessage = String(localized: "Remove failed: \(error.localizedDescription)")
            }
        }
    }

    private func refreshC2PACertificateStatus() async {
        let requestID = UUID()
        c2paOperationRequestID = requestID
        _ = await settingsViewModel.refreshC2PACertificateStatus(requestID: requestID)
        guard c2paOperationRequestID == requestID else { return }
        c2paOperationRequestID = nil
    }

    private func cancelC2PACertificateOperation() {
        c2paOperationTask?.cancel()
        c2paOperationTask = nil
        c2paOperationRequestID = nil
    }

    private func loadC2PATrustListStatus() async {
        c2paTrustListStatus = await C2PATrustListService.shared.status()
    }

    private func refreshC2PATrustList() {
        guard !isRefreshingC2PATrustList else { return }
        isRefreshingC2PATrustList = true
        Task {
            defer { isRefreshingC2PATrustList = false }
            do {
                let status = try await C2PATrustListService.shared.refreshNow()
                c2paTrustListStatus = status
                signingMessage = String(localized: "Official C2PA trust list refreshed")
            } catch {
                c2paTrustListStatus = await C2PATrustListService.shared.status()
                signingMessage = String(localized: "Trust-list refresh failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Updates Tab

    @ViewBuilder
    private var updatesTab: some View {
        if SparkleUpdaterService.isHomebrewInstall {
            VStack(alignment: .leading, spacing: 12) {
                Text("Installed via Homebrew")
                    .font(.headline)
                Text("This copy was installed with Homebrew, which is the source of truth for updates. In-app updating is disabled.")
                    .foregroundStyle(.secondary)
                Text("Run `brew upgrade --cask aagedal-photo-agent` in Terminal to update.")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if !SparkleUpdaterService.hasValidPublicKey {
            VStack(alignment: .leading, spacing: 12) {
                Text("Auto-updates not configured")
                    .font(.headline)
                Text("This build has no EdDSA public key embedded, so the updater is disabled. Run Sparkle's generate_keys tool and paste the public key into Info.plist before shipping.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            Form {
                Section("Current Version") {
                    LabeledContent("Installed") {
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? String(localized: "Unknown"))
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Automatic Updates") {
                    Toggle("Automatically check for updates", isOn: $sparkle.automaticallyChecksForUpdates)

                    Picker("Check frequency", selection: $sparkle.updateCheckInterval) {
                        Text("Daily").tag(TimeInterval(24 * 60 * 60))
                        Text("Weekly").tag(TimeInterval(7 * 24 * 60 * 60))
                        Text("Monthly").tag(TimeInterval(30 * 24 * 60 * 60))
                    }
                    .pickerStyle(.segmented)
                    .disabled(!sparkle.automaticallyChecksForUpdates)
                }

                Section {
                    Button("Check Now") {
                        sparkle.checkForUpdates()
                    }
                    .disabled(!sparkle.canCheckForUpdates)
                }
            }
            .formStyle(.grouped)
            .padding()
        }
    }

    // MARK: - FTP Tab

    @ViewBuilder
    private var ftpTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("FTP Servers")
                    .font(.headline)
                Spacer()
                Button {
                    ftpViewModel.startEditingConnection()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add FTP Server")
                .help("Add FTP Server")
            }

            if ftpViewModel.connections.isEmpty {
                Text("No FTP servers configured")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List {
                    ForEach(ftpViewModel.connections) { conn in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(conn.name)
                                    .font(.body)
                                Text("\(conn.useSFTP ? "sftp" : (conn.useTLS ? "ftps" : "ftp"))://\(conn.host):\(conn.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Label(
                                    conn.transportSecurity.badgeTitle,
                                    systemImage: conn.transportSecurity.isInsecure
                                        ? "exclamationmark.shield.fill"
                                        : "checkmark.shield.fill"
                                )
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(conn.transportSecurity.isInsecure ? .orange : .green)
                                if conn.useSFTP {
                                    Label("SFTP isn't available with macOS's built-in curl. Edit to switch to FTPS.", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            Spacer()
                            Button("Edit") {
                                ftpViewModel.startEditingConnection(conn)
                            }
                            Button("Delete", role: .destructive) {
                                ftpViewModel.pendingConnectionDeletion = conn
                            }
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Always render RAW files to JPEG before upload", isOn: $ftpAlwaysRenderRAW)
                Text("When on (default), RAW files render to JPEG automatically. When off, unedited RAW files upload as their original containers (and “Skip Edited” also sends edited RAW files as originals).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .sheet(isPresented: $ftpViewModel.isShowingServerForm) {
            FTPServerForm(viewModel: ftpViewModel)
        }
        .alert(
            "Delete “\(ftpViewModel.pendingConnectionDeletion?.name ?? "")”?",
            isPresented: Binding(
                get: { ftpViewModel.pendingConnectionDeletion != nil },
                set: { if !$0 { ftpViewModel.pendingConnectionDeletion = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                ftpViewModel.confirmPendingConnectionDeletion()
            }
            Button("Cancel", role: .cancel) {
                ftpViewModel.pendingConnectionDeletion = nil
            }
        } message: {
            Text("The server and its saved password are removed from this Mac. This can't be undone.")
        }
    }

    // MARK: - Templates Tab

    @ViewBuilder
    private var templatesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Storage") {
                // iCloud Templates sync overrides any chosen folder (AppPaths.templatesDirectory).
                let iCloudTemplates = ICloudSyncCoordinator.shared.templatesEnabled
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(iCloudTemplates
                             ? String(localized: "iCloud Drive (sync on)")
                             : settingsViewModel.templatesFolderPath.isEmpty
                             ? String(localized: "Default (Application Support)")
                             : settingsViewModel.templatesFolderPath)
                            .font(.callout)
                            .foregroundStyle(!iCloudTemplates && !settingsViewModel.templatesFolderPath.isEmpty ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Choose…") {
                            chooseTemplatesFolder()
                        }
                        .disabled(iCloudTemplates)
                        if !settingsViewModel.templatesFolderPath.isEmpty {
                            Button("Reset") {
                                settingsViewModel.clearTemplatesFolder()
                                templateViewModel.loadTemplates()
                                developTemplateViewModel.loadTemplates()
                            }
                            .disabled(iCloudTemplates)
                        }
                    }
                    Text(iCloudTemplates
                         ? String(localized: "Templates are stored in iCloud Drive while Templates sync is on. Turn it off in iCloud Sync to use a local or custom folder.")
                         : String(localized: "Choosing a folder switches to the templates in that folder. Existing templates are not moved or copied."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Picker("Template Type", selection: $selectedTemplateKind) {
                ForEach(TemplateKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            if templateViewModel.isCloudStorageUnavailable {
                Label(
                    "iCloud Drive is unavailable — changes can't be saved until it's back. The templates shown are this Mac's local copy and are read-only for now.",
                    systemImage: "icloud.slash"
                )
                .font(.callout)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }

            if selectedTemplateKind == .metadata {
                TemplateListView(viewModel: templateViewModel)
            } else {
                DevelopTemplateListView(viewModel: developTemplateViewModel)
            }

            GroupBox("Import / Export") {
                let isMetadata = selectedTemplateKind == .metadata
                let isEmpty = isMetadata
                    ? templateViewModel.templates.isEmpty
                    : developTemplateViewModel.templates.isEmpty
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("Export All…") {
                            if isMetadata {
                                exportTemplates()
                            } else {
                                exportDevelopTemplates()
                            }
                        }
                        .disabled(isEmpty)
                        Button("Import…") {
                            if isMetadata {
                                importTemplates()
                            } else {
                                importDevelopTemplates()
                            }
                        }
                        Spacer()
                    }
                    Text(isMetadata
                         ? String(localized: "Exports all metadata templates as a single .json bundle, or imports templates from one. Importing merges by template, with a confirmation showing how many are new or will be overwritten.")
                         : String(localized: "Exports all develop templates as a single .json bundle, or imports templates from one. Importing merges by template, with a confirmation showing how many are new or will be overwritten."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .padding()
        .sheet(isPresented: $templateViewModel.isEditing) {
            TemplateEditorView(viewModel: templateViewModel)
        }
        .sheet(isPresented: $developTemplateViewModel.isEditing) {
            DevelopTemplateEditorView(viewModel: developTemplateViewModel)
        }
        .sheet(item: $templateViewModel.pendingImportPreview) { preview in
            TemplateImportConfirmationView(
                title: "Import Metadata Templates",
                sourceFilename: preview.source.lastPathComponent,
                totalCount: preview.bundle.templates.count,
                newCount: preview.newCount,
                overwriteCount: preview.overwriteCount,
                onConfirm: {
                    templateViewModel.commitPendingImport()
                },
                onCancel: {
                    templateViewModel.cancelPendingImport()
                }
            )
        }
        .sheet(item: $developTemplateViewModel.pendingImportPreview) { preview in
            TemplateImportConfirmationView(
                title: "Import Develop Templates",
                sourceFilename: preview.source.lastPathComponent,
                totalCount: preview.bundle.templates.count,
                newCount: preview.newCount,
                overwriteCount: preview.overwriteCount,
                onConfirm: {
                    developTemplateViewModel.commitPendingImport()
                },
                onCancel: {
                    developTemplateViewModel.cancelPendingImport()
                }
            )
        }
    }

    private func chooseTemplatesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder to store templates. Pick a folder inside iCloud Drive to sync between Macs.")
        panel.prompt = String(localized: "Choose")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            await settingsViewModel.setTemplatesFolderURL(url)
            guard !Task.isCancelled else { return }
            templateViewModel.loadTemplates()
            developTemplateViewModel.loadTemplates()
        }
    }

    private func exportTemplates() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "AagedalTemplates.json"
        panel.message = String(localized: "Export all templates as a JSON bundle")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        templateViewModel.exportAll(to: url)
    }

    private func importTemplates() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "Select a templates bundle (.json)")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        templateViewModel.preparePreview(from: url)
    }

    private func exportDevelopTemplates() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "AagedalDevelopTemplates.json"
        panel.message = String(localized: "Export all develop templates as a JSON bundle")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        developTemplateViewModel.exportAll(to: url)
    }

    private func importDevelopTemplates() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "Select a develop templates bundle (.json)")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        developTemplateViewModel.preparePreview(from: url)
    }
}

private struct KnownPeoplePrivacyDisclosureView: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("How Known People uses face data", systemImage: "person.crop.square")
                .font(.title2.weight(.semibold))

            disclosureRow(
                icon: "desktopcomputer",
                title: "Processed on this Mac",
                text: "Face detection, grouping, and Known People matching run on this Mac."
            )
            disclosureRow(
                icon: "internaldrive",
                title: "Saved in two places",
                text: "Each scanned photo folder gets a hidden .face_data folder containing face positions, feature vectors, groups, and thumbnails. Known People separately saves names, face-only feature vectors, and reference thumbnails in the app’s managed database. If you enable reusable face crops, new enrollments also save wider crops in a separate store that follows People Library exports and iCloud sync."
            )
            disclosureRow(
                icon: "clock.arrow.circlepath",
                title: "Kept until you remove it",
                text: "Folder scan data follows the auto-delete setting and can be deleted from the Faces view. Known People remains until you remove people or clear its database. Reusable crops can also be deleted by turning their option off. Exported ZIP files and earlier iCloud generations are separate copies."
            )
            disclosureRow(
                icon: "icloud",
                title: "iCloud is optional",
                text: "Known People stays on this Mac unless you separately confirm iCloud sync. Sync uploads its names, face-only feature vectors, reference thumbnails, and optional reusable face crops. Folder scan data and clothing features are not uploaded by that setting."
            )

            HStack {
                Spacer()
                Button("Continue") { onContinue() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func disclosureRow(icon: String, title: LocalizedStringKey, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .frame(width: 24)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TemplateImportConfirmationView: View {
    let title: LocalizedStringKey
    let sourceFilename: String
    let totalCount: Int
    let newCount: Int
    let overwriteCount: Int
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("From: \(sourceFilename)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("\(totalCount) templates in bundle")
                    .font(.callout)
                Text("\(newCount) new")
                    .font(.callout)
                    .foregroundStyle(.green)
                Text("\(overwriteCount) will overwrite existing templates")
                    .font(.callout)
                    .foregroundStyle(overwriteCount > 0 ? .orange : .secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                Button("Import") { onConfirm() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// Ensures the AppKit Settings window supports free resizing and the green zoom/expand
/// button, even when SwiftUI's `Settings` scene applies non-resizable defaults.
@MainActor
enum SettingsWindowResizability {
    static let minContentSize = NSSize(width: 720, height: 560)

    static func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        if let zoomButton = window.standardWindowButton(.zoomButton), !zoomButton.isEnabled {
            zoomButton.isEnabled = true
        }
        var behavior = window.collectionBehavior
        behavior.remove([.fullScreenNone, .fullScreenAuxiliary])
        behavior.insert(.fullScreenPrimary)
        if window.collectionBehavior != behavior {
            window.collectionBehavior = behavior
        }
        if window.contentMinSize.width < minContentSize.width || window.contentMinSize.height < minContentSize.height {
            window.contentMinSize = minContentSize
        }
        window.contentMaxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
    }
}

private struct SettingsWindowResizabilityEnabler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        WindowResizabilityObserverView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            SettingsWindowResizability.configure(window)
        }
    }

    private final class WindowResizabilityObserverView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            SettingsWindowResizability.configure(window)
            // SwiftUI's Settings scene can re-disable the zoom button on the next runloop
            // tick after first appearance; re-apply once it settles.
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                SettingsWindowResizability.configure(window)
            }
        }
    }
}

private struct DevelopSectionInsertionIndicator: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
