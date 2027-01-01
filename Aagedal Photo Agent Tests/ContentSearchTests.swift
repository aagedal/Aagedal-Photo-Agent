import CoreGraphics
import Foundation
import NaturalLanguage
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Content search tokenizer")
struct CLIPTokenizerTests {
    /// A merges file with the reference's shape: header, a few real merges, then filler.
    private func makeTokenizer(merges: [String]) throws -> CLIPTokenizer {
        var lines = ["#version: 0.2"] + merges
        var filler = 0
        while lines.count <= CLIPTokenizer.mergeCount {
            lines.append("q\(filler) z\(filler)")
            filler += 1
        }
        return try CLIPTokenizer(mergesText: lines.joined(separator: "\n"))
    }

    @Test("byte symbols use the reference's insertion order")
    func byteSymbolIDs() throws {
        let tokenizer = try makeTokenizer(merges: [])
        // OpenAI CLIP: "a</w>" = 320, "!</w>" = 256, start/end markers = 49406/49407.
        #expect(tokenizer.encode("a") == [320])
        #expect(tokenizer.encode("!") == [256])
        #expect(tokenizer.startToken == 49_406)
        #expect(tokenizer.endToken == 49_407)
    }

    @Test("merges apply by rank and map to ids after the byte symbols")
    func mergesApplyByRank() throws {
        let tokenizer = try makeTokenizer(merges: ["c a", "ca t</w>"])
        // Merged tokens follow the 512 byte symbols in merge order.
        #expect(tokenizer.encode("Cat") == [513])
        #expect(tokenizer.encode("cat cat, a") == [513, 513, 267, 320])
    }

    @Test("full encoding frames, truncates and pads to the context length")
    func fullEncoding() throws {
        let tokenizer = try makeTokenizer(merges: [])
        let short = tokenizer.encodeFull("a")
        #expect(short.count == CLIPTokenizer.contextLength)
        #expect(Array(short.prefix(3)) == [49_406, 320, 49_407])
        #expect(short.dropFirst(3).allSatisfy { $0 == 0 })
        let long = tokenizer.encodeFull(Array(repeating: "a", count: 200).joined(separator: " "))
        #expect(long.count == CLIPTokenizer.contextLength)
        #expect(long.last == 49_407)
    }

    @Test("cleaning collapses whitespace, unescapes entities and lowercases")
    func cleaning() {
        #expect(CLIPTokenizer.clean("  Dog &amp;\n  CAT ") == "dog & cat")
    }

    @Test("truncated merges are rejected")
    func malformed() {
        #expect(throws: CLIPTokenizer.LoadError.self) {
            try CLIPTokenizer(mergesText: "#version: 0.2\na b")
        }
    }
}

@Suite("Content search ranking")
struct ContentSearchRankingTests {
    private let urls = (0..<5).map { URL(fileURLWithPath: "/photos/\($0).jpg") }

    @Test("only photos near the best match survive the cutoff, best first")
    func cutoff() {
        let scores: [URL: Float] = [urls[0]: 0.11, urls[1]: 0.25, urls[2]: 0.10, urls[3]: 0.22, urls[4]: 0.12]
        #expect(ContentSearchRanking.rank(urls, scores: scores, includeAll: false) == [urls[1], urls[3]])
    }

    @Test("show-all keeps every photo ranked, unscored ones last in their order")
    func includeAll() {
        let scores: [URL: Float] = [urls[1]: 0.2, urls[3]: 0.3]
        #expect(ContentSearchRanking.rank(urls, scores: scores, includeAll: true)
            == [urls[3], urls[1], urls[0], urls[2], urls[4]])
    }

    @Test("ties keep input order and an empty result has an unreachable cutoff")
    func ties() {
        let scores: [URL: Float] = [urls[2]: 0.3, urls[0]: 0.3]
        #expect(ContentSearchRanking.rank(urls, scores: scores, includeAll: false) == [urls[0], urls[2]])
        #expect(ContentSearchRanking.cutoff(for: []) == .infinity)
    }
}

