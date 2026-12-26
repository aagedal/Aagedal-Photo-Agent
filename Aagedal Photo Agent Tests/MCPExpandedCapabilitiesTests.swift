import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Aagedal_Photo_Agent

nonisolated private final class MCPTestStorageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _data: Data?
    var data: Data? {
        get { lock.withLock { _data } }
        set { lock.withLock { _data = newValue } }
    }
}

nonisolated private final class MCPTestFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

struct MCPExpandedCapabilitiesTests {

    // MARK: - Helpers

    private func makeStore() -> MCPAuthorizationStore {
        let storage = MCPTestStorageBox()
        return MCPAuthorizationStore(
            readConfigurationData: { storage.data },
            writeConfigurationData: { storage.data = $0 }
        )
    }

    private func makeTempDir() throws -> URL {
        // Use physical /private/tmp so strict no-follow directory walks (AutomationOperationPersistence,
        // MCPPlanningLibrary) do not encounter macOS's /var -> /private/var symlink.
        let dir = URL(fileURLWithPath: "/private/tmp/apa-mcp-expanded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSyntheticJPEG(to url: URL, width: Int = 160, height: Int = 120) throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw NSError(domain: "Test", code: 1) }
        ctx.setFillColor(red: 0.35, green: 0.45, blue: 0.55, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.80, green: 0.65, blue: 0.55, alpha: 1.0)
        ctx.fill(CGRect(x: 30, y: 20, width: 60, height: 60))
        guard let cgImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "Test", code: 3) }
    }

    private func structured(_ result: MCPJSONValue) throws -> [String: MCPJSONValue] {
        #expect(result.objectValue?["isError"] == .bool(false))
        return try #require(result.objectValue?["structuredContent"]?.objectValue)
    }

    private func errorCode(_ result: MCPJSONValue) throws -> String {
        #expect(result.objectValue?["isError"] == .bool(true))
        return try #require(result.objectValue?["structuredContent"]?.objectValue?["code"]?.stringValue)
    }

    // MARK: - Part 1 Fixes & Improvements

    @Test("list_folder_contents discovers authorized photos, sidecars, and subfolders safely")
    func listFolderContents() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("Day2", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let privateDir = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateDir, withIntermediateDirectories: true)

        let photo1 = root.appendingPathComponent("IMG_001.jpg")
        let photo2 = root.appendingPathComponent("IMG_002.dng")
        try writeSyntheticJPEG(to: photo1)
        try Data("raw-placeholder".utf8).write(to: photo2)
        try Data("<x:xmpmeta/>".utf8).write(to: root.appendingPathComponent("IMG_001.xmp"))
        try Data("{}".utf8).write(to: privateDir.appendingPathComponent("IMG_001.jpg.meta.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent(".IMG_001.jpg.voice-memo.json"))

        let auth = makeStore()
        try auth.addRoot(root)
        try auth.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: auth)

        let listed = try structured(tools.callTool(name: "list_folder_contents", arguments: [
            "path": .string(root.path),
        ]))
        #expect(listed["totalPhotoCount"] == .integer(2))
        #expect(listed["returnedPhotoCount"] == .integer(2))
        let photos = try #require(listed["photos"]?.arrayValue)
        let first = try #require(photos.first?.objectValue)
        #expect(first["name"] == .string("IMG_001.jpg"))
        #expect(first["isRAW"] == .bool(false))
        #expect(first["hasXMPSidecar"] == .bool(true))
        #expect(first["hasAppDraft"] == .bool(true))
        #expect(first["hasVoiceMemo"] == .bool(true))

        let subfolders = try #require(listed["subfolders"]?.arrayValue)
        #expect(subfolders.count == 1)
        #expect(subfolders[0].objectValue?["name"] == .string("Day2"))

        // Filter raw only
        let rawOnly = try structured(tools.callTool(name: "list_folder_contents", arguments: [
            "path": .string(root.path),
            "fileTypeFilter": .string("raw"),
        ]))
        #expect(rawOnly["totalPhotoCount"] == .integer(1))
        #expect(rawOnly["photos"]?.arrayValue?.first?.objectValue?["name"] == .string("IMG_002.dng"))
    }

    @Test("request_face_scan_review exact retry returns retained cancelled record without failing")
    func faceScanExactRetryAfterCancel() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSyntheticJPEG(to: root.appendingPathComponent("frame.jpg"))

        let auth = makeStore()
        try auth.addRoot(root)
        try auth.setEnabled(true)
        let reqStore = MCPFaceScanReviewRequestStore(storageDirectory: root.appendingPathComponent("face-reqs"))
        let tools = MCPFoundationTools(authorizationStore: auth, faceScanReviewRequests: reqStore)

        let cap = try structured(tools.callTool(name: "get_face_scan_review_capacity", arguments: [:]))
        let epoch = try #require(cap["requestEpoch"]?.stringValue)
        let id = UUID().uuidString.lowercased()
        let args: [String: MCPJSONValue] = [
            "requestID": .string(id),
            "requestEpoch": .string(epoch),
            "path": .string(root.path),
        ]
        let created = try structured(tools.callTool(name: "request_face_scan_review", arguments: args))
        #expect(created["status"] == .string("awaitingReview"))

        let cancelled = try structured(tools.callTool(name: "cancel_face_scan_review_request", arguments: [
            "requestID": .string(id),
            "requestEpoch": .string(epoch),
        ]))
        #expect(cancelled["status"] == .string("cancelled"))

        // Exact retry after cancellation must return the retained cancelled record instead of throwing!
        let retried = try structured(tools.callTool(name: "request_face_scan_review", arguments: args))
        #expect(retried["status"] == .string("cancelled"))

        let listed = try structured(tools.callTool(name: "list_face_scan_review_requests", arguments: [:]))
        #expect(listed["count"] == .integer(1))
    }

    // MARK: - Planning Tool Capabilities

    @Test("Planning MCP tools create, list, get, update, suggest, and delete missions with opt-in enforcement")
    func planningLifecycle() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let missionFile = root.appendingPathComponent("mission_plans.json")
        let teamDir = root.appendingPathComponent("teams", isDirectory: true)
        let photoDir = root.appendingPathComponent("shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
        try writeSyntheticJPEG(to: photoDir.appendingPathComponent("shot.jpg"))

        let auth = makeStore()
        try auth.addRoot(photoDir)
        try auth.setEnabled(true)

        let teams = MCPTeamLibrary(authorizationStore: auth, resolveDirectory: { teamDir }, resolveReviewDirectory: { teamDir })
        let planning = MCPPlanningLibrary(authorizationStore: auth, teamLibrary: teams, resolveStorageURL: { missionFile })
        let tools = MCPFoundationTools(authorizationStore: auth, teamLibrary: teams, planningLibrary: planning)

        // Mutations refused until allowsPlanningMutations opt-in is enabled
        let missionID = UUID().uuidString.lowercased()
        let createArgs: [String: MCPJSONValue] = [
            "missionID": .string(missionID),
            "title": .string("Cup Final"),
            "startDate": .string("2026-06-15T14:00:00Z"),
            "endDate": .string("2026-06-15T17:00:00Z"),
            "colorHex": .string("#2563EB"),
            "metadata": .object([
                "city": .string("Oslo"),
                "event": .string("Norwegian Cup Final"),
                "keywords": .array([.string("football"), .string("cup")]),
            ]),
            "prioritizedPeople": .array([
                .object(["name": .string("Ola Nordmann"), "role": .string("Captain")]),
            ]),
            "shootNotes": .string("Accreditation gate B"),
            "contacts": .array([
                .object(["name": .string("Press Chief"), "phone": .string("+47 12345678")]),
            ]),
        ]
        #expect(try errorCode(tools.callTool(name: "create_mission", arguments: createArgs)) == "planning_mutations_disabled")

        // Enable planning opt-in
        var cfg = try auth.load()
        cfg.allowsPlanningMutations = true
        try auth.save(cfg)

        let created = try structured(tools.callTool(name: "create_mission", arguments: createArgs))
        #expect(created["created"] == .bool(true))
        #expect(created["missionID"] == .string(missionID))
        let rev1 = try #require(created["revision"]?.stringValue)

        // Idempotent retry returns created == false
        let retried = try structured(tools.callTool(name: "create_mission", arguments: createArgs))
        #expect(retried["created"] == .bool(false))

        // List & Get
        let listed = try structured(tools.callTool(name: "list_missions", arguments: ["query": .string("cup")]))
        #expect(listed["count"] == .integer(1))
        let fetched = try structured(tools.callTool(name: "get_mission", arguments: ["missionID": .string(missionID)]))
        #expect(fetched["title"] == .string("Cup Final"))
        #expect(fetched["shootNotes"] == .string("Accreditation gate B"))

        // Suggest missions by capture date
        let suggested = try structured(tools.callTool(name: "suggest_missions_for_folder", arguments: [
            "captureDate": .string("2026-06-15"),
        ]))
        #expect(suggested["count"] == .integer(1))

        // Update with stale revision refused, then valid revision succeeds
        #expect(try errorCode(tools.callTool(name: "update_mission", arguments: [
            "missionID": .string(missionID),
            "expectedRevision": .string("sha256:stale"),
            "title": .string("Updated Final"),
        ])) == "stale_mission_revision")

        let updated = try structured(tools.callTool(name: "update_mission", arguments: [
            "missionID": .string(missionID),
            "expectedRevision": .string(rev1),
            "title": .string("Updated Final"),
        ]))
        #expect(updated["updated"] == .bool(true))
        let rev2 = try #require(updated["revision"]?.stringValue)
        #expect(rev2 != rev1)

        // Presets list works
        let presets = try structured(tools.callTool(name: "list_mission_presets", arguments: [:]))
        #expect((presets["count"]?.integerValue ?? 0) >= 3)

        // Delete requires matching revision
        let deleted = try structured(tools.callTool(name: "delete_mission", arguments: [
            "missionID": .string(missionID),
            "expectedRevision": .string(rev2),
        ]))
        #expect(deleted["deleted"] == .bool(true))
        let afterDelete = try structured(tools.callTool(name: "list_missions", arguments: [:]))
        #expect(afterDelete["count"] == .integer(0))
    }

    // MARK: - Auto Draft Capabilities

    @Test("preview_auto_draft solves adjustments read-only and review requests follow capacity/epoch flow")
    func autoDraftPreviewAndReview() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("portrait.jpg")
        try writeSyntheticJPEG(to: photo)

        let auth = makeStore()
        try auth.addRoot(root)
        try auth.setEnabled(true)
        let reviewStore = MCPAutoDraftReviewRequestStore(storageDirectory: root.appendingPathComponent("autodraft-reqs"))
        let opened = MCPTestFlagBox()
        let tools = MCPFoundationTools(
            authorizationStore: auth,
            autoDraftReviewRequests: reviewStore,
            nativeAutoDraftReviewInvocation: { _, _ in
                opened.value = true
                return try .init(status: .reviewRequired)
            }
        )

        let preview = try structured(tools.callTool(name: "preview_auto_draft", arguments: [
            "path": .string(photo.path),
            "mode": .string("fast"),
        ]))
        #expect(preview["previewOnly"] == .bool(true))
        #expect(preview["mutationAuthorized"] == .bool(false))
        #expect(preview["diagnostics"]?.objectValue?["mode"] == .string("fast"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("portrait.xmp").path))

        let cap = try structured(tools.callTool(name: "get_auto_draft_review_capacity", arguments: [:]))
        let epoch = try #require(cap["requestEpoch"]?.stringValue)
        let reqID = UUID().uuidString.lowercased()
        let created = try structured(tools.callTool(name: "request_auto_draft_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
            "paths": .array([.string(photo.path)]),
            "mode": .string("advanced"),
        ]))
        #expect(created["status"] == .string("awaitingReview"))
        #expect(created["photoCount"] == .integer(1))

        let handoff = try structured(tools.callTool(name: "open_auto_draft_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
        ]))
        #expect(opened.value)
        #expect(handoff["status"] == .string("reviewRequired"))

        let cancelled = try structured(tools.callTool(name: "cancel_auto_draft_review_request", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
        ]))
        #expect(cancelled["status"] == .string("cancelled"))
    }

    // MARK: - Ingest Capabilities

    @Test("inspect_ingest_source, plan_ingest, and ingest review requests work read-only and detect ledger duplicates")
    func ingestInspectPlanAndReview() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD_A", isDirectory: true)
        let dest = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let img1 = card.appendingPathComponent("DSC0001.jpg")
        let img2 = card.appendingPathComponent("DSC0002.jpg")
        try writeSyntheticJPEG(to: img1)
        try writeSyntheticJPEG(to: img2, width: 200, height: 150)
        try Data("RIFF".utf8).write(to: card.appendingPathComponent("DSC0001.WAV"))

        // Simulate DSC0001 already imported in destination ledger
        let existingCopy = dest.appendingPathComponent("2026-01-01/DSC0001.jpg")
        try FileManager.default.createDirectory(at: existingCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: img1, to: existingCopy)
        let ledgerEntry = try ImportLedger.entry(source: img1, destination: existingCopy, root: dest, captureDate: nil, finished: true)
        try ImportLedger.append([ledgerEntry], root: dest)

        let auth = makeStore()
        try auth.addRoot(root)
        try auth.setEnabled(true)
        let planning = MCPPlanningLibrary(authorizationStore: auth, resolveStorageURL: { root.appendingPathComponent("missions.json") })
        let reviewStore = MCPIngestReviewRequestStore(storageDirectory: root.appendingPathComponent("ingest-reqs"))
        let tools = MCPFoundationTools(
            authorizationStore: auth,
            planningLibrary: planning,
            ingestReviewRequests: reviewStore,
            nativeIngestReviewInvocation: { _, _ in try .init(status: .reviewRequired) }
        )

        let inspected = try structured(tools.callTool(name: "inspect_ingest_source", arguments: [
            "sourcePath": .string(card.path),
        ]))
        #expect(inspected["filteredImageCount"] == .integer(2))
        #expect(inspected["wavVoiceMemoCount"] == .integer(1))

        let planned = try structured(tools.callTool(name: "plan_ingest", arguments: [
            "sourcePath": .string(card.path),
            "destinationBasePath": .string(dest.path),
            "title": .string("Match Day"),
            "skipPreviouslyImported": .bool(true),
        ]))
        #expect(planned["preflightOnly"] == .bool(true))
        #expect(planned["previouslyImportedCount"] == .integer(1))
        #expect(planned["newImagesToCopy"] == .integer(1))
        #expect(planned["filesCopied"] == .integer(0))

        // Review request lifecycle
        let cap = try structured(tools.callTool(name: "get_ingest_review_capacity", arguments: [:]))
        let epoch = try #require(cap["requestEpoch"]?.stringValue)
        let reqID = UUID().uuidString.lowercased()
        let req = try structured(tools.callTool(name: "request_ingest_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
            "sourcePath": .string(card.path),
            "destinationBasePath": .string(dest.path),
            "title": .string("Match Day"),
        ]))
        #expect(req["status"] == .string("awaitingReview"))
        #expect(req["newImagesToCopy"] == .integer(1))

        let open = try structured(tools.callTool(name: "open_ingest_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
        ]))
        #expect(open["status"] == .string("reviewRequired"))
    }

    // MARK: - Export Capabilities

    @Test("get_export_settings, plan_export, and export review requests plan local image exports accurately")
    func exportSettingsPlanAndReview() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let outDir = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let photo = root.appendingPathComponent("sample.jpg")
        try writeSyntheticJPEG(to: photo, width: 320, height: 240)

        let auth = makeStore()
        try auth.addRoot(root)
        try auth.setEnabled(true)
        let reviewStore = MCPExportReviewRequestStore(storageDirectory: root.appendingPathComponent("export-reqs"))
        let tools = MCPFoundationTools(
            authorizationStore: auth,
            exportReviewRequests: reviewStore,
            nativeExportReviewInvocation: { _, _ in try .init(status: .reviewRequired) }
        )

        let settings = try structured(tools.callTool(name: "get_export_settings", arguments: [:]))
        #expect(settings["scope"] == .string("standard-and-advanced-local-image-export"))
        #expect((settings["supportedSDRFormats"]?.arrayValue?.count ?? 0) >= 5)

        let planned = try structured(tools.callTool(name: "plan_export", arguments: [
            "paths": .array([.string(photo.path)]),
            "destinationPath": .string(outDir.path),
            "sdrFormat": .string("jpeg"),
            "sdrQuality": .number(0.85),
            "sdrGamut": .string("displayP3"),
            "resolutionLimit": .string("pixels2048"),
        ]))
        #expect(planned["planOnly"] == .bool(true))
        #expect(planned["filesWritten"] == .integer(0))
        #expect(planned["photoCount"] == .integer(1))
        let item = try #require(planned["items"]?.arrayValue?.first?.objectValue)
        #expect(item["sourceWidth"] == .integer(320))
        #expect(item["plannedWidth"] == .integer(320)) // Never upscales!
        #expect(item["effectiveGamut"] == .string("displayP3"))
        #expect(item["plannedOutputPath"] == .string(outDir.standardizedFileURL.appendingPathComponent("sample.jpg").path))

        // Review request lifecycle
        let cap = try structured(tools.callTool(name: "get_export_review_capacity", arguments: [:]))
        let epoch = try #require(cap["requestEpoch"]?.stringValue)
        let reqID = UUID().uuidString.lowercased()
        let req = try structured(tools.callTool(name: "request_export_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
            "paths": .array([.string(photo.path)]),
            "destinationPath": .string(outDir.path),
            "sdrFormat": .string("png"),
        ]))
        #expect(req["status"] == .string("awaitingReview"))
        #expect(req["photoCount"] == .integer(1))

        let open = try structured(tools.callTool(name: "open_export_review", arguments: [
            "requestID": .string(reqID),
            "requestEpoch": .string(epoch),
        ]))
        #expect(open["status"] == .string("reviewRequired"))
    }

    @Test("Output directory authorization rejects symlinked subdirectories and HDR Gain Map uses canonical folder name")
    func outputDirectorySymlinkRejectedAndHDRGainMapFolderMatchesApp() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outside) }

        let authStore = makeStore()
        try authStore.addRoot(root)
        try authStore.setEnabled(true)

        let escapedSubdir = root.appendingPathComponent("Edited_JPEG")
        try FileManager.default.createSymbolicLink(at: escapedSubdir, withDestinationURL: outside)

        #expect(throws: MCPAuthorizationError.aliasOrSymbolicLink) {
            _ = try authStore.authorizeOutputDirectoryPath(escapedSubdir.path)
        }
        let nestedUnderSymlink = escapedSubdir.appendingPathComponent("Nested")
        #expect(throws: MCPAuthorizationError.aliasOrSymbolicLink) {
            _ = try authStore.authorizeOutputDirectoryPath(nestedUnderSymlink.path)
        }
        let safeNewDir = root.appendingPathComponent("Edited_PNG/Sub")
        let authorized = try authStore.authorizeOutputDirectoryPath(safeNewDir.path)
        #expect(authorized.standardizedFileURL.path == safeNewDir.standardizedFileURL.path)

        let settings = try MCPExportPlanning.EffectiveSettings.resolved(
            arguments: [
                "locationMode": .string("formatSubfolder"),
                "hdrFormat": .string(ExportFormatHDR.jpegGainMap.rawValue),
            ],
            authorizationStore: authStore
        )

        let samplePhoto = root.appendingPathComponent("hdr.jpg")
        let hdrFolder = MCPExportPlanning.resolveOutputFolder(
            sourceURL: samplePhoto,
            isHDR: true,
            settings: settings,
            sdrFormat: .jpeg,
            hdrFormat: .jpegGainMap
        )
        #expect(hdrFolder.lastPathComponent == "Edited_JPEG_HDR_Gain_Map")
    }

    @Test("create_mission detects conflicts across all supported metadata fields")
    func createMissionIdempotencyChecksExtendedMetadataFields() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let missionFile = root.appendingPathComponent("mission_plans.json")
        let teamDir = root.appendingPathComponent("teams", isDirectory: true)
        let photoDir = root.appendingPathComponent("shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)

        let auth = makeStore()
        try auth.addRoot(photoDir)
        try auth.setEnabled(true)
        var cfg = try auth.load()
        cfg.allowsPlanningMutations = true
        try auth.save(cfg)

        let teams = MCPTeamLibrary(authorizationStore: auth, resolveDirectory: { teamDir }, resolveReviewDirectory: { teamDir })
        let planning = MCPPlanningLibrary(authorizationStore: auth, teamLibrary: teams, resolveStorageURL: { missionFile })
        let tools = MCPFoundationTools(authorizationStore: auth, teamLibrary: teams, planningLibrary: planning)

        let missionID = UUID().uuidString.lowercased()
        let baseArgs: [String: MCPJSONValue] = [
            "missionID": .string(missionID),
            "title": .string("Press Briefing"),
            "startDate": .string("2026-12-26T10:00:00Z"),
            "endDate": .string("2026-12-26T12:00:00Z"),
            "metadata": .object([
                "credit": .string("Agency A"),
                "countryCode": .string("NOR"),
            ]),
        ]
        let created = try structured(tools.callTool(name: "create_mission", arguments: baseArgs))
        #expect(created["created"] == .bool(true))

        var conflictingArgs = baseArgs
        conflictingArgs["metadata"] = .object([
            "credit": .string("Agency B"),
            "countryCode": .string("NOR"),
        ])
        let code = try errorCode(tools.callTool(name: "create_mission", arguments: conflictingArgs))
        #expect(code == "mission_already_exists")
    }

    @Test("MCPIngestPreflight detects bidirectional and case-insensitive path overlap")
    func ingestPathsOverlapBidirectionalAndCaseInsensitive() {
        let library = URL(fileURLWithPath: "/tmp/Library")
        let sub = URL(fileURLWithPath: "/tmp/library/2026-06-15")
        let sibling = URL(fileURLWithPath: "/tmp/Library2")

        #expect(MCPIngestPreflight.Options.pathsOverlap(source: library, destination: sub))
        #expect(MCPIngestPreflight.Options.pathsOverlap(source: sub, destination: library))
        #expect(MCPIngestPreflight.Options.pathsOverlap(source: library, destination: URL(fileURLWithPath: "/tmp/LIBRARY")))
        #expect(!MCPIngestPreflight.Options.pathsOverlap(source: library, destination: sibling))
    }

    @Test("MCPIngestPreflight rejects traversal and absolute ledger destination paths")
    func ingestLedgerPathSafety() {
        #expect(MCPIngestPreflight.isSafeRelativeLedgerPath("2026-06-15/IMG_0001.JPG"))
        #expect(MCPIngestPreflight.isSafeRelativeLedgerPath("IMG_0001.JPG"))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath(""))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath("/etc/passwd"))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath("../outside.jpg"))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath("2026/../../outside.jpg"))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath("2026\\file.jpg"))
        #expect(!MCPIngestPreflight.isSafeRelativeLedgerPath("a//b.jpg"))
    }
}

private extension MCPJSONValue {
    var integerValue: Int64? {
        guard case .integer(let v) = self else { return nil }
        return v
    }
}
