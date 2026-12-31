import Foundation

/// Where rendered/signed/exported files are written.
nonisolated enum ExportLocationMode: String, CaseIterable, Identifiable, Sendable {
    /// Prompt for a destination folder once per export; write files directly into it.
    case askOnSave = "askOnSave"
    /// Write every export directly into one folder chosen once in Settings.
    case specificFolder = "specificFolder"
    /// Write each file next to its source file.
    case sameAsOriginal = "sameAsOriginal"
    /// Write into a sub-folder of the source folder with an exact user-typed name.
    case customSubfolder = "customSubfolder"
    /// Write into a sub-folder automatically named after the export format (default).
    case formatSubfolder = "formatSubfolder"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .askOnSave: return String(localized: "Ask on Save")
        case .specificFolder: return String(localized: "Specific Folder")
        case .sameAsOriginal: return String(localized: "Same Folder as Original")
        case .customSubfolder: return String(localized: "Custom Sub-folder")
        case .formatSubfolder: return String(localized: "Sub-folder Named After Format")
        }
    }

    var description: String {
        switch self {
        case .askOnSave: return String(localized: "Choose a destination folder each time you export. Files are written directly into the folder you pick.")
        case .specificFolder: return String(localized: "Write every export directly into the folder you choose here, wherever the source photos are.")
        case .sameAsOriginal: return String(localized: "Write exported files alongside each source file, in the same folder.")
        case .customSubfolder: return String(localized: "Write into a sub-folder of the source folder with a name you choose.")
        case .formatSubfolder: return String(localized: "Write into a sub-folder automatically named after the export format (e.g. Edited_JPEG).")
        }
    }
}

/// Where the contextual “Archive RAW as…” command writes its output.
nonisolated enum RAWArchiveLocationMode: String, CaseIterable, Identifiable, Sendable {
    /// Put archives in an `Archive` directory inside each source work folder.
    case workFolderArchive = "workFolderArchive"
    /// Recreate the work folder's path below a separately selected archive root.
    case mirroredArchiveRoot = "mirroredArchiveRoot"
    /// Ask for one destination folder for each archive batch.
    case askEveryTime = "askEveryTime"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .workFolderArchive: return String(localized: "Archive Sub-folder in Work Folder")
        case .mirroredArchiveRoot: return String(localized: "Separate Archive with Mirrored Structure")
        case .askEveryTime: return String(localized: "Ask Every Time")
        }
    }

    var description: String {
        switch self {
        case .workFolderArchive:
            return String(localized: "Save into an Archive sub-folder inside the folder containing each source RAW.")
        case .mirroredArchiveRoot:
            return String(localized: "Mirror the source folder's path below the main ingest folder into a separate Archive root.")
        case .askEveryTime:
            return String(localized: "Choose one destination folder whenever you start a RAW archive batch.")
        }
    }
}
