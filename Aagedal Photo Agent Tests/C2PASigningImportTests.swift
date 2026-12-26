import CryptoKit
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("C2PA signing import transaction", .serialized)
@MainActor
struct C2PASigningImportTests {
    @Test("A PEM block ending exactly at end of file (no trailing newline) is extracted, not a crash")
    func pemBlockAtEndOfFile() {
        let key = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"
        #expect(C2PASigningConfigurationService.pemBlock(in: key, header: "PRIVATE KEY") == key + "\n")
        #expect(C2PASigningConfigurationService.pemBlock(in: key + "\n", header: "PRIVATE KEY") == key + "\n")
        // An END marker before its BEGIN is not a block.
        let reversed = "-----END PRIVATE KEY-----\n-----BEGIN PRIVATE KEY-----\nAAAA"
        #expect(C2PASigningConfigurationService.pemBlock(in: reversed, header: "PRIVATE KEY") == nil)
    }

    @Test("PEM import extracts full certificate chain and never writes private keys to the cert file")
    func pemImportExtractsOnlyCertificateBlocks() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-pem-strip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cert1 = "-----BEGIN CERTIFICATE-----\nCERT1\n-----END CERTIFICATE-----"
        let cert2 = "-----BEGIN CERTIFICATE-----\nCERT2\n-----END CERTIFICATE-----"
        let encryptedKey = "-----BEGIN ENCRYPTED PRIVATE KEY-----\nSECRET\n-----END ENCRYPTED PRIVATE KEY-----"
        let combined = "\(cert1)\n\(cert2)\n\(encryptedKey)\n"
        let sourceURL = root.appendingPathComponent("combined.pem")
        try Data(combined.utf8).write(to: sourceURL)

        let persistence = TestPersistence(certificateURL: root.appendingPathComponent("signing_cert.pem"), failure: nil)
        let service = C2PASigningConfigurationService(persistence: persistence)
        _ = try await service.importCertificate(from: sourceURL, password: "", requestID: UUID())

        let written = String(decoding: try #require(persistence.certificateData), as: UTF8.self)
        #expect(written.contains("CERT1"))
        #expect(written.contains("CERT2"))
        #expect(!written.contains("PRIVATE KEY"))
        #expect(!written.contains("SECRET"))
    }

    @Test("Test signer manifest omits the user certificate")
    func testSignerManifestOmitsCertificate() throws {
        let data = try C2PASigningService.buildManifestJSON(
            title: "test.jpg",
            author: nil,
            actions: [],
            certificatePath: "",
            claimGenerator: "Aagedal Photo Agent/1.0"
        )
        let manifest = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(manifest["sign_cert"] == nil)
        #expect(manifest["alg"] as? String == "es256")
    }

