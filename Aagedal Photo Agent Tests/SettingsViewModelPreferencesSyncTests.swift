import Foundation
import Testing
@testable import Aagedal_Photo_Agent

/// iCloud preference sync writes pulled values straight into UserDefaults and posts
/// `PreferencesSyncService.didChangeRemotely`. The shared Settings model must pick them up
/// without echoing them back (which would re-push them to iCloud).
@MainActor
@Suite("Settings view model remote preference refresh")
struct SettingsViewModelPreferencesSyncTests {
    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    private static let keys = [
        UserDefaultsKeys.exportQualitySDR,
        UserDefaultsKeys.exportFormatHDR,
        UserDefaultsKeys.showOriginalThumbnails,
        UserDefaultsKeys.browserFileVisibility,
        UserDefaultsKeys.hiddenDevelopSliders,
    ]

    @Test("External editors are detected off the main actor after init, not inside it")
    func editorDetectionIsDeferred() async {
        let viewModel = SettingsViewModel()
        // init returns before any Launch Services lookup has been published.
        #expect(!viewModel.hasDetectedEditors)
        #expect(viewModel.detectedEditors.isEmpty)

        await viewModel.waitForEditorDetection()
        #expect(viewModel.hasDetectedEditors)
        #expect(viewModel.detectedEditors == SettingsViewModel.detectEditors())
    }

    @Test("Re-reading synced values updates the model without writing preferences back")
    func remoteChangeRefreshesWithoutWriteBack() {
        let store = AppDefaults.store
        let saved = Self.keys.map { store.object(forKey: $0) }
        defer {
            for (key, value) in zip(Self.keys, saved) { store.set(value, forKey: key) }
        }
        for key in Self.keys { store.removeObject(forKey: key) }

        let viewModel = SettingsViewModel()
        #expect(viewModel.exportQualitySDR == 0.92)
        #expect(viewModel.showOriginalThumbnails == false)
        #expect(viewModel.hiddenDevelopSliders.isEmpty)

        // What PreferencesSyncService.applyRemoteToLocal does for values from another Mac.
        store.set(0.5, forKey: UserDefaultsKeys.exportQualitySDR)
        store.set(ExportFormatHDR.heic10bit.rawValue, forKey: UserDefaultsKeys.exportFormatHDR)
        store.set(true, forKey: UserDefaultsKeys.showOriginalThumbnails)
        store.set(BrowserFileVisibility.media.rawValue, forKey: UserDefaultsKeys.browserFileVisibility)
        store.set([DevelopSlider.contrast.rawValue], forKey: UserDefaultsKeys.hiddenDevelopSliders)

        let defaultsWrites = Counter()
        let visibilityPosts = Counter()
        let center = NotificationCenter.default
        let writeToken = center.addObserver(
            forName: UserDefaults.didChangeNotification, object: store, queue: nil
        ) { _ in defaultsWrites.value += 1 }
        let visibilityToken = center.addObserver(
            forName: .showAllFilesChanged, object: nil, queue: nil
        ) { _ in visibilityPosts.value += 1 }
        defer {
            center.removeObserver(writeToken)
            center.removeObserver(visibilityToken)
        }

        // Call the refresh directly: the hosting app's own Settings model and browser panes
        // also observe the remote-change notification and would muddy the write count.
        viewModel.applyStoredValues()

        #expect(viewModel.exportQualitySDR == 0.5)
        #expect(viewModel.exportFormatHDR == .heic10bit)
        #expect(viewModel.showOriginalThumbnails)
        #expect(viewModel.fileVisibility == .media)
        #expect(viewModel.hiddenDevelopSliders == [.contrast])
        // Nothing was written back, so PreferencesSyncService has nothing to re-push...
        #expect(defaultsWrites.value == 0)
        // ...while the browser panes are still told the visibility changed.
        #expect(visibilityPosts.value == 1)
    }

    @Test("The remote-change notification refreshes the model, and later edits keep the other Mac's values")
    func editAfterRemoteChangeDoesNotRevert() {
        let store = AppDefaults.store
        let key = UserDefaultsKeys.hiddenDevelopSliders
        let saved = store.object(forKey: key)
        defer { store.set(saved, forKey: key) }
        store.removeObject(forKey: key)

        let viewModel = SettingsViewModel()
        store.set([DevelopSlider.contrast.rawValue], forKey: key)
        NotificationCenter.default.post(name: PreferencesSyncService.didChangeRemotely, object: nil)
        #expect(viewModel.hiddenDevelopSliders == [.contrast])

        viewModel.setDevelopSlider(.clarity, visible: false)

        #expect(store.stringArray(forKey: key) == [DevelopSlider.clarity.rawValue, DevelopSlider.contrast.rawValue])
    }

