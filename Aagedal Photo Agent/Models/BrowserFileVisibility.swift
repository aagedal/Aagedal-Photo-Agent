import Foundation
import UniformTypeIdentifiers

nonisolated enum BrowserFileVisibility: String, CaseIterable, Sendable {
    case photos, media, all
    var title: String {
        switch self {
        case .photos: String(localized: "Photos")
        case .media: String(localized: "All media files")
        case .all: String(localized: "All files")
        }
    }
    static func saved() -> Self {
        if let value = AppDefaults.store.string(forKey: UserDefaultsKeys.browserFileVisibility), let mode = Self(rawValue: value) { return mode }
        return AppDefaults.store.bool(forKey: UserDefaultsKeys.showAllFiles) ? .all : .photos
    }
    /// 2.x only knows the legacy Bool; mirror it so a synced 2.x Mac follows "All files".
    var legacyShowAllFiles: Bool { self == .all }
    static func isVideo(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
    }
    /// Non-photo media shown in "All media files" alongside supported photos (videos and
    /// view-only image documents such as PSD/PSB).
    static func isAdditionalMedia(_ url: URL) -> Bool {
        isVideo(url) || SupportedImageFormats.isViewOnlyImage(url: url)
    }
}
