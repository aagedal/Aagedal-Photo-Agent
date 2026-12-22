import Foundation

enum ImportFileTypeFilter: String, CaseIterable, Sendable {
    case rawOnly = "RAW Only"
    case jpegOnly = "JPEG Only"
    case both = "Both"
}

enum ImportConflictPolicy: String, CaseIterable, Sendable {
    case skipExisting = "skipExisting"
    case renameWithSuffix = "renameWithSuffix"
    case overwrite = "overwrite"

    var displayName: String {
        switch self {
        case .skipExisting:
            return "Skip Existing"
        case .renameWithSuffix:
            return "Rename"
        case .overwrite:
            return "Overwrite"
        }
    }

    var description: String {
        switch self {
        case .skipExisting:
            return "Skip files that already exist at the destination."
        case .renameWithSuffix:
            return "Keep both files by appending a numeric suffix."
        case .overwrite:
            return "Replace files that already exist at the destination."
        }
    }
}

enum CopyVerificationMode: String, CaseIterable, Sendable {
    case off
    case on

    var displayName: String {
        switch self {
        case .off: return "Off"
        case .on: return "On"
        }
    }

    var description: String {
        switch self {
        case .off:
            return "Skip verification. Faster, but silent corruption can go undetected."
        case .on:
            return "Hash each file with SHA-256 during copy and re-read the destination to confirm. Recommended for memory-card ingest."
        }
    }
}

enum ImportDateFolderGrouping: String, CaseIterable, Sendable {
    case none
    case year
    case month

    var displayName: String {
        switch self {
        case .none: return "None"
        case .year: return "Year"
        case .month: return "Month"
        }
    }

    var description: String {
        switch self {
        case .none:
            return "Each date group will be imported under the destination base."
        case .year:
            return "Each date group will be imported under <year>/<date>."
        case .month:
            return "Each date group will be imported under <year>/<month>/<date>."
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
        case .off: return "Off"
        case .fast: return "Fast"
        case .advanced: return "Advanced"
        }
    }

    var description: String {
        switch self {
        case .off:
            return "Import photos without applying Develop adjustments."
        case .fast:
            return "Runs face-aware Fast Auto Draft in the background on imported photos."
        case .advanced:
            return "Runs Advanced Auto Draft (Vision subject/scene analysis + optional local vision model) on imported photos."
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
        let formatter = DateFormatter()
        // POSIX: a Buddhist or Japanese system calendar must not name the folder "2569-10-27".
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: Date())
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