    @Test("Structured metadata groups start hidden, persist, sync, and reset to hidden")
    func structuredEditorialSectionVisibility() {
        let store = AppDefaults.store
        let key = UserDefaultsKeys.hiddenStructuredEditorialSections
        let fieldsKey = UserDefaultsKeys.hiddenIPTCMetadataFields
        let saved = store.object(forKey: key)
        let savedFields = store.object(forKey: fieldsKey)
        defer {
            store.set(saved, forKey: key)
            store.set(savedFields, forKey: fieldsKey)
        }
        store.removeObject(forKey: key)

        let viewModel = SettingsViewModel()
        #expect(viewModel.visibleStructuredEditorialSections.isEmpty)
        #expect(PreferencesSyncService.syncedKeys.contains(key))

        viewModel.setStructuredEditorialSection(.locationsCreated, visible: true)
        #expect(viewModel.visibleStructuredEditorialSections == [.locationsCreated])
        #expect(store.stringArray(forKey: key) == ["creatorContactInfo", "locationsShown"])

        viewModel.hiddenStructuredEditorialSections.removeAll()
        viewModel.applyStoredValues()
        #expect(viewModel.hiddenStructuredEditorialSections.isEmpty)

        store.set(["locationsCreated", "unknown"], forKey: key)
        viewModel.applyStoredValues()
        #expect(viewModel.hiddenStructuredEditorialSections == [.locationsCreated])

        viewModel.resetIPTCMetadataFieldVisibility()
        #expect(viewModel.hiddenStructuredEditorialSections == StructuredEditorialSection.defaultHidden)
    }
}

/// In-memory stand-in for `NSUbiquitousKeyValueStore`; tests never touch real iCloud.
@MainActor
private final class InMemoryCloudKeyValueStore: PreferencesCloudKeyValueStore {
    var values: [String: Any] = [:]
    private(set) var removedKeys: [String] = []
    private(set) var synchronizeCount = 0
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) {
        removedKeys.append(key)
        values.removeValue(forKey: key)
    }
    @discardableResult func synchronize() -> Bool {
        synchronizeCount += 1
        return true
    }
}

@MainActor
@Suite("Preferences sync enabling", .serialized)
struct PreferencesSyncEnablingTests {
    private func isolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "PreferencesSyncEnablingTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suiteName)), suiteName)
    }

    @Test("enabling on a second Mac adopts the cloud settings and only seeds keys the cloud lacks")
    func enablingAdoptsExistingCloudValues() throws {
        let (defaults, suiteName) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()
        cloud.values[UserDefaultsKeys.exportQualitySDR] = 0.5
        cloud.values[UserDefaultsKeys.thumbnailSortOrder] = "name"
        defaults.set(0.9, forKey: UserDefaultsKeys.exportQualitySDR)
        defaults.set("jpeg", forKey: UserDefaultsKeys.exportFormatSDR)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        // The first Mac's settings win on this Mac…
        #expect(defaults.double(forKey: UserDefaultsKeys.exportQualitySDR) == 0.5)
        #expect(defaults.string(forKey: UserDefaultsKeys.thumbnailSortOrder) == "name")
        // …the cloud keeps them, gains only what it lacked, and loses nothing.
        #expect(cloud.values[UserDefaultsKeys.exportQualitySDR] as? Double == 0.5)
        #expect(cloud.values[UserDefaultsKeys.exportFormatSDR] as? String == "jpeg")
        #expect(cloud.values[UserDefaultsKeys.thumbnailSortOrder] as? String == "name")
        #expect(cloud.removedKeys.isEmpty)
    }

    @Test("enabling on the first Mac seeds the empty cloud with local values")
    func enablingSeedsEmptyCloud() throws {
        let (defaults, suiteName) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()
        defaults.set(0.8, forKey: UserDefaultsKeys.exportQualitySDR)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        #expect(cloud.values[UserDefaultsKeys.exportQualitySDR] as? Double == 0.8)
        #expect(cloud.removedKeys.isEmpty)
        #expect(defaults.bool(forKey: UserDefaultsKeys.preferencesICloudEnabled))
    }
}

@MainActor
@Suite("Preferences sync re-enabling", .serialized)
struct PreferencesSyncReEnablingTests {
    @Test("turning sync back on where it was last written pushes this Mac's newer local values")
    func reEnablingOnSameMacPushesLocal() throws {
        let suiteName = "PreferencesSyncReEnablingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()
        defaults.set(0.8, forKey: UserDefaultsKeys.exportQualitySDR)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        service.setEnabled(false)
        // Changed while sync was off; the cloud still holds the old copy.
        defaults.set(0.3, forKey: UserDefaultsKeys.exportQualitySDR)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        #expect(defaults.double(forKey: UserDefaultsKeys.exportQualitySDR) == 0.3)
        #expect(cloud.values[UserDefaultsKeys.exportQualitySDR] as? Double == 0.3)
    }

    @Test("when another Mac wrote last, enabling pulls its values first")
    func anotherMacWroteLastPulls() throws {
        let suiteName = "PreferencesSyncReEnablingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()
        defaults.set(0.8, forKey: UserDefaultsKeys.exportQualitySDR)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        service.setEnabled(false)
        // Another Mac pushes a newer value and becomes the last writer.
        cloud.values[UserDefaultsKeys.exportQualitySDR] = 0.5
        cloud.values[PreferencesSyncService.lastWriterKey] = ["device": "other-mac", "time": 1.0]
        defaults.set(0.3, forKey: UserDefaultsKeys.exportQualitySDR)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        #expect(defaults.double(forKey: UserDefaultsKeys.exportQualitySDR) == 0.5)
        #expect(cloud.values[UserDefaultsKeys.exportQualitySDR] as? Double == 0.5)
    }

