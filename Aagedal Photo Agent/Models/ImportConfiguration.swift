import Foundation

enum ImportFileTypeFilter: String, CaseIterable, Sendable {
    case rawOnly = "RAW Only"
    case jpegOnly = "JPEG Only"
    case both = "Both"

    /// Localized label for UI. `rawValue` is persisted — never show it directly.
    var displayName: String {
        switch self {
        case .rawOnly: return String(localized: "RAW Only")
        case .jpegOnly: return String(localized: "JPEG Only")
        case .both: return String(localized: "Both", comment: "Import file-type filter: RAW and JPEG")
        }
    }
}

enum ImportConflictPolicy: String, CaseIterable, Sendable {
    case skipExisting = "skipExisting"
    case renameWithSuffix = "renameWithSuffix"
    case overwrite = "overwrite"

    var displayName: String {
        switch self {
        case .skipExisting:
            return String(localized: "Skip Existing")
        case .renameWithSuffix:
            return String(localized: "Rename")
        case .overwrite:
            return String(localized: "Overwrite")
        }
    }

    var description: String {
        switch self {
        case .skipExisting:
            return String(localized: "Skip files that already exist at the destination.")
        case .renameWithSuffix:
            return String(localized: "Keep both files by appending a numeric suffix.")
        case .overwrite:
            return String(localized: "Replace files that already exist at the destination.")
        }
    }
}

enum CopyVerificationMode: String, CaseIterable, Sendable {
    case off
    case on

    var displayName: String {
        switch self {
        case .off: return String(localized: "Off")
        case .on: return String(localized: "On")
        }
    }

    var description: String {
        switch self {
        case .off:
            return String(localized: "Skip verification. Faster, but silent corruption can go undetected.")
        case .on:
            return String(localized: "Hash each file with SHA-256 during copy and re-read the destination to confirm. Recommended for memory-card ingest.")
        }
    }
}

enum ImportDateFolderGrouping: String, CaseIterable, Sendable {
    case none
    case year
    case month

    var displayName: String {
        switch self {
        case .none: return String(localized: "None")
        case .year: return String(localized: "Year")
        case .month: return String(localized: "Month")
        }
    }

    var description: String {
        switch self {
        case .none:
            return String(localized: "Each date group will be imported under the destination base.")
        case .year:
            return String(localized: "Each date group will be imported under <year>/<date>.")
        case .month:
            return String(localized: "Each date group will be imported under <year>/<month>/<date>.")
        }
    }
}

struct BackupDestination: Sendable, Equatable, Identifiable {
    var url: URL
    var verifyAfterWrite: Bool = true
    var id: String { url.standardizedFileURL.path }
}

/// Optional automatic background Auto Draft run after an import finishes copying photos.
nonisolated enum ImportAutoDraftMode: String, CaseIterable, Sendable {
    case off
    case fast
    case advanced

    var displayName: String {
        switch self {
        case .off: return String(localized: "Off")
        case .fast: return String(localized: "Fast")
        case .advanced: return String(localized: "Advanced")
        }
    }

    var description: String {
        switch self {
        case .off:
            return String(localized: "Import photos without applying Develop adjustments.")
        case .fast:
            return String(localized: "Runs face-aware Fast Auto Draft in the background on imported photos.")
        case .advanced:
            return String(localized: "Runs Advanced Auto Draft (Vision subject/scene analysis + optional local vision model) on imported photos.")
        }
    }

    var draftOptions: AutoDevelopDraftOptions? {
        switch self {
        case .off: return nil
        case .fast: return .all
        case .advanced: return .advanced
        }
    }
}

/// UserInfo keys posted with `.importStarted` when opening imported folders as tabs.
nonisolated enum ImportStartedUserInfoKey {
    static let importedFolders = "importedFolders"
}

/// UserInfo keys posted with `.importCompleted` when post-import automation is requested.
nonisolated enum ImportCompletedUserInfoKey {
    static let autoDraftMode = "autoDraftMode"
    static let autoFaceScanAfterImport = "autoFaceScanAfterImport"
    static let importedImageURLs = "importedImageURLs"
    static let importedFolders = "importedFolders"
}

