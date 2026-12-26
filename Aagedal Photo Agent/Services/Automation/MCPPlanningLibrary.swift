import CryptoKit
import Darwin
import Foundation
import ImageIO

/// Validated local MCP access to Photo Agent's Planning tool (`PlannedMission`,
/// `QuickMissionPreset`, `FolderMissionContext`, and `MissionSuggestionMatcher`).
///
/// Reads require `Enable local automation`. Creating, updating, and deleting missions
/// additionally require the separate `Allow mission planning creation and updates`
/// toggle in Photo Agent Settings (mirroring `MCPTeamLibrary`).
nonisolated struct MCPPlanningLibrary: Sendable {
    static let didChangeNotification = "com.aagedal.photo-agent.mission-plans-changed"

    enum Failure: String, LocalizedError, Sendable {
        case planningMutationsDisabled = "planning_mutations_disabled"
        case invalidArguments = "invalid_arguments"
        case missionAlreadyExists = "mission_already_exists"
        case missionNotFound = "mission_not_found"
        case presetNotFound = "mission_preset_not_found"
        case teamNotFound = "mission_team_not_found"
        case staleRevision = "stale_mission_revision"
        case storageUnavailable = "mission_storage_unavailable"

        var errorDescription: String? {
            switch self {
            case .planningMutationsDisabled:
                "Enable local automation and Allow mission planning creation and updates in Photo Agent Settings."
            case .invalidArguments:
                "Supply valid mission identifiers, ISO-8601 dates, #RRGGBB colors, editorial metadata, people, or contacts."
            case .missionAlreadyExists:
                "This missionID already exists with different content. Use update_mission to modify it, or a new UUID to create another mission."
            case .missionNotFound:
                "No planned mission with that missionID exists. Call list_missions to inspect available missions."
            case .presetNotFound:
                "No quick mission preset with that presetID exists. Call list_mission_presets to inspect available presets."
            case .teamNotFound:
                "A teamID referenced by matchConfiguration was not found in the Teams library. Call list_teams first."
            case .staleRevision:
                "This mission changed since you read it. Call get_mission to fetch the latest revision before retrying."
            case .storageUnavailable:
                "The Planning mission store is unavailable or unreadable."
            }
        }
    }

    private struct LibraryDocument: Codable {
        var schemaVersion: Int
        var missions: [PlannedMission]
        var quickPresets: [QuickMissionPreset]?
    }

    let authorizationStore: MCPAuthorizationStore
    let teamLibrary: MCPTeamLibrary
    var resolveStorageURL: @Sendable () throws -> URL = Self.defaultStorageURL

    init(
        authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore(),
        teamLibrary: MCPTeamLibrary? = nil,
        resolveStorageURL: @escaping @Sendable () throws -> URL = Self.defaultStorageURL
    ) {
        self.authorizationStore = authorizationStore
        self.teamLibrary = teamLibrary ?? MCPTeamLibrary(authorizationStore: authorizationStore)
        self.resolveStorageURL = resolveStorageURL
    }

    static func defaultStorageURL() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.storageUnavailable
        }
        return base
            .appendingPathComponent("AagedalPhotoAgent", isDirectory: true)
            .appendingPathComponent("mission_plans.json")
    }

    // MARK: - Tool Schemas

    private static var hexColorSchema: MCPJSONValue {
        .object([
            "type": .string("string"),
            "pattern": .string("^#[0-9A-Fa-f]{6}$"),
            "description": .string("Hex color such as #2563EB (defaults to #2563EB)."),
        ])
    }

    private static var missionMetadataSchema: MCPJSONValue {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "description": .string("Pre-programmed IPTC metadata suggested at ingest. Never includes per-image personShown or private shoot notes."),
            "properties": .object([
                "title": .object(["type": .string("string"), "maxLength": .integer(1024)]),
                "description": .object(["type": .string("string"), "maxLength": .integer(8192)]),
                "keywords": .object(["type": .string("array"), "maxItems": .integer(128), "items": .object(["type": .string("string"), "maxLength": .integer(256)])]),
                "city": .object(["type": .string("string"), "maxLength": .integer(256)]),
                "sublocation": .object(["type": .string("string"), "maxLength": .integer(256)]),
                "provinceState": .object(["type": .string("string"), "maxLength": .integer(256)]),
                "country": .object(["type": .string("string"), "maxLength": .integer(256)]),
                "countryCode": .object(["type": .string("string"), "maxLength": .integer(16)]),
                "event": .object(["type": .string("string"), "maxLength": .integer(512)]),
                "jobId": .object(["type": .string("string"), "maxLength": .integer(256)]),
                "credit": .object(["type": .string("string"), "maxLength": .integer(512)]),
                "copyright": .object(["type": .string("string"), "maxLength": .integer(512)]),
                "creator": .object(["type": .string("string"), "maxLength": .integer(512)]),
                "instructions": .object(["type": .string("string"), "maxLength": .integer(4096)]),
                "source": .object(["type": .string("string"), "maxLength": .integer(512)]),
                "latitude": .object(["type": .string("number"), "minimum": .integer(-90), "maximum": .integer(90)]),
                "longitude": .object(["type": .string("number"), "minimum": .integer(-180), "maximum": .integer(180)]),
            ]),
        ])
    }

    private static var prioritizedPeopleSchema: MCPJSONValue {
        .object([
            "type": .string("array"),
            "maxItems": .integer(500),
            "description": .string("People expected on this shoot for Person Shown autocomplete and face naming."),
            "items": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "required": .array([.string("name")]),
                "properties": .object([
                    "name": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(256)]),
                    "role": .object(["type": .string("string"), "maxLength": .integer(256)]),
                    "category": .object(["type": .string("string"), "maxLength": .integer(256)]),
                ]),
            ]),
        ])
    }

    private static var contactsSchema: MCPJSONValue {
        .object([
            "type": .string("array"),
            "maxItems": .integer(32),
            "description": .string("Private assignment contact details. Stored only in Planning and folder mission context, never written to IPTC/XMP."),
            "items": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "name": .object(["type": .string("string"), "maxLength": .integer(256)]),
                    "role": .object(["type": .string("string"), "maxLength": .integer(256)]),
                    "phone": .object(["type": .string("string"), "maxLength": .integer(128)]),
                    "email": .object(["type": .string("string"), "maxLength": .integer(256)]),
                ]),
            ]),
        ])
    }

    private static var matchConfigurationSchema: MCPJSONValue {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("mode")]),
            "properties": .object([
                "mode": .object(["type": .string("string"), "enum": .array([.string("team"), .string("event")])]),
                "homeTeamID": .object(["type": .string("string"), "format": .string("uuid")]),
                "awayTeamID": .object(["type": .string("string"), "format": .string("uuid")]),
            ]),
        ])
    }

    static var listProperties: [String: MCPJSONValue] {
        [
            "fromDate": .object(["type": .string("string"), "description": .string("Optional ISO-8601 lower bound; includes missions ending on or after this instant.")]),
            "toDate": .object(["type": .string("string"), "description": .string("Optional ISO-8601 upper bound; includes missions starting on or before this instant.")]),
            "query": .object(["type": .string("string"), "maxLength": .integer(256), "description": .string("Optional case-insensitive substring match against title, event, city, or shoot notes.")]),
            "ingestedOnly": .object(["type": .string("boolean")]),
            "uningestedOnly": .object(["type": .string("boolean")]),
        ]
    }

    static var getProperties: [String: MCPJSONValue] {
        ["missionID": .object(["type": .string("string"), "format": .string("uuid")])]
    }

    static var suggestProperties: [String: MCPJSONValue] {
        [
            "path": .object(["type": .string("string"), "description": .string("Optional authorized folder path whose immediate photos supply capture dates/timestamps.")]),
            "captureDate": .object(["type": .string("string"), "description": .string("Optional YYYY-MM-DD capture date string when matching without scanning a folder.")]),
            "captureTimes": .object(["type": .string("array"), "maxItems": .integer(64), "items": .object(["type": .string("string")]), "description": .string("Optional ISO-8601 capture timestamps.")]),
            "nearbyDayTolerance": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(30)]),
            "limit": .object(["type": .string("integer"), "minimum": .integer(1), "maximum": .integer(25)]),
        ]
    }

    static var folderContextProperties: [String: MCPJSONValue] {
        ["path": .object(["type": .string("string"), "description": .string("Absolute canonical path to an explicitly authorized photo folder.")])]
    }

    static var createProperties: [String: MCPJSONValue] {
        [
            "missionID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("Client-generated UUID; reuse the same ID and content for idempotent retries.")]),
            "title": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(256)]),
            "presetID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("Optional Quick Mission Preset UUID from list_mission_presets to seed defaults.")]),
            "startDate": .object(["type": .string("string"), "description": .string("ISO-8601 start timestamp (e.g. 2026-06-15T14:00:00Z).")]),
            "endDate": .object(["type": .string("string"), "description": .string("Optional ISO-8601 end timestamp (defaults to startDate + preset duration or 2 hours).")]),
            "colorHex": hexColorSchema,
            "metadata": missionMetadataSchema,
            "includeGPS": .object(["type": .string("boolean")]),
            "prioritizedPeople": prioritizedPeopleSchema,
            "matchConfiguration": matchConfigurationSchema,
            "shootNotes": .object(["type": .string("string"), "maxLength": .integer(16_384)]),
            "contacts": contactsSchema,
        ]
    }

    static var updateProperties: [String: MCPJSONValue] {
        [
            "missionID": .object(["type": .string("string"), "format": .string("uuid")]),
            "expectedRevision": .object(["type": .string("string"), "description": .string("Optional sha256 revision from list_missions or get_mission to prevent clobbering concurrent edits.")]),
            "title": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(256)]),
            "startDate": .object(["type": .string("string")]),
            "endDate": .object(["type": .string("string")]),
            "colorHex": hexColorSchema,
            "metadata": missionMetadataSchema,
            "includeGPS": .object(["type": .string("boolean")]),
            "prioritizedPeople": prioritizedPeopleSchema,
            "matchConfiguration": .object([
                "oneOf": .array([matchConfigurationSchema, .object(["type": .string("null")])]),
                "description": .string("Updated sports/event match setup, or null to clear."),
            ]),
            "shootNotes": .object(["type": .string("string"), "maxLength": .integer(16_384)]),
            "contacts": contactsSchema,
        ]
    }

    static var deleteProperties: [String: MCPJSONValue] {
        [
            "missionID": .object(["type": .string("string"), "format": .string("uuid")]),
            "expectedRevision": .object(["type": .string("string"), "description": .string("Required sha256 revision from get_mission or list_missions.")]),
        ]
    }

    // MARK: - Read Operations

    func listMissions(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(Self.listProperties.keys)) else {
            throw Failure.invalidArguments
        }

        let fromDate = try arguments["fromDate"].map(Self.parseISO8601Date)
        let toDate = try arguments["toDate"].map(Self.parseISO8601Date)
        if let fromDate, let toDate, fromDate > toDate { throw Failure.invalidArguments }

        let query: String?
        if let rawQuery = arguments["query"] {
            guard let string = rawQuery.stringValue, string.count <= 256 else { throw Failure.invalidArguments }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            query = trimmed.isEmpty ? nil : trimmed
        } else {
            query = nil
        }

        let ingestedOnly = try Self.parseOptionalBool(arguments["ingestedOnly"]) ?? false
        let uningestedOnly = try Self.parseOptionalBool(arguments["uningestedOnly"]) ?? false
        guard !(ingestedOnly && uningestedOnly) else { throw Failure.invalidArguments }

        let doc = try readDocument()
        let filtered = doc.missions.filter { mission in
            if let fromDate, mission.endDate < fromDate { return false }
            if let toDate, mission.startDate > toDate { return false }
            if ingestedOnly && !mission.isIngested { return false }
            if uningestedOnly && mission.isIngested { return false }
            if let query {
                let haystack = [
                    mission.title,
                    mission.displayTitle,
                    mission.metadata.title ?? "",
                    mission.metadata.event ?? "",
                    mission.metadata.city ?? "",
                    mission.metadata.sublocation ?? "",
                    mission.shootNotes,
                ].joined(separator: " ").lowercased()
                if !haystack.contains(query) { return false }
            }
            return true
        }.sorted { $0.startDate < $1.startDate }

        return [
            "missions": .array(try filtered.map(Self.missionSummaryJSON)),
            "count": .integer(Int64(filtered.count)),
            "totalMissionCount": .integer(Int64(doc.missions.count)),
            "planningMutationsEnabled": .bool(configuration.isEnabled && configuration.allowsPlanningMutations == true),
            "storage": .string("local"),
        ]
    }

    func getMission(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys) == ["missionID"],
              let idString = arguments["missionID"]?.stringValue,
              let id = UUID(uuidString: idString) else {
            throw Failure.invalidArguments
        }
        let doc = try readDocument()
        guard let mission = doc.missions.first(where: { $0.id == id }) else {
            throw Failure.missionNotFound
        }
        return try Self.missionDetailJSON(mission)
    }

    func listPresets(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard arguments.isEmpty else { throw Failure.invalidArguments }
        let doc = try readDocument()
        let presets = doc.quickPresets ?? QuickMissionPreset.defaults
        return [
            "presets": .array(presets.map { preset in
                var obj: [String: MCPJSONValue] = [
                    "presetID": .string(preset.id.uuidString.lowercased()),
                    "title": .string(preset.title),
                    "colorHex": .string(preset.colorHex),
                    "durationMinutes": .integer(Int64(preset.clampedDurationMinutes)),
                    "keywords": .array(preset.keywords.map(MCPJSONValue.string)),
                    "shootNotes": .string(preset.shootNotes),
                ]
                if let matchMode = preset.matchMode { obj["matchMode"] = .string(matchMode.rawValue) }
                if let event = preset.defaultEvent { obj["defaultEvent"] = .string(event) }
                if let city = preset.defaultCity { obj["defaultCity"] = .string(city) }
                if let sublocation = preset.defaultSublocation { obj["defaultSublocation"] = .string(sublocation) }
                return .object(obj)
            }),
            "count": .integer(Int64(presets.count)),
        ]
    }

    func suggestMissions(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(Self.suggestProperties.keys)) else {
            throw Failure.invalidArguments
        }

        let tolerance: Int
        if let raw = arguments["nearbyDayTolerance"] {
            guard case .integer(let v) = raw, (0...30).contains(v) else { throw Failure.invalidArguments }
            tolerance = Int(v)
        } else {
            tolerance = 2
        }

        let limit: Int
        if let raw = arguments["limit"] {
            guard case .integer(let v) = raw, (1...25).contains(v) else { throw Failure.invalidArguments }
            limit = Int(v)
        } else {
            limit = 5
        }

        var captureDateString: String?
        if let rawDate = arguments["captureDate"] {
            guard let string = rawDate.stringValue, string.count == 10 else { throw Failure.invalidArguments }
            captureDateString = string
        }

        var captureTimes: [Date] = []
        if let rawTimes = arguments["captureTimes"] {
            guard case .array(let items) = rawTimes, items.count <= 64 else { throw Failure.invalidArguments }
            captureTimes = try items.map(Self.parseISO8601Date)
        }

        var scannedPhotoCount: Int? = nil
        var canonicalPath: String? = nil
        if let rawPath = arguments["path"] {
            guard let path = rawPath.stringValue else { throw Failure.invalidArguments }
            let target = try authorizationStore.authorizeExistingPath(path)
            guard target.isDirectory else { throw Failure.invalidArguments }
            canonicalPath = target.url.path
            let (dates, count) = try Self.sampleCaptureDates(in: target, authorizationStore: authorizationStore)
            scannedPhotoCount = count
            captureTimes.append(contentsOf: dates)
        }

        guard canonicalPath != nil || captureDateString != nil || !captureTimes.isEmpty else {
            throw Failure.invalidArguments
        }

        let doc = try readDocument()
        let suggestions = MissionSuggestionMatcher.suggestions(
            forCaptureDateString: captureDateString,
            captureTimes: captureTimes,
            missions: doc.missions,
            nearbyDayTolerance: tolerance,
            limit: limit
        )

        var result: [String: MCPJSONValue] = [
            "suggestions": .array(try suggestions.map { item in
                .object([
                    "mission": try Self.missionSummaryJSON(item.mission),
                    "reason": .string(item.reason.badgeText),
                    "score": .integer(Int64(item.score)),
                ])
            }),
            "count": .integer(Int64(suggestions.count)),
            "evaluatedMissionCount": .integer(Int64(doc.missions.count)),
        ]
        if let canonicalPath { result["canonicalPath"] = .string(canonicalPath) }
        if let scannedPhotoCount { result["scannedPhotoCount"] = .integer(Int64(scannedPhotoCount)) }
        if let minTime = captureTimes.min() { result["earliestCaptureTime"] = .string(minTime.ISO8601Format()) }
        if let maxTime = captureTimes.max() { result["latestCaptureTime"] = .string(maxTime.ISO8601Format()) }
        return result
    }

    func getFolderMissionContext(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys) == ["path"], let path = arguments["path"]?.stringValue else {
            throw Failure.invalidArguments
        }
        let target = try authorizationStore.authorizeExistingPath(path)
        guard target.isDirectory,
              let root = configuration.roots.first(where: { $0.id == target.rootID }) else {
            throw Failure.invalidArguments
        }
        let reservation = try MCPProcessReservation.acquireFolder(target.url)
        defer { reservation.release() }
        let descriptors = try MCPAutomationFacade.openAuthorizedDirectoryChain(root: root, target: target)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let folderFD = descriptors.last!
        let metaFD = Darwin.openat(folderFD, ".photo_metadata", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard metaFD >= 0 else {
            if errno == ENOENT {
                return [
                    "canonicalPath": .string(target.url.path),
                    "rootID": .string(target.rootID.uuidString.lowercased()),
                    "linked": .bool(false),
                    "context": .null,
                ]
            }
            throw Failure.storageUnavailable
        }
        defer { _ = Darwin.close(metaFD) }
        let fileFD = Darwin.openat(metaFD, "mission_context.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ENOENT {
                return [
                    "canonicalPath": .string(target.url.path),
                    "rootID": .string(target.rootID.uuidString.lowercased()),
                    "linked": .bool(false),
                    "context": .null,
                ]
            }
            throw Failure.storageUnavailable
        }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fileFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= 2_097_152,
              let bytes = try handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152 else {
            throw Failure.storageUnavailable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let context = try? decoder.decode(FolderMissionContext.self, from: bytes) else {
            throw Failure.storageUnavailable
        }
        try MCPAutomationFacade.validateAuthorizedDirectoryChain(root: root, target: target, descriptors: descriptors)
        guard try authorizationStore.load() == configuration else { throw MCPAuthorizationError.rootChanged }

        var ctxObj: [String: MCPJSONValue] = [
            "missionID": .string(context.missionID.uuidString.lowercased()),
            "missionTitle": .string(context.missionTitle),
            "prioritizedPeople": .array(context.prioritizedPeople.map(Self.personJSON)),
            "shootNotes": .string(context.shootNotes),
            "contacts": .array(context.effectiveContacts.map(Self.contactJSON)),
            "linkedAt": .string(context.linkedAt.ISO8601Format()),
            "updatedAt": .string(context.effectiveUpdatedAt.ISO8601Format()),
        ]
        if let start = context.scheduledStart { ctxObj["scheduledStart"] = .string(start.ISO8601Format()) }
        if let end = context.scheduledEnd { ctxObj["scheduledEnd"] = .string(end.ISO8601Format()) }
        return [
            "canonicalPath": .string(target.url.path),
            "rootID": .string(target.rootID.uuidString.lowercased()),
            "linked": .bool(true),
            "context": .object(ctxObj),
            "privacyNote": .string("shootNotes and contacts are private assignment metadata and are never written to IPTC/XMP."),
        ]
    }

    // MARK: - Write Operations

    func createMission(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsPlanningMutations == true else {
            throw Failure.planningMutationsDisabled
        }
        guard Set(arguments.keys).isSubset(of: Set(Self.createProperties.keys)),
              let idString = arguments["missionID"]?.stringValue,
              let missionID = UUID(uuidString: idString),
              let startValue = arguments["startDate"] else {
            throw Failure.invalidArguments
        }
        let startDate = try Self.parseISO8601Date(startValue)
        let explicitEndDate = try arguments["endDate"].map(Self.parseISO8601Date)
        let presetID: UUID?
        if let rawPreset = arguments["presetID"] {
            guard let string = rawPreset.stringValue, let uuid = UUID(uuidString: string) else {
                throw Failure.invalidArguments
            }
            presetID = uuid
        } else {
            presetID = nil
        }

        let explicitTitle = try arguments["title"].map(Self.parseShortText)
        let explicitColor = try arguments["colorHex"].map(Self.parseHexColor)
        let explicitIncludeGPS = try Self.parseOptionalBool(arguments["includeGPS"])
        let explicitPeople = try arguments["prioritizedPeople"].map(Self.parsePeople)
        let explicitContacts = try arguments["contacts"].map(Self.parseContacts)
        let explicitNotes = try arguments["shootNotes"].map(Self.parseNotes)
        let explicitMatch = try arguments["matchConfiguration"].map { try parseMatchConfiguration($0) }

        if explicitTitle == nil && presetID == nil { throw Failure.invalidArguments }

        return try mutateDocument(configuration: configuration) { doc in
            let presets = doc.quickPresets ?? QuickMissionPreset.defaults
            let preset: QuickMissionPreset?
            if let presetID {
                guard let found = presets.first(where: { $0.id == presetID }) else {
                    throw Failure.presetNotFound
                }
                preset = found
            } else {
                preset = nil
            }

            let resolvedEndDate: Date
            if let explicitEndDate {
                guard explicitEndDate > startDate else { throw Failure.invalidArguments }
                resolvedEndDate = explicitEndDate
            } else if let preset {
                resolvedEndDate = startDate.addingTimeInterval(TimeInterval(preset.clampedDurationMinutes * 60))
            } else {
                resolvedEndDate = startDate.addingTimeInterval(TimeInterval(PlannedMission.defaultDurationMinutes * 60))
            }

            var baseMetadata = IPTCMetadata()
            if let preset {
                baseMetadata.keywords = preset.keywords
                baseMetadata.event = preset.defaultEvent
                baseMetadata.city = preset.defaultCity
                baseMetadata.sublocation = preset.defaultSublocation
            }
            if let rawMetadata = arguments["metadata"] {
                try Self.applyMetadataPatch(rawMetadata, to: &baseMetadata)
            }

            let resolvedTitle = explicitTitle ?? preset?.title ?? "New Mission"
            if (baseMetadata.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                baseMetadata.title = resolvedTitle
            }

            let resolvedMatch = explicitMatch ?? preset?.matchMode.map { MissionMatchConfiguration(mode: $0) }
            let now = Date()
            let candidate = PlannedMission(
                id: missionID,
                title: resolvedTitle,
                startDate: startDate,
                endDate: resolvedEndDate,
                colorHex: explicitColor ?? preset?.colorHex ?? MissionColorPreset.blue.rawValue,
                metadata: baseMetadata,
                includeGPS: explicitIncludeGPS ?? false,
                prioritizedPeople: explicitPeople ?? [],
                matchConfiguration: resolvedMatch,
                shootNotes: explicitNotes ?? preset?.shootNotes ?? "",
                contacts: explicitContacts ?? [],
                linkedFolderPaths: [],
                createdAt: now,
                updatedAt: now
            )

            if let existing = doc.missions.first(where: { $0.id == missionID }) {
                guard Self.sameMissionContent(existing, candidate) else {
                    throw Failure.missionAlreadyExists
                }
                var detail = try Self.missionDetailJSON(existing)
                detail["created"] = .bool(false)
                return (detail, false)
            }

            doc.missions.append(candidate)
            doc.missions.sort { $0.startDate < $1.startDate }
            var detail = try Self.missionDetailJSON(candidate)
            detail["created"] = .bool(true)
            return (detail, true)
        }
    }

    func updateMission(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsPlanningMutations == true else {
            throw Failure.planningMutationsDisabled
        }
        guard Set(arguments.keys).isSubset(of: Set(Self.updateProperties.keys)),
              let idString = arguments["missionID"]?.stringValue,
              let missionID = UUID(uuidString: idString) else {
            throw Failure.invalidArguments
        }

        let expectedRevision: String?
        if let rawRev = arguments["expectedRevision"] {
            guard let rev = rawRev.stringValue, !rev.isEmpty else { throw Failure.invalidArguments }
            expectedRevision = rev
        } else {
            expectedRevision = nil
        }

        let mutableKeys = Set(arguments.keys).subtracting(["missionID", "expectedRevision"])
        guard !mutableKeys.isEmpty else { throw Failure.invalidArguments }

        let newTitle = try arguments["title"].map(Self.parseShortText)
        let newStart = try arguments["startDate"].map(Self.parseISO8601Date)
        let newEnd = try arguments["endDate"].map(Self.parseISO8601Date)
        let newColor = try arguments["colorHex"].map(Self.parseHexColor)
        let newIncludeGPS = try Self.parseOptionalBool(arguments["includeGPS"])
        let newPeople = try arguments["prioritizedPeople"].map(Self.parsePeople)
        let newNotes = try arguments["shootNotes"].map(Self.parseNotes)
        let newContacts = try arguments["contacts"].map(Self.parseContacts)
        let matchPatch: OptionalMatchPatch
        if let rawMatch = arguments["matchConfiguration"] {
            if case .null = rawMatch {
                matchPatch = .clear
            } else {
                matchPatch = .set(try parseMatchConfiguration(rawMatch))
            }
        } else {
            matchPatch = .unchanged
        }

        return try mutateDocument(configuration: configuration) { doc in
            guard let index = doc.missions.firstIndex(where: { $0.id == missionID }) else {
                throw Failure.missionNotFound
            }
            var mission = doc.missions[index]
            let currentRevision = try Self.missionRevision(for: mission)
            if let expectedRevision, expectedRevision != currentRevision {
                throw Failure.staleRevision
            }
            if let newTitle { mission.updateTitle(newTitle) }
            let resolvedStart = newStart ?? mission.startDate
            let resolvedEnd = newEnd ?? mission.endDate
            guard resolvedEnd > resolvedStart else { throw Failure.invalidArguments }
            mission.startDate = resolvedStart
            mission.endDate = resolvedEnd
            if let newColor { mission.colorHex = newColor }
            if let rawMetadata = arguments["metadata"] {
                try Self.applyMetadataPatch(rawMetadata, to: &mission.metadata)
            }
            if let newIncludeGPS { mission.includeGPS = newIncludeGPS }
            if let newPeople { mission.prioritizedPeople = newPeople }
            if let newNotes { mission.shootNotes = newNotes }
            if let newContacts { mission.contacts = newContacts }
            switch matchPatch {
            case .unchanged: break
            case .clear: mission.matchConfiguration = nil
            case .set(let config): mission.matchConfiguration = config
            }
            mission.updatedAt = Date()
            doc.missions[index] = mission
            doc.missions.sort { $0.startDate < $1.startDate }
            var detail = try Self.missionDetailJSON(mission)
            detail["updated"] = .bool(true)
            return (detail, true)
        }
    }

    func deleteMission(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsPlanningMutations == true else {
            throw Failure.planningMutationsDisabled
        }
        guard Set(arguments.keys) == ["missionID", "expectedRevision"],
              let idString = arguments["missionID"]?.stringValue,
              let missionID = UUID(uuidString: idString),
              let expectedRevision = arguments["expectedRevision"]?.stringValue,
              !expectedRevision.isEmpty else {
            throw Failure.invalidArguments
        }
        return try mutateDocument(configuration: configuration) { doc in
            guard let index = doc.missions.firstIndex(where: { $0.id == missionID }) else {
                throw Failure.missionNotFound
            }
            let currentRevision = try Self.missionRevision(for: doc.missions[index])
            guard currentRevision == expectedRevision else { throw Failure.staleRevision }
            let removed = doc.missions.remove(at: index)
            return ([
                "missionID": .string(removed.id.uuidString.lowercased()),
                "title": .string(removed.displayTitle),
                "deleted": .bool(true),
            ], true)
        }
    }

    private enum OptionalMatchPatch {
        case unchanged
        case clear
        case set(MissionMatchConfiguration)
    }

    // MARK: - Persistence

    private func readDocument() throws -> LibraryDocument {
        let fileURL = try resolveStorageURL()
        let directory = fileURL.deletingLastPathComponent()
        let descriptors: [Int32]
        do {
            descriptors = try MCPTeamLibrary.openNoFollowDirectoryChain(directory, createIfMissing: false)
        } catch MCPTeamLibrary.Failure.teamNotFound {
            return LibraryDocument(schemaVersion: 1, missions: [], quickPresets: nil)
        } catch {
            throw Failure.storageUnavailable
        }
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = fileURL.lastPathComponent
        let fileFD = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ENOENT {
                return LibraryDocument(schemaVersion: 1, missions: [], quickPresets: nil)
            }
            throw Failure.storageUnavailable
        }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fileFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= 16_777_216,
              let bytes = try handle.read(upToCount: 16_777_217), bytes.count <= 16_777_216 else {
            throw Failure.storageUnavailable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(LibraryDocument.self, from: bytes) else {
            throw Failure.storageUnavailable
        }
        try? MCPTeamLibrary.validateDirectoryChain(directory, descriptors: descriptors)
        return doc
    }

    private func mutateDocument<T>(
        configuration: MCPAuthorizationConfiguration,
        _ body: (inout LibraryDocument) throws -> (T, Bool)
    ) throws -> T {
        let fileURL = try resolveStorageURL()
        let directory = fileURL.deletingLastPathComponent()
        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors: [Int32]
        do {
            descriptors = try MCPTeamLibrary.openNoFollowDirectoryChain(directory, createIfMissing: true)
        } catch {
            throw Failure.storageUnavailable
        }
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = fileURL.lastPathComponent

        var doc: LibraryDocument
        let existingFD = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existingFD >= 0 {
            let handle = FileHandle(fileDescriptor: existingFD, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard Darwin.fstat(existingFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                  info.st_size >= 0, info.st_size <= 16_777_216,
                  let bytes = try handle.read(upToCount: 16_777_217), bytes.count <= 16_777_216 else {
                throw Failure.storageUnavailable
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let decoded = try? decoder.decode(LibraryDocument.self, from: bytes) else {
                throw Failure.storageUnavailable
            }
            doc = decoded
        } else if errno == ENOENT {
            doc = LibraryDocument(schemaVersion: 1, missions: [], quickPresets: nil)
        } else {
            throw Failure.storageUnavailable
        }

        let (result, shouldWrite) = try body(&doc)
        guard shouldWrite else {
            guard try authorizationStore.load() == configuration else { throw Failure.planningMutationsDisabled }
            return result
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(doc)

        let temporary = ".mcp-missions-\(UUID().uuidString).tmp"
        let outputFD = Darwin.openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw Failure.storageUnavailable }
        defer { _ = Darwin.unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: encoded)
        try handle.synchronize()

        guard try authorizationStore.load() == configuration else { throw Failure.planningMutationsDisabled }
        do {
            try MCPTeamLibrary.validateDirectoryChain(directory, descriptors: descriptors)
        } catch {
            throw Failure.storageUnavailable
        }
        guard Darwin.renameat(fd, temporary, fd, filename) == 0 else {
            throw Failure.storageUnavailable
        }
        _ = Darwin.fsync(fd)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(Self.didChangeNotification),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        return result
    }

    // MARK: - Helpers

    private func parseMatchConfiguration(_ value: MCPJSONValue) throws -> MissionMatchConfiguration {
        guard let obj = value.objectValue,
              Set(obj.keys).isSubset(of: ["mode", "homeTeamID", "awayTeamID"]),
              let modeStr = obj["mode"]?.stringValue,
              let mode = MatchMode(rawValue: modeStr) else {
            throw Failure.invalidArguments
        }
        func resolveTeam(_ key: String) throws -> (UUID, Team)? {
            guard let raw = obj[key] else { return nil }
            guard let str = raw.stringValue, let id = UUID(uuidString: str) else {
                throw Failure.invalidArguments
            }
            do {
                let team = try teamLibrary.loadTeam(id: id)
                return (id, team)
            } catch {
                throw Failure.teamNotFound
            }
        }
        let home = try resolveTeam("homeTeamID")
        let away = mode == .team ? try resolveTeam("awayTeamID") : nil
        if mode == .event && obj["awayTeamID"] != nil { throw Failure.invalidArguments }
        return MissionMatchConfiguration(
            mode: mode,
            homeTeamID: home?.0,
            awayTeamID: away?.0,
            homeTeamSnapshot: home?.1,
            awayTeamSnapshot: away?.1
        )
    }

    private static func parseISO8601Date(_ value: MCPJSONValue) throws -> Date {
        guard let str = value.stringValue, !str.isEmpty, str.utf8.count <= 64 else {
            throw Failure.invalidArguments
        }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: str) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: str) { return date }
        throw Failure.invalidArguments
    }

    private static func parseOptionalBool(_ value: MCPJSONValue?) throws -> Bool? {
        guard let value else { return nil }
        guard case .bool(let flag) = value else { throw Failure.invalidArguments }
        return flag
    }

    private static func parseShortText(_ value: MCPJSONValue) throws -> String {
        guard let raw = value.stringValue else { throw Failure.invalidArguments }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, raw.count <= 256, raw.utf8.count <= 1024,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.invalidArguments
        }
        return trimmed
    }

    private static func parseHexColor(_ value: MCPJSONValue) throws -> String {
        guard let raw = value.stringValue else { throw Failure.invalidArguments }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 7, trimmed.hasPrefix("#"),
              trimmed.dropFirst().allSatisfy(\.isHexDigit) else {
            throw Failure.invalidArguments
        }
        return trimmed.uppercased()
    }

    private static func parseNotes(_ value: MCPJSONValue) throws -> String {
        guard let raw = value.stringValue, raw.utf8.count <= 16_384, !raw.contains("\0") else {
            throw Failure.invalidArguments
        }
        return raw
    }

    private static func parsePeople(_ value: MCPJSONValue) throws -> [MissionPerson] {
        guard case .array(let items) = value, items.count <= 500 else { throw Failure.invalidArguments }
        return try items.map { item in
            guard let obj = item.objectValue,
                  Set(obj.keys).isSubset(of: ["name", "role", "category"]),
                  let nameVal = obj["name"] else { throw Failure.invalidArguments }
            let name = try parseShortText(nameVal)
            let role = try obj["role"].map(parseShortText)
            let category = try obj["category"].map(parseShortText)
            return MissionPerson(name: name, role: role, category: category)
        }
    }

    private static func parseContacts(_ value: MCPJSONValue) throws -> [MissionContact] {
        guard case .array(let items) = value, items.count <= 32 else { throw Failure.invalidArguments }
        return try items.map { item in
            guard let obj = item.objectValue,
                  Set(obj.keys).isSubset(of: ["name", "role", "phone", "email"]) else {
                throw Failure.invalidArguments
            }
            func optionalText(_ key: String, limit: Int = 256) throws -> String {
                guard let val = obj[key] else { return "" }
                guard let s = val.stringValue, s.count <= limit, !s.contains("\0") else {
                    throw Failure.invalidArguments
                }
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return try MissionContact(
                name: optionalText("name"),
                role: optionalText("role"),
                phone: optionalText("phone", limit: 128),
                email: optionalText("email")
            )
        }
    }

    private static func applyMetadataPatch(_ value: MCPJSONValue, to metadata: inout IPTCMetadata) throws {
        guard let obj = value.objectValue else { throw Failure.invalidArguments }
        let allowed: Set<String> = [
            "title", "description", "keywords", "city", "sublocation", "provinceState",
            "country", "countryCode", "event", "jobId", "credit", "copyright", "creator",
            "instructions", "source", "latitude", "longitude",
        ]
        guard Set(obj.keys).isSubset(of: allowed) else { throw Failure.invalidArguments }
        func text(_ key: String, maxBytes: Int = 1024) throws -> String? {
            guard let val = obj[key] else { return nil }
            guard let str = val.stringValue, str.utf8.count <= maxBytes, !str.contains("\0") else {
                throw Failure.invalidArguments
            }
            return str
        }
        if obj["title"] != nil { metadata.title = try text("title", maxBytes: 1024) }
        if obj["description"] != nil { metadata.description = try text("description", maxBytes: 8192) }
        if obj["city"] != nil { metadata.city = try text("city") }
        if obj["sublocation"] != nil { metadata.sublocation = try text("sublocation") }
        if obj["provinceState"] != nil { metadata.provinceState = try text("provinceState") }
        if obj["country"] != nil { metadata.country = try text("country") }
        if obj["countryCode"] != nil { metadata.countryCode = try text("countryCode", maxBytes: 16) }
        if obj["event"] != nil { metadata.event = try text("event") }
        if obj["jobId"] != nil { metadata.jobId = try text("jobId") }
        if obj["credit"] != nil { metadata.credit = try text("credit") }
        if obj["copyright"] != nil { metadata.copyright = try text("copyright") }
        if obj["creator"] != nil { metadata.creator = try text("creator") }
        if obj["instructions"] != nil { metadata.instructions = try text("instructions", maxBytes: 4096) }
        if obj["source"] != nil { metadata.source = try text("source") }
        if let rawKW = obj["keywords"] {
            guard case .array(let items) = rawKW, items.count <= 128 else { throw Failure.invalidArguments }
            var kw: [String] = []
            for item in items {
                guard let s = item.stringValue, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      s.utf8.count <= 256, !s.contains("\0") else { throw Failure.invalidArguments }
                kw.append(s.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            metadata.keywords = kw
        }
        func coord(_ key: String, range: ClosedRange<Double>) throws -> Double? {
            guard let raw = obj[key] else { return nil }
            let val: Double
            switch raw {
            case .integer(let i): val = Double(i)
            case .number(let d): val = d
            default: throw Failure.invalidArguments
            }
            guard val.isFinite, range.contains(val) else { throw Failure.invalidArguments }
            return val
        }
        if obj["latitude"] != nil { metadata.latitude = try coord("latitude", range: -90...90) }
        if obj["longitude"] != nil { metadata.longitude = try coord("longitude", range: -180...180) }
    }

    private static func sameMissionContent(_ a: PlannedMission, _ b: PlannedMission) -> Bool {
        a.id == b.id
            && a.title == b.title
            && floor(a.startDate.timeIntervalSince1970) == floor(b.startDate.timeIntervalSince1970)
            && floor(a.endDate.timeIntervalSince1970) == floor(b.endDate.timeIntervalSince1970)
            && a.colorHex.uppercased() == b.colorHex.uppercased()
            && a.includeGPS == b.includeGPS
            && a.shootNotes == b.shootNotes
            && a.matchConfiguration == b.matchConfiguration
            && a.prioritizedPeople.map { "\($0.name)|\($0.role ?? "")|\($0.category ?? "")" }
                == b.prioritizedPeople.map { "\($0.name)|\($0.role ?? "")|\($0.category ?? "")" }
            && MissionContact.hasSameContent(a.nonEmptyContacts, b.nonEmptyContacts)
            && a.metadata.title == b.metadata.title
            && a.metadata.description == b.metadata.description
            && a.metadata.keywords == b.metadata.keywords
            && a.metadata.city == b.metadata.city
            && a.metadata.sublocation == b.metadata.sublocation
            && a.metadata.provinceState == b.metadata.provinceState
            && a.metadata.country == b.metadata.country
            && a.metadata.countryCode == b.metadata.countryCode
            && a.metadata.event == b.metadata.event
            && a.metadata.jobId == b.metadata.jobId
            && a.metadata.credit == b.metadata.credit
            && a.metadata.copyright == b.metadata.copyright
            && a.metadata.creators == b.metadata.creators
            && a.metadata.instructions == b.metadata.instructions
            && a.metadata.source == b.metadata.source
            && a.metadata.latitude == b.metadata.latitude
            && a.metadata.longitude == b.metadata.longitude
    }

    static func missionRevision(for mission: PlannedMission) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(mission)
        return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sampleCaptureDates(
        in target: MCPAuthorizedTarget,
        authorizationStore: MCPAuthorizationStore
    ) throws -> ([Date], Int) {
        let configuration = try authorizationStore.load()
        guard let root = configuration.roots.first(where: { $0.id == target.rootID }) else {
            throw MCPAuthorizationError.rootChanged
        }
        let descriptors = try MCPAutomationFacade.openAuthorizedDirectoryChain(root: root, target: target)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let names = try MCPTeamLibrary.directoryEntryNames(in: fd).sorted()
        let exifParser = DateFormatter()
        exifParser.locale = Locale(identifier: "en_US_POSIX")
        exifParser.dateFormat = "yyyy:MM:dd HH:mm:ss"

        var dates: [Date] = []
        var photoCount = 0
        for name in names where !name.hasPrefix(".") {
            let ext = (name as NSString).pathExtension.lowercased()
            guard MCPPhotoFormatCatalog.fileExtensions.contains(ext) else { continue }
            var st = stat()
            guard Darwin.fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else { continue }
            photoCount += 1
            if dates.count >= 256 { continue }
            let url = target.url.appendingPathComponent(name)
            guard (try? authorizationStore.authorizeExistingPath(url.path)) != nil else { continue }
            var captureDate: Date?
            if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
               let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let raw = (exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (exif[kCGImagePropertyExifDateTimeDigitized] as? String) {
                captureDate = exifParser.date(from: raw)
            }
            if captureDate == nil {
                captureDate = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
            }
            if let captureDate { dates.append(captureDate) }
        }
        return (dates, photoCount)
    }

    private static func personJSON(_ person: MissionPerson) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = ["name": .string(person.name)]
        if let role = person.role { obj["role"] = .string(role) }
        if let category = person.category { obj["category"] = .string(category) }
        if person.knownPersonID != nil { obj["hasLinkedFace"] = .bool(true) }
        return .object(obj)
    }

    private static func contactJSON(_ contact: MissionContact) -> MCPJSONValue {
        .object([
            "name": .string(contact.name),
            "role": .string(contact.role),
            "phone": .string(contact.phone),
            "email": .string(contact.email),
        ])
    }

    private static func missionSummaryJSON(_ mission: PlannedMission) throws -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "missionID": .string(mission.id.uuidString.lowercased()),
            "title": .string(mission.title),
            "displayTitle": .string(mission.displayTitle),
            "startDate": .string(mission.startDate.ISO8601Format()),
            "endDate": .string(mission.endDate.ISO8601Format()),
            "colorHex": .string(mission.colorHex),
            "isIngested": .bool(mission.isIngested),
            "linkedFolderCount": .integer(Int64(mission.linkedFolderPaths.count)),
            "hasPreprogrammedMetadata": .bool(mission.hasPreprogrammedMetadata),
            "prioritizedPeopleCount": .integer(Int64(mission.prioritizedPeople.count)),
            "ingestCapabilitySummary": .string(mission.ingestCapabilitySummary),
            "updatedAt": .string(mission.updatedAt.ISO8601Format()),
            "revision": .string(try missionRevision(for: mission)),
        ]
        if let matchSummary = mission.matchConfiguration?.summaryLabel {
            obj["matchSummary"] = .string(matchSummary)
        }
        return .object(obj)
    }

    private static func missionDetailJSON(_ mission: PlannedMission) throws -> [String: MCPJSONValue] {
        let effective = mission.effectiveMetadataForIngest()
        var metaObj: [String: MCPJSONValue] = [:]
        if let v = effective.title { metaObj["title"] = .string(v) }
        if let v = effective.description { metaObj["description"] = .string(v) }
        if !effective.keywords.isEmpty { metaObj["keywords"] = .array(effective.keywords.map(MCPJSONValue.string)) }
        if let v = effective.city { metaObj["city"] = .string(v) }
        if let v = effective.sublocation { metaObj["sublocation"] = .string(v) }
        if let v = effective.provinceState { metaObj["provinceState"] = .string(v) }
        if let v = effective.country { metaObj["country"] = .string(v) }
        if let v = effective.countryCode { metaObj["countryCode"] = .string(v) }
        if let v = effective.event { metaObj["event"] = .string(v) }
        if let v = effective.jobId { metaObj["jobId"] = .string(v) }
        if let v = effective.credit { metaObj["credit"] = .string(v) }
        if let v = effective.copyright { metaObj["copyright"] = .string(v) }
        if let v = effective.creator { metaObj["creator"] = .string(v) }
        if let v = effective.instructions { metaObj["instructions"] = .string(v) }
        if let v = effective.source { metaObj["source"] = .string(v) }
        if let lat = mission.metadata.latitude { metaObj["latitude"] = .number(lat) }
        if let lon = mission.metadata.longitude { metaObj["longitude"] = .number(lon) }

        var obj: [String: MCPJSONValue] = [
            "missionID": .string(mission.id.uuidString.lowercased()),
            "title": .string(mission.title),
            "displayTitle": .string(mission.displayTitle),
            "startDate": .string(mission.startDate.ISO8601Format()),
            "endDate": .string(mission.endDate.ISO8601Format()),
            "colorHex": .string(mission.colorHex),
            "metadata": .object(metaObj),
            "includeGPS": .bool(mission.includeGPS),
            "prioritizedPeople": .array(mission.prioritizedPeople.map(Self.personJSON)),
            "shootNotes": .string(mission.shootNotes),
            "contacts": .array(mission.nonEmptyContacts.map(Self.contactJSON)),
            "isIngested": .bool(mission.isIngested),
            "linkedFolderPaths": .array(mission.linkedFolderPaths.map(MCPJSONValue.string)),
            "createdAt": .string(mission.createdAt.ISO8601Format()),
            "updatedAt": .string(mission.updatedAt.ISO8601Format()),
            "revision": .string(try missionRevision(for: mission)),
            "privacyNote": .string("shootNotes and contacts are private assignment metadata and are never written to IPTC/XMP."),
        ]
        if let match = mission.matchConfiguration {
            var matchObj: [String: MCPJSONValue] = ["mode": .string(match.mode.rawValue)]
            if let id = match.homeTeamID { matchObj["homeTeamID"] = .string(id.uuidString.lowercased()) }
            if let id = match.awayTeamID { matchObj["awayTeamID"] = .string(id.uuidString.lowercased()) }
            if let home = match.homeTeamSnapshot { matchObj["homeTeamName"] = .string(home.name) }
            if let away = match.awayTeamSnapshot { matchObj["awayTeamName"] = .string(away.name) }
            obj["matchConfiguration"] = .object(matchObj)
        } else {
            obj["matchConfiguration"] = .null
        }
        return obj
    }
}