@Suite("Content search index")
struct ContentSearchIndexTests {
    nonisolated private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [URL] = []
        func record(_ url: URL) { lock.withLock { calls.append(url) } }
        var count: Int { lock.withLock { calls.count } }
    }

    nonisolated private static func unit(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: ContentSearchEncoder.dimension)
        vector[axis] = 1
        return vector
    }

    private func input(_ url: URL, size: Int64 = 10, analyzable: Bool = true) -> ContentSearchIndex.Input {
        ContentSearchIndex.Input(url: url, size: size, modified: Date(timeIntervalSince1970: 1_000), canAnalyze: analyzable)
    }

    @Test("embeds each photo once, persists across instances, and re-embeds changed files")
    func persistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = Counter()
        let embed: @Sendable (URL) throws -> [Float]? = { url in
            counter.record(url)
            if url.lastPathComponent == "broken.jpg" { return nil }
            return url.lastPathComponent == "red.jpg" ? Self.unit(0) : Self.unit(1)
        }
        let folder = URL(fileURLWithPath: "/shoot")
        let red = folder.appendingPathComponent("red.jpg")
        let blue = folder.appendingPathComponent("blue.jpg")
        let broken = folder.appendingPathComponent("broken.jpg")
        let video = folder.appendingPathComponent("clip.mov")
        let inputs = [input(red), input(blue), input(broken), input(video, analyzable: false)]

        let index = ContentSearchIndex(root: root, embed: embed)
        try await index.ensureIndexed(inputs)
        #expect(counter.count == 3)
        #expect(await index.indexedCount(inputs) == 2)
        let scores = await index.scores(inputs, query: Self.unit(0))
        #expect(scores[red] == 1)
        #expect(scores[blue] == 0)
        #expect(scores[broken] == nil)

        // A fresh instance reads the saved file; only the unreadable photo is retried.
        let reopened = ContentSearchIndex(root: root, embed: embed)
        try await reopened.ensureIndexed(inputs)
        #expect(counter.count == 4)
        #expect(await reopened.scores(inputs, query: Self.unit(0))[red] == 1)

        // A changed file size is a new identity.
        try await reopened.ensureIndexed([input(red, size: 11)])
        #expect(counter.count == 5)
    }

    @Test("progress counts analyzable photos, starting from the cached ones")
    func progress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = ContentSearchIndex(root: root, embed: { _ in Self.unit(2) })
        let urls = (0..<6).map { URL(fileURLWithPath: "/p/\($0).jpg") }
        try await index.ensureIndexed(Array(urls.prefix(2)).map { input($0) })
        let recorder = ProgressRecorder()
        try await index.ensureIndexed(urls.map { input($0) }) { await recorder.append($0) }
        let snapshots = await recorder.values
        #expect(snapshots.first == .init(completed: 2, total: 6))
        #expect(snapshots.last == .init(completed: 6, total: 6))
    }

    @Test("the on-disk format round-trips and rejects damage")
    func format() {
        let vector = [Float16](repeating: 0.5, count: ContentSearchEncoder.dimension)
        let data = ContentSearchIndex.encodedForTesting([
            (name: "a.jpg", size: 1, modified: 2, vector: vector),
            (name: "æøå.jpg", size: 3, modified: 4, vector: vector),
        ])
        #expect(ContentSearchIndex.decodedCountForTesting(data) == 2)
        #expect(ContentSearchIndex.decodedCountForTesting(data.dropLast(10)) == nil)
        #expect(ContentSearchIndex.decodedCountForTesting(Data("nope".utf8)) == nil)
    }

    private actor ProgressRecorder {
        var values: [ContentSearchIndex.Progress] = []
        func append(_ value: ContentSearchIndex.Progress) { values.append(value) }
    }
}

@Suite("Content search query language")
struct ContentSearchQueryTranslatorTests {
    @Test("detects the app's languages and keeps English untranslated")
    func detection() {
        let norwegianUser = ["nb-NO", "en-US"]
        #expect(ContentSearchQueryTranslator.detectLanguage(of: "hund på stranda", preferredLanguages: norwegianUser).minimalIdentifier == "nb")
        #expect(ContentSearchQueryTranslator.detectLanguage(of: "chien sur la plage", preferredLanguages: norwegianUser).minimalIdentifier == "fr")
        #expect(ContentSearchQueryTranslator.detectLanguage(of: "perro en la playa", preferredLanguages: norwegianUser).minimalIdentifier == "es")
        #expect(ContentSearchQueryTranslator.detectLanguage(of: "海滩上的狗", preferredLanguages: norwegianUser).minimalIdentifier.hasPrefix("zh"))
        #expect(ContentSearchQueryTranslator.isEnglish(
            ContentSearchQueryTranslator.detectLanguage(of: "dog on the beach", preferredLanguages: norwegianUser)
        ))
    }

    @Test("Norwegian variants translate from Bokmål; settings round-trip")
    func normalization() {
        #expect(ContentSearchQueryTranslator.translationSource(for: Locale.Language(identifier: "no")).minimalIdentifier == "nb")
        #expect(ContentSearchQueryTranslator.nlLanguage(for: Locale.Language(identifier: "nb")) == .norwegian)
        #expect(ContentSearchQueryLanguage(storageValue: nil) == .automatic)
        #expect(ContentSearchQueryLanguage(storageValue: "de").storageValue == "de")
        let languages = ContentSearchQueryTranslator.selectableLanguageIdentifiers
        #expect(Array(languages.prefix(6)) == ["en", "nb", "de", "fr", "es", "zh-Hans"])
        #expect(Set(languages).count == languages.count)
        #expect(ContentSearchQueryTranslator.displayName(forIdentifier: "zh-Hans")
            != ContentSearchQueryTranslator.displayName(forIdentifier: "zh-Hant"))
    }

    @Test("English queries pass through without translation")
    func englishPassThrough() async throws {
        let prepared = try await ContentSearchQueryTranslator.prepare("  dog on the beach ", language: .fixed("en"))
        #expect(prepared.english == "dog on the beach")
        #expect(!prepared.wasTranslated)
    }
}

