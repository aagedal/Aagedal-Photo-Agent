import AppKit
import SwiftUI

/// The app's user-interface language. "System" follows the macOS language order
/// (including the per-app choice in System Settings › General › Language & Region);
/// any other choice writes this app's `AppleLanguages` override.
///
/// This is UI language only. Data written into photos (IPTC/XMP values, keyword and
/// Person Names files) never follows it.
nonisolated enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case norwegian = "nb"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case chineseSimplified = "zh-Hans"

    var id: String { rawValue }

    /// Language names are shown in their own language (as macOS does), except "System".
    var displayName: String {
        switch self {
        case .system: return String(localized: "System Default", comment: "App language picker: follow the macOS language")
        case .english: return "English"
        case .norwegian: return "Norsk (bokmål)"
        case .german: return "Deutsch"
        case .french: return "Français"
        case .spanish: return "Español"
        case .chineseSimplified: return "简体中文"
        }
    }

    private static let appleLanguagesKey = "AppleLanguages"

    /// The override stored in this app's own defaults domain (not the global one).
    /// Deliberately `UserDefaults.standard`: `AppleLanguages` is read by Foundation
    /// from the app domain at launch, so it cannot live in `AppDefaults.store`.
    static var current: AppLanguage {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let domain = UserDefaults.standard.persistentDomain(forName: bundleID),
              let languages = domain[appleLanguagesKey] as? [String],
              let first = languages.first else {
            return .system
        }
        return AppLanguage(rawValue: first)
            ?? allCases.first { $0 != .system && first.hasPrefix($0.rawValue) }
            ?? .system
    }

    static func apply(_ language: AppLanguage) {
        guard !AppPaths.isTestProcess else { return }
        if language == .system {
            UserDefaults.standard.removeObject(forKey: appleLanguagesKey)
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: appleLanguagesKey)
        }
    }

    /// The language the running process actually resolved to.
    static var activeLocalization: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }
}

/// The Mac's own language order, for data-language defaults (caption language, IPTC Media
/// Topics, geocoded place names). `Locale.preferredLanguages` can't be used for those: the
/// App Language override (and the per-app choice in System Settings) replaces it for the
/// whole process, which would make text written into photos follow the interface language.
nonisolated enum SystemLanguages {
    static var preferred: [String] {
        let value = CFPreferencesCopyValue(
            "AppleLanguages" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        if let languages = value as? [String], !languages.isEmpty { return languages }
        return Locale.preferredLanguages
    }

    /// A locale for the Mac's first preferred language.
    static var locale: Locale {
        preferred.first.map(Locale.init(identifier:)) ?? Locale.autoupdatingCurrent
    }
}

/// Settings › General section for choosing the interface language.
struct AppLanguageSection: View {
    @State private var selection: AppLanguage = AppLanguage.current
    @State private var launchedWith: AppLanguage = AppLanguage.current

    var body: some View {
        Section("Language") {
            Picker("App Language", selection: $selection) {
                ForEach(AppLanguage.allCases) { language in
                    Text(verbatim: language.displayName).tag(language)
                    if language == .system { Divider() }
                }
            }
            .onChange(of: selection) { _, newValue in
                AppLanguage.apply(newValue)
            }

            if selection != launchedWith {
                HStack {
                    Text("The new language is used after Aagedal Photo Agent restarts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restart Now") { Self.relaunch() }
                }
            } else {
                Text("Metadata written to photos is not translated; only the app’s interface changes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func relaunch() {
        let bundlePath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        // Ask to quit normally so unsaved-work / running-job warnings still apply.
        // A detached shell waits for this process to exit, then reopens the app,
        // so the two instances never overlap.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = [
                "-c",
                "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                bundlePath,
            ]
            try? task.run()
        }
        NSApp.terminate(nil)
    }
}
