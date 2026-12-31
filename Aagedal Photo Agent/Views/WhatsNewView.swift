import SwiftUI

/// Decides, once per major release, whether to show What's New. Only people upgrading from an
/// earlier version see it; a fresh install records the release as seen without showing it.
nonisolated enum WhatsNewPresentation {
    static let currentRelease = "3.0"
    /// Local only: not in `PreferencesSyncService.syncedKeys`, so each Mac shows it once.
    static let seenReleaseKey = "whatsNew.seenRelease"
    static let featureGuideURL = URL(string: "https://github.com/aagedal/Aagedal-Photo-Agent/blob/main/docs/feature-help-3.0.md")!
    static let limitationsURL = URL(string: "https://github.com/aagedal/Aagedal-Photo-Agent/blob/main/docs/limitations-3.0.md")!

    /// Must run at launch, before this run writes folder history or thumbnail settings, which
    /// are the signs of an earlier installation.
    static func decideAtLaunch(in store: UserDefaults) -> Bool {
        guard store.string(forKey: seenReleaseKey) != currentRelease else { return false }
        let upgraded = MetadataFieldID.earlierInstallationKeys.contains { store.object(forKey: $0) != nil }
        if !upgraded { markSeen(in: store) }
        return upgraded
    }

    static func markSeen(in store: UserDefaults) {
        store.set(currentRelease, forKey: seenReleaseKey)
    }
}

/// Launch decision shared by every window, so only the first window shows the sheet.
@MainActor
final class WhatsNewLaunchState {
    static let shared = WhatsNewLaunchState()
    private var pending = false

    func decide(in store: UserDefaults) {
        pending = WhatsNewPresentation.decideAtLaunch(in: store)
    }

    /// Returns true once, and records the release as seen.
    func consume(in store: UserDefaults) -> Bool {
        guard pending else { return false }
        pending = false
        WhatsNewPresentation.markSeen(in: store)
        return true
    }
}

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                WhatsNewContent()
                    .padding(24)
            }
            Divider()
            HStack {
                Button("Feature Guide") { openURL(WhatsNewPresentation.featureGuideURL) }
                Button("Known Limitations") { openURL(WhatsNewPresentation.limitationsURL) }
                Spacer()
                Button("Continue") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 600)
    }
}

struct WhatsNewContent: View {
    private struct Item: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    private let items: [Item] = [
        Item(symbol: "globe", title: String(localized: "Your language"),
             detail: String(localized: "Photo Agent now speaks Norwegian, German, French, Spanish and Chinese. Metadata written to photos is never translated.")),
        Item(symbol: "person.crop.rectangle.stack", title: String(localized: "Face review"),
             detail: String(localized: "Confirm names, possible matches and merges with the keyboard. Known People learns from your \"no\" answers.")),
        Item(symbol: "sportscourt", title: String(localized: "Teams and matches"),
             detail: String(localized: "Keep team sheets in a Teams library, set up a match in a few clicks and get players suggested from shirt numbers.")),
        Item(symbol: "text.bubble", title: String(localized: "Caption Workspace"),
             detail: String(localized: "Work through a folder field by field with checks, Save & Next and Copy Previous.")),
        Item(symbol: "waveform", title: String(localized: "Voice memos"),
             detail: String(localized: "Sony voice memos stay with their photos, play in Caption and can be transcribed on this Mac.")),
        Item(symbol: "magnifyingglass", title: String(localized: "Image Analysis"),
             detail: String(localized: "Inspect pixels, metadata and content credentials, with map, timeline and PDF reports.")),
        Item(symbol: "square.split.2x1", title: String(localized: "Compare and named versions"),
             detail: String(localized: "Compare two photos side by side and keep alternative Develop versions of a photo.")),
        Item(symbol: "character.cursor.ibeam", title: String(localized: "Batch Rename"),
             detail: String(localized: "Reusable rename recipes that keep RAW+JPEG pairs, sidecars and voice memos together.")),
    ] + (DescriptionAssistantAvailability.isAvailable ? [
        Item(symbol: "sparkles", title: String(localized: "Description Assistant"),
             detail: String(localized: "Fix grammar or draft a caption in Bokmål, Nynorsk or English. You review every suggestion.")),
    ] : [])

    private let changes = [
        String(localized: "Face scans default to Fast. Choose Thorough in Settings ▸ Face Recognition for small or turned faces."),
        String(localized: "Develop Save writes to the Export Location folder (for example Edited_JPEG) and never overwrites a file."),
        String(localized: "SFTP never worked. Existing SFTP servers are flagged with a one-click switch to FTPS."),
        String(localized: "Choose which metadata fields show, and in what order, in Settings ▸ Metadata."),
        String(localized: "Colour labels are written with Photo Mechanic's names (Red, Yellow …). If you use Adobe Bridge, choose its names in Settings ▸ Metadata ▸ General ▸ Color Labels."),
        String(localized: "If you sync through iCloud, update every Mac to 3.0."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("What's New in Photo Agent 3.0")
                .font(.title.bold())
            VStack(alignment: .leading, spacing: 14) {
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 30)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.headline)
                            Text(item.detail).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Changes from 2.x").font(.headline)
                ForEach(changes, id: \.self) { change in
                    Label(change, systemImage: "arrow.right.circle")
                        .labelStyle(WhatsNewBulletLabelStyle())
                }
            }
        }
    }
}

private struct WhatsNewBulletLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.icon.foregroundStyle(.secondary).accessibilityHidden(true)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}