    @Test("A redacted render of a camera-signed photo is signed without the unredacted parent")
    func redactedRenderOmitsParentIngredient() {
        var maskBlur = CameraRawSettings()
        maskBlur.localAdjustments = [MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: 80, blackOut: nil))]
        var blackOut = CameraRawSettings()
        blackOut.localAdjustments = [MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: nil, blackOut: true))]
        var globalBlur = CameraRawSettings()
        globalBlur.anonymizer = AnonymizerSettings(amount: 40, blackOut: nil)
        var ordinaryEdit = CameraRawSettings()
        ordinaryEdit.exposure2012 = 0.5
        ordinaryEdit.localAdjustments = [MaskAdjustment(name: "Sky", exposure: -0.5)]
        var disabledRedaction = CameraRawSettings()
        var disabledMask = MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: 80, blackOut: nil))
        disabledMask.enabled = false
        disabledRedaction.localAdjustments = [disabledMask]

        for redacted in [maskBlur, blackOut, globalBlur] {
            #expect(redacted.hasActiveRedaction)
            #expect(C2PARenderSigningMode.forRender(sourceHasC2PA: true, renderedSettings: redacted)
                == .signOmittingRedactedParent)
            #expect(C2PARenderSigningMode.forRender(sourceHasC2PA: false, renderedSettings: redacted) == .sign)
        }
        for unredacted in [ordinaryEdit, disabledRedaction, CameraRawSettings()] {
            #expect(!unredacted.hasActiveRedaction)
            #expect(C2PARenderSigningMode.forRender(sourceHasC2PA: true, renderedSettings: unredacted)
                == .signWithParentIngredient)
        }
        #expect(C2PARenderSigningMode.forRender(sourceHasC2PA: true, renderedSettings: nil) == .signWithParentIngredient)
        #expect(C2PARenderSigningMode.forRender(sourceHasC2PA: false, renderedSettings: nil) == .sign)
    }

    @Test("Plain signing arguments never reference a parent ingredient")
    func signingArgumentConstruction() {
        let plain = C2PASigningService.signArguments(
            imagePath: "/out/render.jpg", manifestPath: "/tmp/m.json", outputPath: "/tmp/o.jpg")
        #expect(plain == ["/out/render.jpg", "-m", "/tmp/m.json", "-o", "/tmp/o.jpg", "-f"])
        #expect(!plain.contains("-p"))
        #expect(!plain.contains("--ingredient"))

        let withParent = C2PASigningService.signArguments(
            imagePath: "/out/render.jpg", manifestPath: "/tmp/m.json", outputPath: "/tmp/o.jpg",
            parentIngredientDirectoryPath: "/tmp/ingredient")
        #expect(withParent == ["/out/render.jpg", "-m", "/tmp/m.json", "-p", "/tmp/ingredient", "-o", "/tmp/o.jpg", "-f"])
        #expect(C2PASigningService.ingredientExtractionArguments(
            parentPath: "/src/camera.jpg", ingredientDirectoryPath: "/tmp/ingredient")
            == ["/src/camera.jpg", "--ingredient", "-o", "/tmp/ingredient"])
    }

    @Test("A redacted render records the redaction in the manifest's actions")
    func redactionIsRecordedInActions() throws {
        var settings = CameraRawSettings()
        settings.localAdjustments = [MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: 80, blackOut: nil))]
        let actions = C2PAAction.fromSettings(settings)
        #expect(actions.contains { $0.action == "c2pa.edited" && $0.description == C2PAAction.redactionDescription })

        var plain = CameraRawSettings()
        plain.exposure2012 = 1
        #expect(!C2PAAction.fromSettings(plain).contains { $0.description == C2PAAction.redactionDescription })

        let manifest = try C2PASigningService.buildManifestJSON(
            title: "render.jpg", author: nil, actions: actions, certificatePath: "",
            claimGenerator: "Aagedal Photo Agent/1.0")
        #expect(String(decoding: manifest, as: UTF8.self).contains("Regions redacted"))
    }

    @Test("Private-key export failure leaves the prior pair untouched")
    func keyExportFailurePreservesExistingPair() async throws {
        let fixture = try Fixture(importer: .failure)
        defer { fixture.cleanUp() }

        await #expect(throws: TestError.self) {
            try await fixture.viewModel.importC2PACertificate(
                from: fixture.importURL,
                password: "wrong",
                requestID: UUID()
            )
        }
        fixture.assertPriorPair()
    }

    @Test("Keychain save failure leaves the prior pair untouched")
    func keychainFailurePreservesExistingPair() async throws {
        let fixture = try Fixture(persistenceFailure: .keySave)
        defer { fixture.cleanUp() }

        await #expect(throws: TestError.self) {
            try await fixture.viewModel.importC2PACertificate(
                from: fixture.importURL,
                password: "password",
                requestID: UUID()
            )
        }
        fixture.assertPriorPair()
    }

    @Test("Certificate replacement failure rolls back the private key")
    func certificateFailureRollsBackPrivateKey() async throws {
        let fixture = try Fixture(persistenceFailure: .certificateReplace)
        defer { fixture.cleanUp() }

        await #expect(throws: TestError.self) {
            try await fixture.viewModel.importC2PACertificate(
                from: fixture.importURL,
                password: "password",
                requestID: UUID()
            )
        }
        fixture.assertPriorPair()
    }

    @Test("Successful import replaces certificate and private key together")
    func successfulImportReplacesExistingPair() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }

        let requestID = UUID()
        let task = Task {
            try await fixture.viewModel.importC2PACertificate(
                from: fixture.importURL,
                password: "password",
                requestID: requestID
            )
        }
        let result = try await task.value

        #expect(result == .committed(C2PACertificateImportCommit(
            requestID: requestID,
            certificateURL: fixture.persistence.certificateURL,
            subject: "New signer",
            expiry: "Jan 1, 2030",
            configurationChanged: true,
            cancellationObservedAfterCommit: false
        )))
        #expect(fixture.persistence.certificateData == Data("new certificate".utf8))
        #expect(fixture.persistence.privateKey == "new key")
        #expect(fixture.viewModel.c2paCertificatePath == fixture.persistence.certificateURL.path)
        #expect(fixture.viewModel.c2paCertificateSubject == "New signer")
        #expect(fixture.viewModel.c2paCertificateExpiry == "Jan 1, 2030")
    }

    @Test("Certificate parsing runs away from the main actor")
    func certificateParsingRunsOffMainActor() async throws {
        let certificateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-off-main-\(UUID().uuidString).pem")
        defer { try? FileManager.default.removeItem(at: certificateURL.appendingPathExtension("staged")) }
        let persistence = TestPersistence(certificateURL: certificateURL, failure: nil)
        let importer = ImporterProbe()
        let service = C2PASigningConfigurationService(
            persistence: persistence,
            pkcs12Importer: importer
        )

        _ = try await Task { @MainActor in
            try await service.importCertificate(
                from: URL(fileURLWithPath: "/virtual/import.p12"),
                password: "password",
                requestID: UUID()
            )
        }.value

        #expect(importer.invocationCount == 1)
        #expect(!importer.ranOnMainThread)
    }

    @Test("Queued cancellation does not enter a second certificate read")
    func queuedCancellationIsExplicitAndSerialized() async throws {
        let certificateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-serialized-\(UUID().uuidString).pem")
        defer { try? FileManager.default.removeItem(at: certificateURL.appendingPathExtension("staged")) }
        let persistence = TestPersistence(certificateURL: certificateURL, failure: nil)
        let importer = BlockingImporterProbe()
        let service = C2PASigningConfigurationService(
            persistence: persistence,
            pkcs12Importer: importer
        )
        let firstID = UUID()
        let secondID = UUID()
        let first = Task {
            try await service.importCertificate(
                from: URL(fileURLWithPath: "/virtual/first.p12"),
                password: "password",
                requestID: firstID
            )
        }
        try await importer.waitUntilFirstImportStarts()
        let second = Task {
            try await service.importCertificate(
                from: URL(fileURLWithPath: "/virtual/second.p12"),
                password: "password",
                requestID: secondID
            )
        }
        second.cancel()
        importer.releaseFirstImport()

        _ = try await first.value
        let secondResult = try await second.value

        #expect(secondResult == .cancelledBeforeRead(requestID: secondID))
        #expect(importer.invocationCount == 1)
        #expect(importer.maximumConcurrentImports == 1)
    }

    @Test("Cancellation after replacement returns durable commit evidence")
    func cancellationAfterCommitIsDurable() async throws {
        let fixture = try Fixture(cancelAfterCertificateReplace: true)
        defer { fixture.cleanUp() }
        let requestID = UUID()

        let task = Task {
            try await fixture.viewModel.importC2PACertificate(
                from: fixture.importURL,
                password: "password",
                requestID: requestID
            )
        }
        let result = try await task.value

        guard case .committed(let commit) = result else {
            Issue.record("Expected a durable commit")
            return
        }
        #expect(commit.cancellationObservedAfterCommit)
        #expect(fixture.persistence.certificateData == Data("new certificate".utf8))
        #expect(fixture.viewModel.c2paCertificateSubject == "New signer")
    }

    @Test("App-scoped status refresh publishes availability and fails closed when the file disappears")
    func statusRefreshOwnsAvailability() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }

        let presentID = UUID()
        let present = await fixture.viewModel.refreshC2PACertificateStatus(
            requestID: presentID
        )
        #expect(present == .loaded(C2PACertificateStatusSnapshot(
            requestID: presentID,
            configuredPath: fixture.certificateURL.path,
            certificateExists: true
        )))
        #expect(fixture.viewModel.c2paHasCertificate)

        try FileManager.default.removeItem(at: fixture.certificateURL)
        let missingID = UUID()
        let missing = await fixture.viewModel.refreshC2PACertificateStatus(
            requestID: missingID
        )
        #expect(missing == .loaded(C2PACertificateStatusSnapshot(
            requestID: missingID,
            configuredPath: fixture.certificateURL.path,
            certificateExists: false
        )))
        #expect(!fixture.viewModel.c2paHasCertificate)
        #expect(fixture.viewModel.c2paCertificatePath.isEmpty)
    }

    @Test("Settings owns request identity and contains no direct certificate filesystem calls")
    func settingsSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let viewSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Settings/SettingsView.swift"
            ),
            encoding: .utf8
        )
        let modelSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/SettingsViewModel.swift"
            ),
            encoding: .utf8
        )
        let contentSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ContentView.swift"
            ),
            encoding: .utf8
        )
        let ftpSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/FTP/FTPUploadView.swift"
            ),
            encoding: .utf8
        )
        let start = try #require(modelSource.range(of: "// MARK: - C2PA Signing"))
        let end = try #require(modelSource.range(of: "    var detectedEditors:"))
        let c2paModelSource = String(modelSource[start.lowerBound..<end.lowerBound])

        #expect(viewSource.contains("guard c2paOperationRequestID == requestID else { return }"))
        #expect(viewSource.contains("c2paOperationTask?.cancel()"))
        #expect(c2paModelSource.contains("await c2paConfigurationService.importCertificate("))
        #expect(!c2paModelSource.contains("Data(contentsOf:"))
        #expect(!c2paModelSource.contains("FileManager.default"))
        #expect(!c2paModelSource.contains("String(contentsOf:"))
        #expect(contentSource.contains("await settingsViewModel.refreshC2PACertificateStatus("))
        #expect(contentSource.contains("hasC2PASigningCertificate: settingsViewModel.c2paHasCertificate"))
        #expect(ftpSource.contains("if hasC2PASigningCertificate"))
        #expect(!ftpSource.contains("SettingsViewModel.hasC2PASigningCertificate"))
    }

    private final class Fixture {
        let certificateURL: URL
        let importURL: URL
        let persistence: TestPersistence
        let viewModel: SettingsViewModel
        private let originalDefaults: [String: Any]

        init(
            importer: TestImporter.Mode = .success,
            persistenceFailure: TestPersistence.Failure? = nil,
            cancelAfterCertificateReplace: Bool = false
        ) throws {
            let certificateURL = FileManager.default.temporaryDirectory.appendingPathComponent("c2pa-import-test-\(UUID().uuidString).pem")
            let importURL = URL(fileURLWithPath: "/tmp/import.p12")
            try Data("old certificate".utf8).write(to: certificateURL)
            let persistence = TestPersistence(
                certificateURL: certificateURL,
                failure: persistenceFailure,
                cancelAfterCertificateReplace: cancelAfterCertificateReplace
            )
            let keys = [
                UserDefaultsKeys.c2paCertificatePath,
                UserDefaultsKeys.c2paCertificateSubject,
                UserDefaultsKeys.c2paCertificateExpiry,
                UserDefaultsKeys.c2paUseTestCertificate
            ]
            let originalDefaults = Dictionary(uniqueKeysWithValues: keys.compactMap { key in AppDefaults.store.object(forKey: key).map { (key, $0) } })
            AppDefaults.store.set(certificateURL.path, forKey: UserDefaultsKeys.c2paCertificatePath)
            AppDefaults.store.set("Old signer", forKey: UserDefaultsKeys.c2paCertificateSubject)
            AppDefaults.store.set("Jan 1, 2020", forKey: UserDefaultsKeys.c2paCertificateExpiry)
            AppDefaults.store.set(false, forKey: UserDefaultsKeys.c2paUseTestCertificate)
            self.certificateURL = certificateURL
            self.importURL = importURL
            self.persistence = persistence
            self.originalDefaults = originalDefaults
            viewModel = SettingsViewModel(c2paPersistence: persistence, pkcs12Importer: TestImporter(mode: importer))
        }

        func assertPriorPair() {
            #expect(persistence.certificateData == Data("old certificate".utf8))
            #expect(persistence.privateKey == "old key")
            #expect(viewModel.c2paCertificatePath == certificateURL.path)
            #expect(viewModel.c2paCertificateSubject == "Old signer")
            #expect(viewModel.c2paCertificateExpiry == "Jan 1, 2020")
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: certificateURL)
            try? FileManager.default.removeItem(at: certificateURL.appendingPathExtension("staged"))
            for key in [
                UserDefaultsKeys.c2paCertificatePath,
                UserDefaultsKeys.c2paCertificateSubject,
                UserDefaultsKeys.c2paCertificateExpiry,
                UserDefaultsKeys.c2paUseTestCertificate
            ] {
                if let value = originalDefaults[key] { AppDefaults.store.set(value, forKey: key) }
                else { AppDefaults.store.removeObject(forKey: key) }
            }
        }
    }

    private struct TestImporter: C2PAIdentityImporting {
        enum Mode: Sendable { case success, failure }
        let mode: Mode
        func importIdentity(from url: URL, password: String) throws -> C2PAImportedIdentity {
            if mode == .failure { throw TestError.failed }
            return C2PAImportedIdentity(certificatePEM: "new certificate", privateKeyPEM: "new key", subject: "New signer", expiry: "Jan 1, 2030")
        }
    }

    private final class TestPersistence: C2PASigningConfigurationPersisting, @unchecked Sendable {
        enum Failure { case keySave, certificateReplace }
        let certificateURL: URL
        var certificateData = Data("old certificate".utf8)
        var privateKey: String? = "old key"
        let failure: Failure?
        let cancelAfterCertificateReplace: Bool

        init(
            certificateURL: URL,
            failure: Failure?,
            cancelAfterCertificateReplace: Bool = false
        ) {
            self.certificateURL = certificateURL
            self.failure = failure
            self.cancelAfterCertificateReplace = cancelAfterCertificateReplace
        }
        func stageCertificate(_ pem: String) throws -> URL {
            let url = certificateURL.appendingPathExtension("staged")
            try Data(pem.utf8).write(to: url)
            return url
        }
        func replaceCertificate(with stagedURL: URL) throws {
            if failure == .certificateReplace { throw TestError.failed }
            certificateData = try Data(contentsOf: stagedURL)
            if cancelAfterCertificateReplace {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        func discardStagedCertificate(at stagedURL: URL) {
            try? FileManager.default.removeItem(at: stagedURL)
        }
        func restoreCertificate(_ data: Data?) throws { certificateData = data ?? Data() }
        func currentCertificateData() throws -> Data? { certificateData }
        func loadPrivateKey() -> String? { privateKey }
        func replacePrivateKey(with value: String?) throws {
            if failure == .keySave { throw TestError.failed }
            privateKey = value
        }
    }

    private enum TestError: Error { case failed }
}

private nonisolated final class ImporterProbe: C2PAIdentityImporting, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var observedMainThread = false

    func importIdentity(from url: URL, password: String) throws -> C2PAImportedIdentity {
        _ = url
        _ = password
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return C2PAImportedIdentity(
            certificatePEM: "new certificate",
            privateKeyPEM: "new key",
            subject: "New signer",
            expiry: "Jan 1, 2030"
        )
    }

    var invocationCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

private enum C2PAImportProbeError: Error {
    case timedOut
}

private nonisolated final class BlockingImporterProbe: C2PAIdentityImporting, @unchecked Sendable {
    private let condition = NSCondition()
    private var count = 0
    private var activeImports = 0
    private var maximumActive = 0
    private var firstImportReleased = false

    func importIdentity(from url: URL, password: String) throws -> C2PAImportedIdentity {
        _ = url
        _ = password
        condition.lock()
        count += 1
        activeImports += 1
        maximumActive = max(maximumActive, activeImports)
        condition.broadcast()
        if count == 1 {
            while !firstImportReleased {
                if !condition.waitBounded() { break }
            }
        }
        activeImports -= 1
        condition.unlock()
        return C2PAImportedIdentity(
            certificatePEM: "new certificate",
            privateKeyPEM: "new key",
            subject: "New signer",
            expiry: "Jan 1, 2030"
        )
    }

    func waitUntilFirstImportStarts() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while invocationCount == 0 {
            guard ContinuousClock.now < deadline else { releaseFirstImport(); throw C2PAImportProbeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func releaseFirstImport() {
        condition.lock()
        firstImportReleased = true
        condition.broadcast()
        condition.unlock()
    }

    var invocationCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return count
    }

    var maximumConcurrentImports: Int {
        condition.lock()
        defer { condition.unlock() }
        return maximumActive
    }
}

/// Fails the moves a test names, to exercise the signed-file swap's recovery paths.
nonisolated private final class FailingMoveFileManager: FileManager, @unchecked Sendable {
    var failsInstall = false
    var failsRestore = false
    var backupURL: URL?

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL.lastPathComponent.hasSuffix(".c2pa_backup") {
            if failsRestore { throw CocoaError(.fileWriteOutOfSpace) }
        } else if dstURL.lastPathComponent.hasSuffix(".c2pa_backup") {
            backupURL = dstURL
        } else if failsInstall {
            // A cross-volume move that ran out of space halfway leaves a partial file behind.
            try Data("partial".utf8).write(to: dstURL)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

@Suite("C2PA signed-file replacement", .serialized)
struct C2PASignedOutputReplacementTests {
    private func makeFiles() throws -> (folder: URL, image: URL, output: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-replace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("photo.jpg")
        let output = folder.appendingPathComponent("signed-output.jpg")
        try Data("original".utf8).write(to: image)
        try Data("signed".utf8).write(to: output)
        return (folder, image, output)
    }

    @Test("A successful swap installs the signed file and removes the backup")
    func successfulSwap() throws {
        let (folder, image, output) = try makeFiles()
        defer { try? FileManager.default.removeItem(at: folder) }
        try C2PASigningService.replaceWithSignedOutput(output, at: image)
        #expect(try Data(contentsOf: image) == Data("signed".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(leftovers == ["photo.jpg"])
    }

    @Test("A failed install puts the original back over a partial file")
    func failedInstallRestoresOriginal() throws {
        let (folder, image, output) = try makeFiles()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileManager = FailingMoveFileManager()
        fileManager.failsInstall = true
        #expect(throws: CocoaError.self) {
            try C2PASigningService.replaceWithSignedOutput(output, at: image, fileManager: fileManager)
        }
        #expect(try Data(contentsOf: image) == Data("original".utf8))
        let backup = try #require(fileManager.backupURL)
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    @Test("When the original can't be put back, its backup is kept and named")
    func failedRestoreKeepsBackup() throws {
        let (folder, image, output) = try makeFiles()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileManager = FailingMoveFileManager()
        fileManager.failsInstall = true
        fileManager.failsRestore = true
        do {
            try C2PASigningService.replaceWithSignedOutput(output, at: image, fileManager: fileManager)
            Issue.record("Expected the swap to fail")
        } catch C2PASigningError.originalKeptAtBackup(let fileName, let backupName) {
            #expect(fileName == "photo.jpg")
            #expect(backupName == ".photo.jpg.c2pa_backup")
        }
        let backup = try #require(fileManager.backupURL)
        #expect(try Data(contentsOf: backup) == Data("original".utf8))
    }

    @Test("PKCS#12 EC P-256 import exports valid PKCS#8 private key PEM and certificate expiry")
    func pkcs12ImportExportsValidECPrivateKeyAndExpiry() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-p12-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyURL = dir.appendingPathComponent("key.pem")
        let certURL = dir.appendingPathComponent("cert.pem")
        let p12URL = dir.appendingPathComponent("identity.p12")
        let password = "test-password"

        func runOpenSSL(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = args
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        try runOpenSSL(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", keyURL.path])
        try runOpenSSL([
            "req", "-new", "-x509", "-key", keyURL.path, "-out", certURL.path,
            "-days", "365", "-subj", "/CN=PhotoAgent Test Signer"
        ])
        try runOpenSSL([
            "pkcs12", "-export", "-inkey", keyURL.path, "-in", certURL.path,
            "-out", p12URL.path, "-passout", "pass:\(password)"
        ])

        let imported = try SecurityPKCS12IdentityImporter().importIdentity(from: p12URL, password: password)
        #expect(imported.subject == "PhotoAgent Test Signer")
        #expect(!imported.expiry.isEmpty)
        #expect(imported.certificatePEM.contains("-----BEGIN CERTIFICATE-----"))
        let parsedKey = try P256.Signing.PrivateKey(pemRepresentation: imported.privateKeyPEM)
        let originalKey = try P256.Signing.PrivateKey(
            pemRepresentation: String(contentsOf: keyURL, encoding: .utf8)
        )
        #expect(parsedKey.rawRepresentation == originalKey.rawRepresentation)
    }

    @Test("replaceWithSignedOutput succeeds even when a stale .c2pa_backup already exists")
    func swapSucceedsDespiteStaleBackup() throws {
        let (folder, image, output) = try makeFiles()
        defer { try? FileManager.default.removeItem(at: folder) }
        let staleBackup = folder.appendingPathComponent(".photo.jpg.c2pa_backup")
        try Data("stale".utf8).write(to: staleBackup)

        try C2PASigningService.replaceWithSignedOutput(output, at: image)
        #expect(try Data(contentsOf: image) == Data("signed".utf8))
        #expect(try Data(contentsOf: staleBackup) == Data("stale".utf8))
    }

    @Test("signingAlgorithm infers es384 and ps256 from real PEM certificates")
    func signingAlgorithmInfersFromPEMCertificates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2pa-alg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runOpenSSL(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = args
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        let p384Key = dir.appendingPathComponent("p384.key")
        let p384Cert = dir.appendingPathComponent("p384.pem")
        try runOpenSSL(["ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", p384Key.path])
        try runOpenSSL(["req", "-new", "-x509", "-key", p384Key.path, "-out", p384Cert.path, "-days", "1", "-subj", "/CN=P384"])
        #expect(C2PASigningService.signingAlgorithm(certificatePath: p384Cert.path) == "es384")

        let manifestData = try C2PASigningService.buildManifestJSON(
            title: "test.jpg", author: nil, actions: [],
            certificatePath: p384Cert.path, claimGenerator: "Aagedal Photo Agent/1.0"
        )
        let manifest = try #require(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        #expect(manifest["alg"] as? String == "es384")

        let rsaKey = dir.appendingPathComponent("rsa.key")
        let rsaCert = dir.appendingPathComponent("rsa.pem")
        try runOpenSSL(["genrsa", "-out", rsaKey.path, "2048"])
        try runOpenSSL(["req", "-new", "-x509", "-key", rsaKey.path, "-out", rsaCert.path, "-days", "1", "-subj", "/CN=RSA"])
        #expect(C2PASigningService.signingAlgorithm(certificatePath: rsaCert.path) == "ps256")
    }
}