@Suite("Content search in the browser")
@MainActor
struct ContentSearchBrowserTests {
    nonisolated private static func vector(_ weights: [Int: Float]) -> [Float] {
        var vector = [Float](repeating: 0, count: ContentSearchEncoder.dimension)
        for (axis, weight) in weights { vector[axis] = weight }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return vector.map { $0 / norm }
    }

    @Test("ranks matching photos, honours show-all, and restores metadata search")
    func browserFlow() async throws {
        let defaults = AppDefaults.store
        let keys = [UserDefaultsKeys.browserSearchMode, UserDefaultsKeys.contentSearchShowsAllRanked,
                    UserDefaultsKeys.thumbnailSortOrder, UserDefaultsKeys.thumbnailSortReversed]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set("Name", forKey: UserDefaultsKeys.thumbnailSortOrder)
        defaults.set(false, forKey: UserDefaultsKeys.thumbnailSortReversed)
        defaults.removeObject(forKey: UserDefaultsKeys.browserSearchMode)
        defaults.removeObject(forKey: UserDefaultsKeys.contentSearchShowsAllRanked)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = URL(fileURLWithPath: "/content-search-test")
        let names = ["a-red.jpg", "b-blue.jpg", "c-reddish.jpg", "d-green.jpg", "e-grey.jpg"]
        let urls = names.map { folder.appendingPathComponent($0) }
        let embeddings: [String: [Float]] = [
            "a-red.jpg": Self.vector([0: 1]),
            "b-blue.jpg": Self.vector([1: 1]),
            "c-reddish.jpg": Self.vector([0: 0.97, 1: 0.24]),
            "d-green.jpg": Self.vector([2: 1]),
            "e-grey.jpg": Self.vector([3: 1]),
        ]

        let model = BrowserViewModel()
        model.contentSearchIndex = ContentSearchIndex(root: root, embed: { embeddings[$0.lastPathComponent] })
        model.contentSearchModelIsInstalled = { true }
        model.contentSearchPrepareQuery = { query in
            ContentSearchPreparedQuery(original: query, english: "red", translatedFrom: Locale.Language(identifier: "nb"))
        }
        model.contentSearchEncodeQuery = { _ in Self.vector([0: 1]) }
        model.images = urls.map { ImageFile(url: $0) }
        for _ in 0..<200 where model.visibleImages.count != 5 {
            try await Task.sleep(for: .milliseconds(10))
        }

        model.searchMode = .content
        model.searchText = "rød"
        for _ in 0..<500 {
            if case .ready = model.contentSearchState, model.visibleImages.count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.visibleImages.map(\.filename) == ["a-red.jpg", "c-reddish.jpg"])
        #expect(model.contentSearchMatchCount == 2)
        #expect(model.contentSearchState.preparedQuery?.english == "red")

        model.contentSearchShowsAllRanked = true
        for _ in 0..<200 where model.visibleImages.count != 5 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(Array(model.visibleImages.map(\.filename).prefix(2)) == ["a-red.jpg", "c-reddish.jpg"])
        #expect(model.visibleImages.count == 5)

        // Metadata mode: "rød" matches no filename, and content state resets.
        model.searchMode = .metadata
        for _ in 0..<200 where !model.visibleImages.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.visibleImages.isEmpty)
        #expect(model.contentSearchState == .idle)
        #expect(model.contentSearchMatchCount == nil)
    }

    @Test("without the model, content mode asks for the download and leaves the grid alone")
    func needsModel() async throws {
        let defaults = AppDefaults.store
        let saved = defaults.object(forKey: UserDefaultsKeys.browserSearchMode)
        defer {
            if let saved { defaults.set(saved, forKey: UserDefaultsKeys.browserSearchMode) }
            else { defaults.removeObject(forKey: UserDefaultsKeys.browserSearchMode) }
        }
        let model = BrowserViewModel()
        model.contentSearchModelIsInstalled = { false }
        model.images = [ImageFile(url: URL(fileURLWithPath: "/x/a.jpg")), ImageFile(url: URL(fileURLWithPath: "/x/b.jpg"))]
        model.searchMode = .content
        model.searchText = "dog"
        for _ in 0..<300 where model.contentSearchState != .needsModel {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.contentSearchState == .needsModel)
        #expect(model.visibleImages.count == 2)
    }
}

