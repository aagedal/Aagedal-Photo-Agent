import SwiftUI

struct LicensesSettingsView: View {
    private struct Component: Identifiable {
        let name: String
        let detail: String
        let licenseName: String
        let licenseResource: String
        let url: URL?

        var id: String { name }
    }

    private static let appVersion = Bundle.main.object(forInfoDictionaryKey: "AagedalReleaseVersion") as? String
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    private static let components: [Component] = [
        Component(name: "Python", detail: String(localized: "Private relocatable web downloader runtime"), licenseName: String(localized: "PSF and included notices"), licenseResource: "License-Python", url: URL(string: "https://www.python.org")),
        Component(name: "gallery-dl", detail: String(localized: "Bundled and independently updatable post/media extractor"), licenseName: "GPL-2.0", licenseResource: "License-gallery-dl", url: URL(string: "https://codeberg.org/mikf/gallery-dl")),
        Component(name: "yt-dlp", detail: String(localized: "Bundled and independently updatable video downloader"), licenseName: "Unlicense", licenseResource: "License-yt-dlp", url: URL(string: "https://github.com/yt-dlp/yt-dlp")),
        Component(
            name: "Aagedal Photo Agent",
            detail: String(localized: "Version \(appVersion) — © Truls Aagedal"),
            licenseName: "GPL-3.0",
            licenseResource: "License-GPL-3.0",
            url: URL(string: "https://github.com/aagedal/Aagedal-Photo-Agent")
        ),
        Component(
            name: "FFmpeg",
            detail: String(localized: "Bundled image encoder and local Whisper transcription engine"),
            licenseName: "GPL-3.0",
            licenseResource: "License-GPL-3.0",
            url: URL(string: "https://ffmpeg.org")
        ),
        Component(
            name: String(localized: "FFmpeg dependencies"),
            detail: String(localized: "Notices for the bundled FFmpeg, whisper.cpp and codec libraries"),
            licenseName: String(localized: "Third-party notices"),
            licenseResource: "License-FFmpeg-Dependencies",
            url: nil
        ),
        Component(
            name: "Silero VAD",
            detail: String(localized: "Bundled neural voice activity detection model (v6.2.0 GGML) for Whisper transcription"),
            licenseName: "MIT",
            licenseResource: "License-Silero-VAD",
            url: URL(string: "https://github.com/snakers4/silero-vad")
        ),
        Component(
            name: "llama.cpp",
            detail: String(localized: "Bundled local description assistant with Metal acceleration"),
            licenseName: "MIT",
            licenseResource: "License-llama.cpp",
            url: URL(string: "https://github.com/ggml-org/llama.cpp")
        ),
        Component(
            name: "c2patool",
            detail: String(localized: "Bundled tool for C2PA content credentials — © Adobe"),
            licenseName: "MIT",
            licenseResource: "License-c2patool",
            url: URL(string: "https://github.com/contentauth/c2pa-rs")
        ),
        Component(
            name: "Sparkle",
            detail: String(localized: "Software update framework"),
            licenseName: "MIT",
            licenseResource: "License-Sparkle",
            url: URL(string: "https://sparkle-project.org")
        ),
        Component(
            name: "SwiftMediaMetadata",
            detail: String(localized: "Pure-Swift image, audio, and video metadata engine"),
            licenseName: "GPL-3.0",
            licenseResource: "License-GPL-3.0",
            url: URL(string: "https://github.com/aagedal/SwiftMediaMetadata")
        ),
        Component(
            name: "AuraFace-v1",
            detail: String(localized: "Face recognition model (ArcFace r100) — fal.ai"),
            licenseName: "Apache-2.0",
            licenseResource: "AuraFace-LICENSE",
            url: URL(string: "https://huggingface.co/fal/AuraFace-v1")
        ),
    ]

    @State private var licenseTexts: [String: String] = [:]
    @State private var unavailableLicenseResources: Set<String> = []
    @State private var licenseLoadTasks: [String: Task<Void, Never>] = [:]
    @State private var licenseLoadRequestIDs: [String: UUID] = [:]
    @State private var expanded: Set<String> = []

    var body: some View {
        List {
            Section {
                Text("Aagedal Photo Agent is open source and bundles the following third-party components. Expand an entry to read its full license text.")
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
            Section {
                ForEach(Self.components) { component in
                    DisclosureGroup(isExpanded: binding(for: component)) {
                        Text(licenseText(for: component.licenseResource))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(component.name)
                                Text(component.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(component.licenseName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary.opacity(0.5))
                                .clipShape(Capsule())
                            if let url = component.url {
                                Link(destination: url) {
                                    Image(systemName: "arrow.up.right.square")
                                }
                                .foregroundStyle(.secondary)
                                .help(url.absoluteString)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .onDisappear {
            cancelLicenseLoads()
        }
    }

    private func binding(for component: Component) -> Binding<Bool> {
        Binding {
            expanded.contains(component.id)
        } set: { isExpanded in
            if isExpanded {
                expanded.insert(component.id)
                loadLicenseText(component.licenseResource)
            } else {
                expanded.remove(component.id)
            }
        }
    }

    private func loadLicenseText(_ resource: String) {
        guard licenseTexts[resource] == nil,
              !unavailableLicenseResources.contains(resource),
              licenseLoadTasks[resource] == nil else { return }

        let requestID = UUID()
        licenseLoadRequestIDs[resource] = requestID
        licenseLoadTasks[resource] = Task {
            do {
                let result = try await BundleTextResourceService.shared.loadText(
                    resourceName: resource,
                    fileExtensions: ["txt", "md"],
                    requestID: requestID
                )
                guard licenseLoadRequestIDs[resource] == requestID else { return }
                licenseLoadTasks[resource] = nil
                licenseLoadRequestIDs[resource] = nil
                switch result {
                case .loaded(let snapshot):
                    licenseTexts[resource] = snapshot.text
                case .notFound:
                    unavailableLicenseResources.insert(resource)
                case .cancelled:
                    break
                }
            } catch {
                guard licenseLoadRequestIDs[resource] == requestID else { return }
                licenseLoadTasks[resource] = nil
                licenseLoadRequestIDs[resource] = nil
                unavailableLicenseResources.insert(resource)
            }
        }
    }

    private func licenseText(for resource: String) -> String {
        if let text = licenseTexts[resource] { return text }
        if unavailableLicenseResources.contains(resource) { return String(localized: "License text not found.") }
        return licenseLoadTasks[resource] == nil ? String(localized: "License text not found.") : String(localized: "Loading license text…")
    }

    private func cancelLicenseLoads() {
        for task in licenseLoadTasks.values {
            task.cancel()
        }
        licenseLoadTasks.removeAll()
        licenseLoadRequestIDs.removeAll()
    }
}
