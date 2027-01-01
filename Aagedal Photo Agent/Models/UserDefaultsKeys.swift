import Foundation

nonisolated enum UserDefaultsKeys {
    // MARK: - Local automation
    /// Versioned enablement and authorized-root record shared with the bundled STDIO helper.
    static let mcpAuthorizationConfiguration = "automation.mcp.authorization.v1"

    // MARK: - External Editor
    static let defaultExternalEditor = "defaultExternalEditor"
    static let defaultEditDestination = "defaultEditDestination"

    // MARK: - Metadata Write Mode
    /// Top-level preset (simple / professional / custom). Drives mode resolution; the
    /// per-category keys below apply only under `.custom`.
    static let metadataWritePreset = "metadataWritePreset"
    /// `[ColorLabel.rawValue: String]`, the text written to XMP Label; absent = Photo Mechanic names.
    static let colorLabelNames = "colorLabelNames"
    static let metadataWriteMode = "metadataWriteMode"
    static let metadataWriteModeNonC2PA = "metadataWriteModeNonC2PA"
    static let metadataWriteModeC2PA = "metadataWriteModeC2PA"
    /// Custom-preset RAW write mode (RAW files, any C2PA status).
    static let metadataWriteModeRaw = "metadataWriteModeRaw"

    // MARK: - Automation
    /// Settings ▸ Automation shows its review, history and recovery sections.
    static let automationShowsAdvanced = "automationShowsAdvanced"

    // MARK: - Description Assistant
    /// Last caption language chosen in the Description Assistant (single and batch).
    static let descriptionAssistantLanguage = "descriptionAssistant.language"

    // MARK: - Face Recognition
    static let browserFaceBarCollapsed = "browserFaceBarCollapsed"
    static let faceCleanupPolicy = "faceCleanupPolicy"
    static let faceMinConfidence = "faceMinConfidence"
    static let faceMinFaceSize = "faceMinFaceSize"
    /// Minimum face capture-quality (0...1) to keep a detected face — drops too-blurry faces.
    static let faceMinQuality = "faceMinQuality"
    /// When true, face detection also runs Vision over overlapping image tiles and merges the
    /// results, recovering faces the single whole-image pass misses (small/off-angle faces in
    /// group shots). This is the Thorough scan mode; Fast mode is the default.
    static let faceTiledDetection = "faceTiledDetection"

    // Retired in the v2.0 face-recognition rewrite (single CoreML embedder + one clustering
    // algorithm). Constants kept for one release so old stored prefs decode cleanly; no longer
    // read, written, or synced.
    static let faceClothingClusteringThreshold = "faceClothingClusteringThreshold"
    static let faceRecognitionMode = "faceRecognitionMode"
    static let auraFaceUserRemoved = "auraFaceUserRemoved"
    static let faceFaceWeight = "faceFaceWeight"
    static let faceClusteringAlgorithm = "faceClusteringAlgorithm"
    static let faceQualityGateThreshold = "faceQualityGateThreshold"
    static let faceUseQualityWeightedEdges = "faceUseQualityWeightedEdges"
    static let faceClothingSecondPassAttachToExisting = "faceClothingSecondPassAttachToExisting"

    // MARK: - Known People
    /// Last embedding-space version admitted to the Known People store. The legacy v2 -> v3
    /// transition starts fresh after backup; subsequent upgrades preserve per-model examples.
    static let knownPeopleEmbeddingVersion = "knownPeople.embeddingVersion"
    static let knownPeopleMinConfidence = "knownPeopleMinConfidence"
    /// Opt-in, local-only retention of reusable face crops captured during Known People enrollment.
    static let knownPeopleRetainUpgradeSources = "knownPeople.retainUpgradeSources"
    /// Version of the first-use face-data disclosure the user has viewed.
    static let knownPeopleDisclosureAcknowledgedVersion = "knownPeople.disclosureAcknowledgedVersion"
    /// Version of the explicit Known People iCloud transfer confirmation the user accepted.
    /// This preference stays local and is deliberately excluded from portable preference sync.
    static let knownPeopleICloudConsentVersion = "knownPeople.iCloudConsentVersion"
    /// Retired: matching is now always automatic. Kept for one release for clean decoding.
    static let knownPeopleMode = "knownPeopleMode"

    // MARK: - Sports Tagging (jersey-number detection)
    /// True when the scan also detects jersey numbers + team colours.
    static let sportsModeEnabled = "sports.modeEnabled"
    /// Minimum Vision OCR confidence (0...1) to accept a recognised number.
    static let sportsOCRConfidenceThreshold = "sports.ocrConfidenceThreshold"
    /// Minimum number-box height as a fraction of image height, to skip tiny noise.
    static let sportsNumberMinHeightFraction = "sports.numberMinHeightFraction"
    /// Max CIELAB ΔE for a sampled jersey colour to count as matching a kit colour.
    static let sportsColorDistanceThreshold = "sports.colorDistanceThreshold"

    // MARK: - Favorites, Recent & FTP
    static let favoriteFolders = "favoriteFolders"
    static let recentFolders = "recentFolders"
    static let ftpConnections = "ftpConnections"
    static let lastUsedFTPConnectionID = "lastUsedFTPConnectionID"
    static let ftpUploadHistory = "ftpUploadHistory"
    static let activityHistory = "activityHistory"
    /// When set (default true), RAW files are always rendered to JPEG before upload, even
    /// when "Skip Edited" is selected in the upload dialog.
    static let ftpAlwaysRenderRAW = "ftpAlwaysRenderRAW"
    /// When set (default true), metadata variables (e.g. `{seq}`, `{filename}`) are resolved
    /// before uploading files via FTP.
    static let ftpProcessVariablesBeforeUpload = "ftpProcessVariablesBeforeUpload"

    // MARK: - AI Masks
    /// Raw value of `AIMaskEngine`: which model click-to-select AI masks use (developer comparison).
    static let aiMaskEngine = "develop.aiMaskEngine"

    // MARK: - Required Metadata
    /// Legacy: JSON-encoded `[MetadataFieldID]` the user considered mandatory. Superseded by
    /// `metadataRequirementLevels`; still read once to migrate those fields to `.require`.
    static let requiredMetadataFields = "requiredMetadataFields"
    /// JSON-encoded `[FieldKey.rawValue: MetadataRequirementLevel.rawValue]`. The global 3-state
    /// (Optional / Warn / Require) config driving the browser's Required Metadata filter and the FTP
    /// upload checks. Fields absent from the map are `.optional`.
    static let metadataRequirementLevels = "metadataRequirementLevels"
    static let metadataMinimumLengths = "metadataMinimumLengths"
    /// Raw values of IPTC fields hidden from the editable metadata panel.
    static let hiddenIPTCMetadataFields = "hiddenIPTCMetadataFields"
    /// Raw values of structured groups (Creator Contact, Location Created/Shown) hidden from
    /// the editable metadata panel.
    static let hiddenStructuredEditorialSections = "hiddenStructuredEditorialSections"
    /// Ordered raw values of fields in the editable metadata panel and Caption navigator.
    static let iptcMetadataFieldOrder = "iptcMetadataFieldOrder"

    // MARK: - Browser
    static let rawRenderAsHDR = "rawRenderAsHDR"
    static let rawDecodeProfile = "rawDecodeProfile"
    static let rawDecoderVersionPreference = "rawDecoderVersionPreference"
    static let showAllFiles = "showAllFiles" // Legacy preference, retained for migration.
    static let browserFileVisibility = "browserFileVisibility"
    static let browserAlwaysShowSubfolders = "browserAlwaysShowSubfolders"
    static let lastPrimaryWorkspaceTab = "lastPrimaryWorkspaceTab"
    static let planningVisibleDayCount = "planningVisibleDayCount"
    static let thumbnailSortOrder = "thumbnailSortOrder"
    static let thumbnailSortReversed = "thumbnailSortReversed"
    static let browserSearchMode = "browserSearchMode"
    static let contentSearchShowsAllRanked = "contentSearchShowsAllRanked"
    static let contentSearchQueryLanguage = "contentSearchQueryLanguage"
    static let thumbnailScale = "thumbnailScale"
    static let browserGridLayoutMode = "browserGridLayoutMode"
    static let browserShowFilenames = "browserShowFilenames"
    static let browserColorLabelStyle = "browserColorLabelStyle"
    static let browserStarRatingStyle = "browserStarRatingStyle"
    static let previewMode = "previewMode"
    static let showOriginalThumbnails = "showOriginalThumbnails"
    static let fullScreenHideOverlays = "fullScreenHideOverlays"
    static let lastScopeMode = "lastScopeMode"
    static let scopesExpanded = "scopesExpanded"
    static let technicalMetadataExpanded = "technicalMetadataExpanded"
    static let luminanceRangeExpanded = "luminanceRangeExpanded"
    /// Comma-separated `ScopeViewModel.ScopeMode` raw values shown simultaneously in Develop's sidebar.
    static let developSidebarScopes = "developSidebarScopes"
    static let developSidebarScopeOrder = "developSidebarScopeOrder"
    /// Comma-separated `ScopeViewModel.ScopeMode` raw values shown simultaneously in Analysis's scopes inspector.
    static let analysisSidebarScopes = "analysisSidebarScopes"
    static let analysisSidebarScopeOrder = "analysisSidebarScopeOrder"
    static let metadataPanelWidth = "metadataPanelWidth"
    /// Local-only saved browser tab/split layout and open folders (with security-scoped bookmarks).
    static let browserPaneSession = "browserPaneSession.v1"
    /// Local-only path of the last image actively edited (Develop) or reviewed (Review),
    /// used to pre-select that image in Organize on next launch if it still exists.
    static let lastSessionImagePath = "lastSessionImagePath.v1"
    /// True → full-screen viewer uses nearest-neighbor (pixel) magnification;
    /// false (default) → linear/bilinear smoothing.
    static let imageScalingNearestNeighbor = "imageScalingNearestNeighbor"
    /// Raw values of optional Develop sliders hidden from the adjustment panel.
    static let hiddenDevelopSliders = "hiddenDevelopSliders"
    /// Ordered raw values of the major Global Develop inspector sections.
    static let developSectionOrder = "developSectionOrder"

    // MARK: - Clean Feed (secondary-display output)
    /// CGDirectDisplayID of the screen the clean-feed window should occupy.
    /// Stored as an Int; 0 / absent means "first available external display".
    static let cleanFeedDisplayID = "cleanFeedDisplayID"
    /// ComparisonLayout raw value used by the passive secondary-display output.
    static let cleanFeedComparisonLayout = "cleanFeedComparisonLayout"

    // MARK: - Multi-Select Behavior
    static let multiSelectKeywordsMode = "multiSelectKeywordsMode"
    static let multiSelectPersonShownMode = "multiSelectPersonShownMode"

    // MARK: - Format & Compression
    static let exportFormatSDR = "exportFormatSDR"
    static let exportFormatHDR = "exportFormatHDR"
    static let exportQualitySDR = "exportQualitySDR"
    static let exportQualityHDR = "exportQualityHDR"
    static let exportTIFFCompression = "exportTIFFCompression"
    static let exportColorGamutSDR = "exportColorGamutSDR"
    static let exportColorGamutHDR = "exportColorGamutHDR"
    static let exportResolutionLimit = "exportResolutionLimit"
    static let exportEditVersionsMode = "exportEditVersionsMode"

    // MARK: - Export Location
    static let exportLocationMode = "exportLocationMode"
    static let exportCustomSubfolderName = "exportCustomSubfolderName"
    static let exportSpecificFolderBookmark = "exportSpecificFolderBookmark"
    static let rawArchiveLocationMode = "rawArchiveLocationMode"
    static let rawArchiveSourceRootBookmark = "rawArchiveSourceRootBookmark"
    static let rawArchiveRootBookmark = "rawArchiveRootBookmark"

    // MARK: - C2PA Signing
    static let c2paCertificatePath = "c2paCertificatePath"
    static let c2paCertificateSubject = "c2paCertificateSubject"
    static let c2paCertificateExpiry = "c2paCertificateExpiry"
    static let c2paDefaultAuthor = "c2paDefaultAuthor"
    static let c2paUseTestCertificate = "c2paUseTestCertificate"
    static let c2paTrustListLastRefreshed = "c2paTrustListLastRefreshed"
    static let c2paTrustListLastError = "c2paTrustListLastError"

    // MARK: - Templates
    static let templatesFolderBookmark = "templatesFolderBookmark"

    // MARK: - Variable Processing
    static let addJobIdToKeywords = "addJobIdToKeywords"
    static let creatorInitials = "creatorInitials"
    static let variableAffixRules = "variableAffixRules"
    static let variableListSeparators = "variableListSeparators"
    /// The photographer's own words for left-to-right name lists; empty follows the caption language.
    static let captionDirectionPhrase = "captionNameList.directionPhrase"
    static let captionNameConjunction = "captionNameList.conjunction"
    static let inlineMentionMemory = "inlineMentionMemory"
    static let showMetadataVariableProvenance = "showMetadataVariableProvenance"

    // MARK: - Caption Code Replacement
    /// Versioned non-secret `CodeReplacementConfiguration` JSON.
    static let codeReplacementConfiguration = "caption.codeReplacement.configuration"
    /// Opaque security-scoped bookmark bytes, deliberately stored outside the configuration.
    static let codeReplacementSourceBookmark = "caption.codeReplacement.sourceBookmark"

    // MARK: - Reverse Geocoding
    /// Output language for GPS→City/Country lookup. Token decoded by
    /// `ReverseGeocodeLanguage` ("system" or a BCP-47 code). Absent → `.system`.
    static let reverseGeocodeLanguage = "reverseGeocodeLanguage"
    /// When true, names resolve from the offline GeoNames database (no network; city
    /// names stay English). When false (default), Apple's online geocoder is used and
    /// localizes both city and country. Read directly from UserDefaults by `GeocodingService`.
    static let reverseGeocodeOfflineEnabled = "reverseGeocodeOfflineEnabled"

    // MARK: - Import Verification & Backup
    static let importVerificationMode = "importVerificationMode"
    static let importDestinationBookmark = "importDestinationBookmark"
    static let webImportDestinationBookmark = "webImportDestinationBookmark"
    static let importBackupBookmark = "importBackupBookmark"
    static let importBackupBookmarks = "importBackupBookmarks"
    static let importBackupVerifyAfterWrite = "importBackupVerifyAfterWrite"
    static let editedFolderBackupBookmark = "editedFolderBackupBookmark"
    static let importFileTypeFilter = "importFileTypeFilter"
    static let importConflictPolicy = "importConflictPolicy"
    static let importCreateSubFolders = "importCreateSubFolders"
    static let importSortByDate = "importSortByDate"
    static let importGroupByYear = "importGroupByYear"
    static let importDateFolderGrouping = "importDateFolderGrouping"
    static let importSkipPreviouslyImported = "importSkipPreviouslyImported"
    static let importSplitShootsIntoSubfolders = "importSplitShootsIntoSubfolders"
    static let importAutoDraftMode = "importAutoDraftMode"
    static let importAutoFaceScan = "importAutoFaceScan"
    static let importProcessVariables = "importProcessVariables"

    // MARK: - Quick List Bookmarks
    static let keywordsListBookmark = "keywordsListBookmark"
    static let personShownListBookmark = "personShownListBookmark"
    static let copyrightListBookmark = "copyrightListBookmark"
    static let creatorListBookmark = "creatorListBookmark"
    static let creditListBookmark = "creditListBookmark"
    static let cityListBookmark = "cityListBookmark"
    static let countryListBookmark = "countryListBookmark"
    static let eventListBookmark = "eventListBookmark"

    // MARK: - Approved Lists
    // Per-field keys are also derived by ApprovedListField. The constants below
    // exist for grep-ability against the codebase. v2 keys (remoteURL,
    // refreshInterval, lastRefreshed) are declared via ApprovedListField only.
    static let approvedKeywordsEnabled  = "approvedList.keywords.enabled"
    static let approvedKeywordsBookmark = "approvedList.keywords.bookmark"
    static let approvedKeywordsMode     = "approvedList.keywords.mode"
    static let approvedKeywordsAllowStructuredBypass = "approvedList.keywords.allowStructuredBypass"

    // MARK: - Structured Keywords (PhotoMechanic-style tree)
    static let structuredKeywordsBookmark = "structuredKeywords.bookmark"
    static let structuredPersonShownCategoriesAsKeywords = "structuredPersonShown.categoriesAsKeywords"
    /// "automatic" or a language code (`PersonNamesCategoryLanguage`) for categories the app
    /// creates in Person Names, such as a team's sport when a team is added.
    static let structuredPersonShownCategoryLanguage = "structuredPersonShown.categoryLanguage"
    /// [TeamSport raw value: category path] where each sport's teams were last added in Person
    /// Names, so the next team of that sport lands next to them. Kept out of the text file.
    static let structuredPersonShownSportCategoryPaths = "structuredPersonShown.sportCategoryPaths"

    // MARK: - Keyword Lists Sync & Migration
    /// True when the user has opted in to syncing keyword lists via iCloud.
    static let keywordListsICloudEnabled = "keywordLists.iCloudEnabled"
    /// One-shot marker: bumped after the first launch that migrated the legacy
    /// bookmark-based quick/approved/structured files into the managed store.
    static let keywordListsMigratedVersion = "keywordLists.migratedVersion"
    /// Stable per-list migration identifiers. Successful lists remain complete
    /// while failed sources retry on a later launch.
    static let keywordListsMigrationCompletedKeys = "keywordLists.migrationCompletedKeys"
    /// Relative paths of keyword lists the user emptied on purpose. The launch recovery
    /// prompt ignores them until they have content again.
    static let keywordListsDeliberatelyCleared = "keywordLists.deliberatelyCleared"

    // MARK: - iCloud Sync (per-category opt-in; local-only, never synced)
    /// True when app preferences are mirrored via NSUbiquitousKeyValueStore.
    static let preferencesICloudEnabled = "preferences.iCloudEnabled"
    /// True when metadata templates live in the iCloud ubiquity container.
    static let templatesICloudEnabled = "templates.iCloudEnabled"
    /// True when the Known People database lives in the iCloud ubiquity container.
    static let knownPeopleICloudEnabled = "knownPeople.iCloudEnabled"
    /// Last resolved immutable Known People cloud generation for fast startup. The cloud
    /// pointer remains authoritative and refresh replaces this local-only cache.
    static let knownPeopleICloudGenerationID = "knownPeople.iCloudGenerationID"
    /// True when the Teams library lives in the iCloud ubiquity container.
    static let teamsICloudEnabled = "teams.iCloudEnabled"
    /// True when the Watermark library lives in the iCloud ubiquity container.
    static let watermarksICloudEnabled = "watermarks.iCloudEnabled"
    /// True when the Events library lives in the iCloud ubiquity container.
    static let eventsICloudEnabled = "events.iCloudEnabled"
}