/// Runs the real MobileCLIP encoders when a directory holding `mobileclip_s2_image.mlmodelc`,
/// `mobileclip_s2_text.mlmodelc` and `merges.txt` is given via `CONTENT_SEARCH_MODEL_DIR`
/// (pass `TEST_RUNNER_CONTENT_SEARCH_MODEL_DIR` to xcodebuild). Skipped otherwise, e.g. on CI.
@Suite("Content search with the real model")
struct ContentSearchRealModelTests {
    nonisolated static var modelDirectory: URL? {
        ProcessInfo.processInfo.environment["CONTENT_SEARCH_MODEL_DIR"].map { URL(fileURLWithPath: $0) }
    }

    @Test("colour descriptions rank solid-colour photos correctly", .enabled(if: modelDirectory != nil))
    func colours() async throws {
        let source = try #require(Self.modelDirectory)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = ContentSearchModelStore.Locations(root: root)
        try FileManager.default.createDirectory(at: locations.compiledDirectory, withIntermediateDirectories: true)
        for component in ContentSearchModelStore.Component.allCases {
            try FileManager.default.copyItem(
                at: source.appendingPathComponent("\(component.packageName).mlmodelc"),
                to: locations.compiledModelURL(component)
            )
        }
        try FileManager.default.copyItem(at: source.appendingPathComponent("merges.txt"), to: locations.mergesURL)
        try Data(ContentSearchModelStore.embeddingVersion.utf8).write(to: locations.revisionStamp)
        #expect(locations.isInstalled)

        let encoder = ContentSearchEncoder(locations: locations)
        func solid(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(
                data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            return try #require(context.makeImage())
        }
        let redImage = try encoder.embedding(for: solid(0.9, 0.05, 0.05))
        let blueImage = try encoder.embedding(for: solid(0.05, 0.1, 0.9))
        let redText = try encoder.embedding(for: "a red image")
        let blueText = try encoder.embedding(for: "a blue image")
        func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        #expect(abs(dot(redImage, redImage) - 1) < 0.001)
        #expect(dot(redImage, redText) > dot(blueImage, redText))
        #expect(dot(blueImage, blueText) > dot(redImage, blueText))
    }
}

@Suite("Content search model download feedback")
@MainActor
struct ContentSearchModelDownloadFeedbackTests {
    @Test("throughput averages a sliding window and publishes at most twice a second")
    func throughput() {
        var meter = DownloadThroughput()
        let start = ContinuousClock.now
        #expect(meter.record(bytes: 0, at: start) == nil)
        #expect(meter.record(bytes: 1_000_000, at: start + .milliseconds(100)) == nil) // too soon to judge
        let rate = meter.record(bytes: 2_000_000, at: start + .seconds(1))
        #expect(rate.map { abs($0 - 2_000_000) < 1 } == true)
        #expect(meter.record(bytes: 2_100_000, at: start + .milliseconds(1_200)) == nil) // throttled
        // Old samples leave the 3 s window, so a stall shows up as a falling rate.
        let later = meter.record(bytes: 2_100_000, at: start + .seconds(5))
        #expect(later.map { $0 < 200_000 } == true)
    }

    @Test("readouts format amount, rate and percentage")
    func text() {
        #expect(DownloadProgressText.amount(downloaded: 42_000_000, total: 199_000_000).contains("42"))
        #expect(DownloadProgressText.rate(3_400_000).hasSuffix("/s"))
        #expect(DownloadProgressText.percent(1.5) == (1.0).formatted(.percent.precision(.fractionLength(0))))
    }

    @Test("a running download reports bytes, folds into Activity, and un-folds when it ends")
    func foldsIntoActivity() async throws {
        let gate = AsyncGate()
        let manager = ContentSearchModelManager(
            initialState: .notInstalled,
            installer: { progress in
                progress(0.475) // half of the 0…0.95 transfer range
                await gate.wait()
            },
            remover: {},
            foldDelay: .milliseconds(50)
        )
        manager.download()
        for _ in 0..<200 where manager.downloadedByteCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(manager.downloadedByteCount == manager.totalByteCount / 2)
        #expect(!manager.isDownloadFoldedIntoActivity)
        for _ in 0..<200 where !manager.isDownloadFoldedIntoActivity {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(manager.isDownloadFoldedIntoActivity)
        await gate.open()
        for _ in 0..<200 where manager.state != .installed {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(manager.state == .installed)
        #expect(!manager.isDownloadFoldedIntoActivity)
    }

    private actor AsyncGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }
}
