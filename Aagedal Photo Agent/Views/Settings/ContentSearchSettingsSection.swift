import SwiftUI

/// Settings › General › Content Search: the on-demand MobileCLIP model and the query language.
struct ContentSearchSettingsSection: View {
    @State private var models = ContentSearchModelManager.shared
    @AppStorage(UserDefaultsKeys.contentSearchQueryLanguage)
    private var queryLanguage = ContentSearchQueryLanguage.storageAutomatic

    var body: some View {
        Section("Content Search") {
            Text("Find photos by describing what's in them, such as \u{201C}dog on the beach\u{201D} or \u{201C}football player celebrating\u{201D}. Choose Image Content from the menu in the search field. Photos are analyzed on this Mac and the results are cached; nothing is written to your files.")
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent {
                switch models.state {
                case .notInstalled:
                    Button("Download (\(ContentSearchModelStore.downloadSizeText))") { models.download() }
                case .downloading(let fraction):
                    HStack(spacing: 8) {
                        ProgressView(value: fraction).frame(width: 120)
                        Button("Cancel") { models.cancel() }
                    }
                case .installed:
                    HStack(spacing: 8) {
                        Label("Installed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Button("Remove") { models.remove() }
                    }
                case .failed:
                    Button("Try Again") { models.download() }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Content Search Model")
                    Text("\(ContentSearchModelStore.modelTitle) · Apple")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if case .failed(let message) = models.state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Picker("Query language", selection: $queryLanguage) {
                Text("Detect Automatically").tag(ContentSearchQueryLanguage.storageAutomatic)
                Divider()
                ForEach(ContentSearchQueryTranslator.selectableLanguageIdentifiers, id: \.self) { identifier in
                    Text(ContentSearchQueryTranslator.displayName(forIdentifier: identifier))
                        .tag(identifier)
                }
            }
            Text("The model understands English. Searches in other languages are translated to English on this Mac with Apple Translation; the first search in a new language may ask to download that language. Choose a language if short searches are detected as the wrong one.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("Downloaded directly from Hugging Face (apple/coreml-mobileclip) and verified against pinned SHA-256 checksums.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