    @Test("local preference push does not self-trigger an infinite sync loop")
    func localPushDoesNotSelfLoop() async throws {
        let suiteName = "PreferencesSyncReEnablingTests.NoLoop.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        let baselineSyncs = cloud.synchronizeCount
        defaults.set(0.65, forKey: UserDefaultsKeys.exportQualitySDR)

        // Wait past one 0.5s debounce window so the single push completes.
        try await Task.sleep(for: .milliseconds(700))
        let afterFirstPush = cloud.synchronizeCount
        #expect(afterFirstPush == baselineSyncs + 1)
        #expect(cloud.values[UserDefaultsKeys.exportQualitySDR] as? Double == 0.65)

        // Wait past another debounce window; stampLastWriter() must NOT re-trigger a push.
        try await Task.sleep(for: .milliseconds(700))
        #expect(cloud.synchronizeCount == afterFirstPush)

        // Unrelated local-only key writes must also not trigger cloud pushes.
        defaults.set("unrelated-local-value", forKey: "nonSyncedTestKey")
        try await Task.sleep(for: .milliseconds(700))
        #expect(cloud.synchronizeCount == afterFirstPush)
    }

    @Test("variableAffixRules is synced and remote removals clear local overrides")
    func remoteRemovalClearsSyncedVariableDefaults() throws {
        #expect(PreferencesSyncService.syncedKeys.contains(UserDefaultsKeys.variableAffixRules))
        #expect(PreferencesSyncService.syncedKeys.contains(UserDefaultsKeys.variableListSeparators))

        let suiteName = "PreferencesSyncReEnablingTests.RemoteRemoval.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()

        let customSeparators = VariableListSeparatorSettings(
            personSeparator: " / ",
            personFinalSeparator: " & ",
            keywordSeparator: "; "
        )
        VariableListSeparatorSettingsStore.save(customSeparators, to: defaults)
        let customRules = [VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: ", ")]
        VariableAffixSettingsStore.saveRules(customRules, to: defaults)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.setEnabled(true)
        defer { service.setEnabled(false) }

        #expect(cloud.values[UserDefaultsKeys.variableListSeparators] != nil)
        #expect(cloud.values[UserDefaultsKeys.variableAffixRules] != nil)

        // Simulate another Mac resetting both settings back to defaults (removing them from KVS).
        cloud.removeObject(forKey: UserDefaultsKeys.variableListSeparators)
        cloud.removeObject(forKey: UserDefaultsKeys.variableAffixRules)
        NotificationCenter.default.post(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            userInfo: [
                NSUbiquitousKeyValueStoreChangedKeysKey: [
                    UserDefaultsKeys.variableListSeparators,
                    UserDefaultsKeys.variableAffixRules,
                ]
            ]
        )

        #expect(VariableListSeparatorSettingsStore.load(from: defaults) == .default)
        #expect(VariableAffixSettingsStore.loadRules(from: defaults).isEmpty)
    }

    @Test("PreferencesSyncService.start() clears locally cached keys deleted by another Mac while offline")
    func startRemovesKeysDeletedByOtherMac() throws {
        let suiteName = "PreferencesSyncServiceOfflineDelete-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloud = InMemoryCloudKeyValueStore()

        // Mac B had custom separators locally and sync enabled.
        defaults.set(true, forKey: UserDefaultsKeys.preferencesICloudEnabled)
        let customSeparators = VariableListSeparatorSettings(personSeparator: " / ", personFinalSeparator: " & ")
        VariableListSeparatorSettingsStore.save(customSeparators, to: defaults)

        // Mac A wrote last and cleared variableListSeparators (absent in cloud).
        cloud.set(["device": "mac-a-device-id", "time": Date().timeIntervalSince1970], forKey: PreferencesSyncService.lastWriterKey)

        let service = PreferencesSyncService(kvs: cloud, defaults: defaults)
        service.start()
        defer { service.setEnabled(false) }

        #expect(VariableListSeparatorSettingsStore.load(from: defaults) == .default)
    }
}

@Suite("Sparkle update channels")
struct SparkleUpdateChannelTests {
    @Test("beta and release-candidate builds opt into the beta channel; stable builds use default")
    func allowedChannelsByReleaseVersion() {
        #expect(SparkleUpdaterService.allowedChannels(forReleaseVersion: "3.0.0-beta.13") == ["beta"])
        #expect(SparkleUpdaterService.allowedChannels(forReleaseVersion: "3.0.0-rc.1") == ["beta"])
        #expect(SparkleUpdaterService.allowedChannels(forReleaseVersion: "3.0.0") == [])
        #expect(SparkleUpdaterService.allowedChannels(forReleaseVersion: "") == [])
    }
}