struct ImportConfiguration {
    /// New installs import into ~/Pictures. Earlier versions defaulted to ~/Photos; keep using it
    /// when it already exists so imports and mirrored RAW archives stay in the same tree.
    nonisolated static var defaultDestinationURL: URL {
        let fileManager = FileManager.default
        let legacy = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Photos", isDirectory: true)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return legacy
        }
        return fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
    }

    var sourceURL: URL?
    /// Optional additional memory cards or media folders. Their RAW/JPEG files participate in
    /// the selected file-type filter, and any Sony WAV files participate in exposure association.
    var additionalSourceURLs: [URL] = []
    /// Compatibility accessor for the first additional media source. Multi-card flows read
    /// `additionalSourceURLs`.
    var voiceMemoSourceURL: URL? {
        get { additionalSourceURLs.first }
        set {
            if let newValue {
                if additionalSourceURLs.isEmpty {
                    additionalSourceURLs = [newValue]
                } else {
                    additionalSourceURLs[0] = newValue
                }
            } else if !additionalSourceURLs.isEmpty {
                additionalSourceURLs.removeFirst()
            }
        }
    }
    var destinationBaseURL: URL = ImportConfiguration.defaultDestinationURL
    var importTitle: String = ""
    var fileTypeFilter: ImportFileTypeFilter = .both {
        didSet { AppDefaults.store.set(fileTypeFilter.rawValue, forKey: UserDefaultsKeys.importFileTypeFilter) }
    }
    var conflictPolicy: ImportConflictPolicy = .renameWithSuffix {
        didSet { AppDefaults.store.set(conflictPolicy.rawValue, forKey: UserDefaultsKeys.importConflictPolicy) }
    }
    var createSubFolders: Bool = true {
        didSet { AppDefaults.store.set(createSubFolders, forKey: UserDefaultsKeys.importCreateSubFolders) }
    }
    var applyMetadata: Bool = false
    var processVariables: Bool = false {
        didSet { AppDefaults.store.set(processVariables, forKey: UserDefaultsKeys.importProcessVariables) }
    }
    var metadata: IPTCMetadata = IPTCMetadata()
    var openFolderAfterImport: Bool = true
    var verificationMode: CopyVerificationMode = .on {
        didSet { AppDefaults.store.set(verificationMode.rawValue, forKey: UserDefaultsKeys.importVerificationMode) }
    }
    /// Additional mirror destinations copied during import (second drives, RAID, NAS).
    var backupDestinations: [BackupDestination] = [] {
        didSet {
            if let first = backupDestinations.first {
                AppDefaults.store.set(first.verifyAfterWrite, forKey: UserDefaultsKeys.importBackupVerifyAfterWrite)
            }
        }
    }
    /// Compatibility accessor for the first backup destination. Multi-backup flows read
    /// `backupDestinations`.
    var backupDestination: BackupDestination? {
        get { backupDestinations.first }
        set {
            if let newValue {
                if backupDestinations.isEmpty {
                    backupDestinations = [newValue]
                } else {
                    backupDestinations[0] = newValue
                }
            } else {
                backupDestinations = []
            }
        }
    }
    var skipPreviouslyImported: Bool = true {
        didSet { AppDefaults.store.set(skipPreviouslyImported, forKey: UserDefaultsKeys.importSkipPreviouslyImported) }
    }
    var autoDraftMode: ImportAutoDraftMode = .off {
        didSet { AppDefaults.store.set(autoDraftMode.rawValue, forKey: UserDefaultsKeys.importAutoDraftMode) }
    }
    var autoFaceScanAfterImport: Bool = false {
        didSet { AppDefaults.store.set(autoFaceScanAfterImport, forKey: UserDefaultsKeys.importAutoFaceScan) }
    }

    var destinationFolderName: String {
        // POSIX: a Buddhist or Japanese system calendar must not name the folder "2569-10-27".
        let dateStr = POSIXDateFormatters.formatISODateOnly(Date())
        let title = importTitle.trimmingCharacters(in: .whitespaces)
        if title.isEmpty {
            return dateStr
        }
        return "\(dateStr) \u{2013} \(title)"
    }

    var destinationFolderURL: URL {
        destinationBaseURL.appendingPathComponent(destinationFolderName)
    }
}
