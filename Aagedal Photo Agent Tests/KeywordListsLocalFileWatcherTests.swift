import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Keyword lists local file watcher")
struct KeywordListsLocalFileWatcherTests {
    private let root = URL(fileURLWithPath: "/virtual/Lists", isDirectory: true)

    @Test("An outside edit to the Person Names file maps to that list only")
    func mapsPersonNamesFile() {
        let keys = KeywordListsStore.keysForLocalFileChanges(
            paths: [root.appendingPathComponent("structured/personShown.txt")],
            requiresFullRescan: false,
            root: root
        )
        #expect(keys == [.structuredPersonShown])
    }

    @Test("Editor temp files and unrelated files are ignored")
    func ignoresUnrelatedFiles() {
        let keys = KeywordListsStore.keysForLocalFileChanges(
            paths: [
                root.appendingPathComponent("structured/personShown.txt.sb-1a2b3c"),
                root.appendingPathComponent("structured/.DS_Store"),
                root.appendingPathComponent("structured"),
                URL(fileURLWithPath: "/virtual/Elsewhere/structured/personShown.txt"),
            ],
            requiresFullRescan: false,
            root: root
        )
        #expect(keys.isEmpty)
    }

    @Test("Several lists in one batch, and a lossy batch reloads every list")
    func batchesAndRescan() {
        let keys = KeywordListsStore.keysForLocalFileChanges(
            paths: [
                root.appendingPathComponent("structured/keywords.txt"),
                root.appendingPathComponent("structured/personShown.txt"),
            ],
            requiresFullRescan: false,
            root: root
        )
        #expect(Set(keys) == [.structured, .structuredPersonShown])

        let all = KeywordListsStore.keysForLocalFileChanges(paths: [], requiresFullRescan: true, root: root)
        #expect(all.contains(.structuredPersonShown))
        #expect(all.contains(.structured))
        #expect(all.contains(.structuredLibrary))
        #expect(all.count > 3)
    }

    @Test("FSEvents real paths match a root reached through a symlink")
    func matchesThroughSymlinkedRoot() throws {
        let realRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalWatcherReal-\(UUID().uuidString)", isDirectory: true)
        let linkRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalWatcherLink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: realRoot.appendingPathComponent("structured"), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)
        defer {
            try? FileManager.default.removeItem(at: linkRoot)
            try? FileManager.default.removeItem(at: realRoot)
        }
        // FSEvents reports the resolved location; the file itself may already be gone (renamed away).
        let reported = URL(fileURLWithPath: realRoot.resolvingSymlinksInPath().path)
            .appendingPathComponent("structured/personShown.txt")
        let keys = KeywordListsStore.keysForLocalFileChanges(
            paths: [reported], requiresFullRescan: false, root: linkRoot
        )
        #expect(keys == [.structuredPersonShown])
    }

    @Test("Turning list sync off starts the local watcher; turning it on stops it")
    @MainActor
    func coordinatorTogglesLocalWatching() {
        var enabled = false
        var calls: [Bool] = []
        let coordinator = KeywordListsCloudCoordinator(
            isEnabled: { enabled },
            makeMetadataQuery: { NSMetadataQuery() },
            startMetadataQuery: { _ in },
            stopMetadataQuery: { _ in },
            setLocalWatchingActive: { calls.append($0) }
        )
        coordinator.refresh()
        #expect(calls == [true])

        enabled = true
        coordinator.refresh(resolvedRoot: URL(fileURLWithPath: "/virtual/cloud/Lists"))
        #expect(calls == [true, false])

        enabled = false
        coordinator.refresh(resolvedRoot: URL(fileURLWithPath: "/virtual/local/Lists"))
        #expect(calls == [true, false, true])
    }

    @Test("The watcher never runs inside the test process unless asked")
    @MainActor
    func sharedWatcherIsInertInTests() {
        KeywordListsLocalFileWatcher.shared.setActive(true)
        #expect(!KeywordListsLocalFileWatcher.shared.isWatching)
    }

    @Test("Ignoring own writes still delivers another program's edit")
    func monitorIgnoresOwnProcessButNotOthers() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalWatcherEvents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let probe = LocalWatcherEventProbe()
        let monitor = try #require(FolderChangeMonitor(url: folder, ignoresOwnProcessChanges: true) { batch in
            let names = batch.paths.map(\.lastPathComponent)
            Task { await probe.record(names) }
        })
        defer { monitor.cancel() }
        try await Task.sleep(for: .milliseconds(150))

        try Data("Own write\n".utf8).write(to: folder.appendingPathComponent("own.txt"))

        let outside = folder.appendingPathComponent("outside.txt")
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/bin/sh")
        writer.arguments = ["-c", "printf 'Outside edit\\n' > \"$1\"", "sh", outside.path]
        try writer.run()
        writer.waitUntilExit()
        #expect(writer.terminationStatus == 0)

        #expect(await probe.wait(for: "outside.txt"))
        // Events are delivered in order, so the own write would have arrived by now.
        #expect(await !probe.names.contains("own.txt"))
    }
}

private actor LocalWatcherEventProbe {
    private(set) var names: Set<String> = []

    func record(_ newNames: [String]) {
        names.formUnion(newNames)
    }

    func wait(for name: String, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !names.contains(name), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return names.contains(name)
    }
}
