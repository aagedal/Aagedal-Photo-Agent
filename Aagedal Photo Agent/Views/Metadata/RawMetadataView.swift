import SwiftUI

struct RawMetadataView: View {
    let filename: String
    let readService: SwiftExifReadService
    let imageURL: URL
    /// Folder for the app's JSON sidecar (history + pending edits). Nil hides nothing —
    /// the tab just reports that no sidecar was found.
    var folderURL: URL? = nil
    /// Open on the XMP Sidecar tab when the panel is reading the sidecar record, so the
    /// view shows the same surface the editor does (sidecar-only files like RAW/C2PA
    /// keep their edits out of the embedded file entirely).
    var prefersSidecarTab: Bool = false

    private enum MetadataTab: String, CaseIterable {
        case embedded = "Embedded"
        case xmpSidecar = "XMP Sidecar"
        case appSidecar = "App Sidecar"

        var displayName: String {
            switch self {
            case .embedded: String(localized: "Embedded", comment: "Raw metadata source: metadata embedded in the image file")
            case .xmpSidecar: String(localized: "XMP Sidecar")
            case .appSidecar: String(localized: "App Sidecar")
            }
        }
    }

    @State private var selectedTab: MetadataTab = .embedded
    @State private var jsonText = ""
    @State private var xmpText = ""
    @State private var appSidecarText = ""
    @State private var hasXMPSidecar = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var displayedText = ""
    @State private var xmpSidecarRequestID: UUID?
    @State private var appSidecarRequestID: UUID?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(activeTint)
                .frame(height: 2)
            if isLoading {
                Spacer()
                ProgressView("Reading metadata\u{2026}")
                Spacer()
            } else if let error = errorMessage {
                Spacer()
                Text(error)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                searchBar
                ScrollView(.vertical) {
                    Text(displayedText)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
        }
        .frame(
            minWidth: 700,
            idealWidth: 800,
            minHeight: 400,
            idealHeight: (NSScreen.main?.visibleFrame.height ?? 800) * 0.9
        )
        .task(id: imageURL) {
            await loadRawMetadata()
            await loadXMPSidecar()
            await loadAppSidecar()
            if prefersSidecarTab, hasXMPSidecar {
                selectedTab = .xmpSidecar
            }
            refreshDisplayedText()
            isSearchFocused = true
        }
        .onDisappear {
            xmpSidecarRequestID = nil
            appSidecarRequestID = nil
        }
        .onChange(of: searchText) { _, _ in refreshDisplayedText() }
        .onChange(of: jsonText) { _, _ in refreshDisplayedText() }
        .onChange(of: xmpText) { _, _ in refreshDisplayedText() }
        .onChange(of: appSidecarText) { _, _ in refreshDisplayedText() }
        .onChange(of: selectedTab) { _, _ in refreshDisplayedText() }
    }

    private func sourceText(for tab: MetadataTab) -> String {
        switch tab {
        case .embedded: return jsonText
        case .xmpSidecar: return xmpText
        case .appSidecar: return appSidecarText
        }
    }

    private func placeholder(for tab: MetadataTab) -> String {
        switch tab {
        case .embedded:
            return String(localized: "No embedded metadata could be read from this image.")
        case .xmpSidecar:
            return String(localized: "No .xmp sidecar exists for this image yet.")
        case .appSidecar:
            return String(localized: "No app sidecar (history / pending edits) exists for this image yet.")
        }
    }

    private func refreshDisplayedText() {
        let source = sourceText(for: selectedTab)
        displayedText = source.isEmpty ? placeholder(for: selectedTab) : filteredText(source)
    }

    private var header: some View {
        HStack {
            Image(systemName: activeGlyph)
                .foregroundStyle(activeTint)
            Text("Raw Metadata \u{2014} \(filename)")
                .font(.headline)
            Spacer()
            sourcePicker
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sourceText(for: selectedTab), forType: .string)
            } label: {
                Label(
                    selectedTab == .xmpSidecar ? "Copy XML" : "Copy JSON",
                    systemImage: "doc.on.doc"
                )
            }
            .disabled(sourceText(for: selectedTab).isEmpty)
        }
        .padding()
    }

    @ViewBuilder
    private var sourcePicker: some View {
        Picker("Source", selection: $selectedTab) {
            ForEach(MetadataTab.allCases, id: \.self) { tab in
                Text(tab.displayName).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 300)
        .controlSize(.small)
        .help("Switch between embedded metadata, the .xmp sidecar, and the app's JSON sidecar (history / pending edits).")
    }

    private var activeTint: Color {
        switch selectedTab {
        case .embedded: return .blue
        case .xmpSidecar: return .orange
        case .appSidecar: return .purple
        }
    }

    private var activeGlyph: String {
        switch selectedTab {
        case .embedded: return "doc"
        case .xmpSidecar: return "doc.badge.ellipsis"
        case .appSidecar: return "doc.badge.clock"
        }
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter\u{2026}", text: $searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    private func filteredText(_ source: String) -> String {
        guard !searchText.isEmpty else { return source }
        let query = searchText.lowercased()
        let lines = source.components(separatedBy: "\n")
        var result: [String] = []
        var bracketDepth = 0
        for line in lines {
            if bracketDepth > 0 {
                result.append(line)
                bracketDepth += line.filter({ $0 == "[" }).count
                bracketDepth -= line.filter({ $0 == "]" }).count
            } else if line.lowercased().contains(query) {
                result.append(line)
                bracketDepth += line.filter({ $0 == "[" }).count
                bracketDepth -= line.filter({ $0 == "]" }).count
            }
        }
        return result.isEmpty ? String(localized: "No matches for \"\(searchText)\"") : result.joined(separator: "\n")
    }

    private func loadRawMetadata() async {
        do {
            jsonText = try await readService.readRawJSON(url: imageURL)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadXMPSidecar() async {
        let imageURL = self.imageURL
        let requestID = UUID()
        xmpSidecarRequestID = requestID
        let result = await RawMetadataXMPSidecarLoadService.shared.load(
            imageURL: imageURL,
            requestID: requestID
        )
        guard !Task.isCancelled, xmpSidecarRequestID == requestID else { return }
        switch result {
        case .loaded(let snapshot):
            guard snapshot.requestID == requestID, snapshot.imageURL == imageURL else { return }
            hasXMPSidecar = true
            xmpText = snapshot.text
        case .notFound(let completedRequestID, let completedImageURL):
            guard completedRequestID == requestID, completedImageURL == imageURL else { return }
            hasXMPSidecar = false
            xmpText = ""
        case .cancelledBeforeRead, .cancelledAfterRead:
            break
        }
    }

    private func loadAppSidecar() async {
        guard let folderURL else {
            appSidecarText = ""
            return
        }

        let requestID = UUID()
        appSidecarRequestID = requestID
        do {
            let result = try await RawMetadataSidecarLoadService.shared.load(
                imageURL: imageURL,
                folderURL: folderURL,
                requestID: requestID
            )
            guard appSidecarRequestID == requestID else { return }
            switch result {
            case .loaded(let snapshot):
                appSidecarText = snapshot.text
            case .notFound:
                appSidecarText = ""
            case .cancelledBeforeRead, .cancelledAfterRead:
                break
            }
        } catch {
            guard appSidecarRequestID == requestID else { return }
            appSidecarText = error.localizedDescription
        }
    }
}
