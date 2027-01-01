import SwiftUI
import Translation

/// Slim status strip over the grid while the browser searches image content: model download,
/// indexing progress, what the (translated) query matched, and translation-language downloads.
/// Isolated so indexing progress updates don't invalidate `BrowserView.body`.
struct ContentSearchStatusBanner: View {
    @Bindable var viewModel: BrowserViewModel
    @State private var models = ContentSearchModelManager.shared
    @AppStorage(UserDefaultsKeys.contentSearchQueryLanguage)
    private var queryLanguage = ContentSearchQueryLanguage.storageAutomatic

    var body: some View {
        Group {
            if viewModel.searchMode == .content, let content = bannerContent {
                content
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: 620)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(.separator, lineWidth: 0.5)
                    }
                    .shadow(radius: 4, y: 1)
                    .padding(12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.searchMode)
        .translationTask(
            viewModel.translationDownloadConfiguration,
            action: ContentSearchLanguagePreparer(viewModel: viewModel).prepare
        )
        .onChange(of: models.state) { _, state in
            if state == .installed { viewModel.refreshContentSearch() }
        }
        .onChange(of: queryLanguage) { _, _ in
            viewModel.refreshContentSearch()
        }
    }

    private var bannerContent: AnyView? {
        if !models.isInstalled {
            return AnyView(modelRow)
        }
        switch viewModel.contentSearchState {
        case .idle, .needsModel:
            return nil
        case .preparingQuery:
            return AnyView(HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading your search…")
                Spacer(minLength: 0)
            })
        case .indexing(let progress, let query):
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text("Analyzing photos for content search… \(progress.completed) of \(progress.total)")
                        .monospacedDigit()
                    Spacer(minLength: 0)
                }
                ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1)))
                if let query, viewModel.isContentSearchActive {
                    queryLine(query, matches: viewModel.contentSearchMatchCount, partial: true)
                }
            }
            .accessibilityElement(children: .combine))
        case .ready(let query):
            guard let query, viewModel.isContentSearchActive else { return nil }
            return AnyView(HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass")
                    .foregroundStyle(.secondary)
                queryLine(query, matches: viewModel.contentSearchMatchCount, partial: false)
                Spacer(minLength: 0)
                Toggle("Show All", isOn: $viewModel.contentSearchShowsAllRanked)
                    .toggleStyle(.checkbox)
                    .help("Show every photo, best matches first")
            })
        case .languagePackNeeded(let language):
            let name = ContentSearchQueryTranslator.displayName(for: language)
            return AnyView(HStack(spacing: 8) {
                Image(systemName: "character.bubble")
                    .foregroundStyle(.secondary)
                Text("To search in \(name), download the \(name) translation language. Translation happens on this Mac.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Download \(name)") {
                    viewModel.requestTranslationDownload(for: language)
                }
            })
        case .failed(let message):
            return AnyView(HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Try Again") { viewModel.refreshContentSearch() }
            })
        }
    }

    @ViewBuilder
    private var modelRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle.magnifyingglass")
                .foregroundStyle(.secondary)
            switch models.state {
            case .downloading(let fraction):
                Text("Downloading the content search model…")
                Spacer(minLength: 0)
                ProgressView(value: fraction).frame(width: 120)
                Button("Cancel") { models.cancel() }
            case .failed(let message):
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Try Again") { models.download() }
            case .notInstalled, .installed:
                Text("Searching by image content needs a one-time download of Apple's MobileCLIP model. Photos are analyzed on this Mac.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Download (\(ContentSearchModelStore.downloadSizeText))") { models.download() }
            }
        }
    }

    private func queryLine(_ query: ContentSearchPreparedQuery, matches: Int?, partial: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let matches {
                Text(partial
                    ? "Matches so far for \u{201C}\(query.original)\u{201D}: \(matches)"
                    : "Matches for \u{201C}\(query.original)\u{201D}: \(matches)")
                    .monospacedDigit()
            } else {
                Text("Searching for \u{201C}\(query.original)\u{201D}")
            }
            if let source = query.translatedFrom {
                Text("Translated from \(ContentSearchQueryTranslator.displayName(for: source)): \u{201C}\(query.english)\u{201D}")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Runs the translation download off the main actor (`TranslationSession` isn't Sendable), then
/// tells the browser to retry its search.
private struct ContentSearchLanguagePreparer: Sendable {
    let viewModel: BrowserViewModel

    @concurrent
    nonisolated func prepare(_ session: TranslationSession) async {
        // Shows the system's language download sheet when the pack is missing.
        try? await session.prepareTranslation()
        await viewModel.translationDownloadDidFinish()
    }
}
