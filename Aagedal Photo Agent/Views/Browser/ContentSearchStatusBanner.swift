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
                // Same card as Develop's AI mask model download overlay.
                content
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: 560)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.24), radius: 14, y: 4)
                    .padding(12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.searchMode)
        .animation(.easeInOut(duration: 0.25), value: models.isDownloadFoldedIntoActivity)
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
            // After a few seconds a running download moves to the sidebar's Activity section.
            if models.isDownloading && models.isDownloadFoldedIntoActivity { return nil }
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
        HStack(spacing: 12) {
            switch models.state {
            case .downloading:
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                ContentSearchModelDownloadProgress(models: models)
                Button("Cancel") { models.cancel() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Content Search Model Download Failed")
                        .font(.system(size: 12, weight: .semibold))
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button("Try Again") { models.download() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            case .notInstalled, .installed:
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Content Search Model")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Searching by image content needs a one-time download of Apple's MobileCLIP model. Photos are analyzed on this Mac.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Download (\(ContentSearchModelStore.downloadSizeText))") { models.download() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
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

/// Title, percentage, bar and "42 MB of 199 MB · 3.4 MB/s" line for the content search model
/// download, shared by the grid card and the Activity popover.
struct ContentSearchModelDownloadProgress: View {
    var models: ContentSearchModelManager

    var body: some View {
        let fraction = models.downloadFraction ?? 0
        let byteFraction = Double(models.downloadedByteCount) / Double(max(models.totalByteCount, 1))
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Downloading Content Search Model…")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(models.isPreparingModel ? String(localized: "Preparing…") : DownloadProgressText.percent(byteFraction))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: min(max(fraction, 0), 1))
                .progressViewStyle(.linear)
                .controlSize(.small)
            Text(detail)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        if models.isPreparingModel {
            return String(localized: "\(ContentSearchModelStore.modelTitle) · Preparing model for Neural Engine…")
        }
        var parts = [
            ContentSearchModelStore.modelTitle,
            DownloadProgressText.amount(downloaded: models.downloadedByteCount, total: models.totalByteCount),
        ]
        if let rate = models.bytesPerSecond {
            parts.append(DownloadProgressText.rate(rate))
        }
        return parts.joined(separator: " · ")
    }
}
