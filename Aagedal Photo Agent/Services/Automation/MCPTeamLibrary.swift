import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Validated access to the shared Team record format for local MCP automation.
/// Supports inspecting existing teams (`list_teams`, `get_team`), creating new teams
/// (`create_team`), and correcting existing teams (`update_team`). No caller-controlled
/// filesystem paths are ever accepted; iCloud writes always go through in-app review.
nonisolated struct MCPTeamLibrary: Sendable {
    static let didCreateNotification = "com.aagedal.photo-agent.teams-created"

    enum Failure: String, LocalizedError {
        case teamCreationDisabled = "team_creation_disabled"
        case cloudLibraryUnavailable = "cloud_library_unavailable"
        case invalidArguments = "invalid_arguments"
        case teamAlreadyExists = "team_already_exists"
        case teamNotFound = "team_not_found"
        case staleRevision = "stale_team_revision"
        case storageUnavailable = "team_storage_unavailable"
        case reviewQueueFull = "team_review_queue_full"

        var errorDescription: String? {
            switch self {
            case .teamCreationDisabled: "Enable local automation and Allow team creation and updates in Photo Agent Settings."
            case .cloudLibraryUnavailable: "Direct team writes require Teams iCloud sync to be off; the cloud library was not modified."
            case .invalidArguments: "Supply a UUID teamID, nonempty name, supported sport, RGB colours in 0...1 (or #RRGGBB hex), and up to 1,000 uniquely numbered players (0...9999) with nonempty names, and up to 100 uniquely named staff members. A full roster or staff list cannot be combined with its incremental fields."
            case .teamAlreadyExists: "This teamID already exists with different content or was deleted. Use update_team to modify an existing team, or a new UUID to create another team."
            case .teamNotFound: "No team with that teamID exists in the Teams library. Call list_teams to inspect available teams."
            case .staleRevision: "This team changed since you read it. Call get_team to fetch the latest revision before retrying."
            case .storageUnavailable: "The Teams storage is unavailable or changed. Refresh the review and try again."
            case .reviewQueueFull: "Review pending team imports in Photo Agent before submitting more teams."
            }
        }
    }

    let authorizationStore: MCPAuthorizationStore
    var resolveDirectory: @Sendable () throws -> URL = Self.localDirectory
    var resolveReadDirectory: (@Sendable () throws -> (url: URL, storage: String))? = nil
    var resolveReviewDirectory: @Sendable () throws -> URL = MCPTeamReviewQueue.defaultDirectory

    static func localDirectory() throws -> URL {
        let domain = MCPServerConstants.preferencesSuiteName as CFString
        guard CFPreferencesAppSynchronize(domain) else { throw Failure.storageUnavailable }
        let cloud = CFPreferencesCopyAppValue("teams.iCloudEnabled" as CFString, domain)
        guard cloud == nil || (cloud as? Bool) == false else { throw Failure.cloudLibraryUnavailable }
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.storageUnavailable
        }
        return base.appendingPathComponent("Aagedal Photo Agent/Teams/teams", isDirectory: true)
    }

    static func iCloudReadDirectory() throws -> URL {
        let containerPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~aagedal~Aagedal-Photo-Agent/Documents/Teams/teams", isDirectory: true)
        return containerPath
    }

    private func resolvedReadScope() throws -> (url: URL, storage: String) {
        if let resolveReadDirectory {
            return try resolveReadDirectory()
        }
        do {
            return (try resolveDirectory(), "local")
        } catch Failure.cloudLibraryUnavailable {
            return (try Self.iCloudReadDirectory(), "icloud")
        }
    }

    // MARK: - Tool Schemas

    private static var colorSchema: MCPJSONValue {
        let rgbObject: MCPJSONValue = .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array(["r", "g", "b"].map(MCPJSONValue.string)),
            "properties": .object(Dictionary(uniqueKeysWithValues: ["r", "g", "b"].map {
                ($0, .object(["type": .string("number"), "minimum": .integer(0), "maximum": .integer(1)]))
            })),
        ])
        let hexString: MCPJSONValue = .object([
            "type": .string("string"),
            "description": .string("Hex colour like #C8102E"),
            "pattern": .string("^#?[0-9A-Fa-f]{6}$"),
        ])
        return .object([
            "oneOf": .array([rgbObject, hexString]),
            "description": .string("RGB object with r, g, b in 0...1, or #RRGGBB hex string."),
        ])
    }

    private static var nullableColorSchema: MCPJSONValue {
        let rgbObject: MCPJSONValue = .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array(["r", "g", "b"].map(MCPJSONValue.string)),
            "properties": .object(Dictionary(uniqueKeysWithValues: ["r", "g", "b"].map {
                ($0, .object(["type": .string("number"), "minimum": .integer(0), "maximum": .integer(1)]))
            })),
        ])
        let hexString: MCPJSONValue = .object([
            "type": .string("string"),
            "pattern": .string("^#?[0-9A-Fa-f]{6}$"),
        ])
        return .object([
            "oneOf": .array([rgbObject, hexString, .object(["type": .string("null")])]),
            "description": .string("RGB object (0...1), #RRGGBB hex string, or null to clear this optional kit colour."),
        ])
    }

    private static var emblemObjectSchema: MCPJSONValue {
        let roles = TeamEmblem.Layout.allCases
            .map { "\($0.rawValue): \($0.colorRoles.joined(separator: ", "))" }
            .joined(separator: "; ")
        return .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array([.string("layout"), .string("colors")]),
            "properties": .object([
                "layout": .object([
                    "type": .string("string"),
                    "enum": .array(TeamEmblem.Layout.allCases.map { .string($0.rawValue) }),
                ]),
                "colors": .object([
                    "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(TeamEmblem.maxColors)),
                    "items": colorSchema,
                    "description": .string("The layout's colours in order (\(roles))."),
                ]),
            ]),
        ])
    }

    private static let emblemDescription = "Optional flag-like emblem shown in place of the kit-colour dot: a layout and its colours, e.g. Norway = borderedNordicCross [#BA0C2F, #FFFFFF, #00205B], Spain = horizontalTribandWideCenter [#AA151B, #F1BF00, #AA151B]. Independent of the kit colours that shirt matching uses."

    private static var emblemSchema: MCPJSONValue {
        .object(["oneOf": .array([emblemObjectSchema]), "description": .string(emblemDescription)])
    }

    private static var nullableEmblemSchema: MCPJSONValue {
        .object([
            "oneOf": .array([emblemObjectSchema, .object(["type": .string("null")])]),
            "description": .string(emblemDescription + " Pass null to remove it."),
        ])
    }

    private static var nameSchema: MCPJSONValue {
        .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(256)])
    }

    private static var sportSchema: MCPJSONValue {
        .object(["type": .string("string"), "enum": .array(TeamSport.allCases.map { .string($0.rawValue) })])
    }

    /// Wire value for a team without a category.
    static let unspecifiedCategory = "unspecified"

    private static var categoryValues: [MCPJSONValue] {
        TeamCategory.allCases.map { .string($0.rawValue) } + [.string(unspecifiedCategory)]
    }

    private static var categorySchema: MCPJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(categoryValues),
            "description": .string("Optional gender category: women, men, mixed or unspecified (the default). Keep it out of the team name: use name \"Norway\" with category \"women\", not \"Norway (Women)\"."),
        ])
    }

    private static var nullableCategorySchema: MCPJSONValue {
        .object([
            "type": .array([.string("string"), .string("null")]),
            "enum": .array(categoryValues + [.null]),
            "description": .string("Gender category: women, men or mixed. unspecified (or null) clears it; omit it to leave the category unchanged. Keep it out of the team name."),
        ])
    }

    /// Parses a category argument. `"unspecified"` means no category; JSON null is accepted only
    /// where the caller allows it (update).
    private static func parseCategory(_ value: MCPJSONValue) throws -> TeamCategory? {
        guard let string = value.stringValue else { throw Failure.invalidArguments }
        if string == unspecifiedCategory { return nil }
        guard let category = TeamCategory(rawValue: string) else { throw Failure.invalidArguments }
        return category
    }

    /// The category as returned by the read tools.
    static func categoryJSON(_ category: TeamCategory?) -> MCPJSONValue {
        .string(category?.rawValue ?? unspecifiedCategory)
    }

    private static var rosterArraySchema: MCPJSONValue {
        .object([
            "type": .string("array"), "maxItems": .integer(1_000),
            "items": .object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "required": .array([.string("number"), .string("playerName")]),
                "properties": .object([
                    "number": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(9999)]),
                    "playerName": nameSchema,
                ]),
            ]),
        ])
    }

    private static func staffArraySchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("array"), "maxItems": .integer(Int64(maximumStaffCount)),
            "description": .string(description),
            "items": .object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "required": .array([.string("name")]),
                "properties": .object([
                    "name": nameSchema,
                    "role": .object([
                        "type": .string("string"), "minLength": .integer(1), "maxLength": .integer(256),
                        "description": .string("Role such as Head coach, Assistant coach or Physio. Defaults to \(TeamStaffMember.defaultRole) for a new person."),
                    ]),
                ]),
            ]),
        ])
    }

    static let maximumStaffCount = 100

    static var properties: [String: MCPJSONValue] {
        [
            "teamID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("Client-generated UUID; reuse the same ID and content when retrying.")]),
            "name": nameSchema,
            "sport": sportSchema,
            "category": categorySchema,
            "primaryColor": colorSchema,
            "secondaryColor": colorSchema,
            "goalkeeperColor": colorSchema,
            "roster": rosterArraySchema,
            "staff": staffArraySchema("Optional coaches, trainers and other staff without jersey numbers, in display order."),
            "emblem": emblemSchema,
        ]
    }

    static var listProperties: [String: MCPJSONValue] {
        [
            "sport": sportSchema,
            "query": .object(["type": .string("string"), "maxLength": .integer(256), "description": .string("Optional case-insensitive substring filter on team name.")]),
        ]
    }

    static var getProperties: [String: MCPJSONValue] {
        [
            "teamID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("UUID of the team from list_teams.")]),
        ]
    }

    static var updateProperties: [String: MCPJSONValue] {
        [
            "teamID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("UUID of the existing team to update (from list_teams or get_team).")]),
            "expectedRevision": .object(["type": .string("string"), "description": .string("Optional sha256 revision from list_teams or get_team to guard against concurrent edits.")]),
            "name": nameSchema,
            "sport": sportSchema,
            "category": nullableCategorySchema,
            "primaryColor": colorSchema,
            "secondaryColor": nullableColorSchema,
            "goalkeeperColor": nullableColorSchema,
            "emblem": nullableEmblemSchema,
            "roster": .object([
                "type": .string("array"), "maxItems": .integer(1_000),
                "description": .string("Complete replacement roster. Existing linked faces are preserved automatically by player name and jersey number. Cannot be combined with upsertPlayers or removeNumbers."),
                "items": .object([
                    "type": .string("object"), "additionalProperties": .bool(false),
                    "required": .array([.string("number"), .string("playerName")]),
                    "properties": .object([
                        "number": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(9999)]),
                        "playerName": nameSchema,
                    ]),
                ]),
            ]),
            "upsertPlayers": .object([
                "type": .string("array"), "maxItems": .integer(1_000),
                "description": .string("Add or update individual players by jersey number without replacing untouched players. Existing face links are preserved. Cannot be combined with roster."),
                "items": .object([
                    "type": .string("object"), "additionalProperties": .bool(false),
                    "required": .array([.string("number"), .string("playerName")]),
                    "properties": .object([
                        "number": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(9999)]),
                        "playerName": nameSchema,
                    ]),
                ]),
            ]),
            "removeNumbers": .object([
                "type": .string("array"), "maxItems": .integer(1_000),
                "description": .string("Jersey numbers to remove from the roster. Cannot be combined with roster."),
                "items": .object(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(9999)]),
            ]),
            "staff": staffArraySchema("Complete replacement list of coaches and staff, in display order; an empty array clears it. Cannot be combined with upsertStaff or removeStaff."),
            "upsertStaff": staffArraySchema("Add coaches or staff, or change the role of people already listed, matched by name ignoring case. Omitting role keeps an existing person's role. To correct a misspelled name, list the old name in removeStaff and add the right one here with its role. Cannot be combined with staff."),
            "removeStaff": .object([
                "type": .string("array"), "maxItems": .integer(Int64(maximumStaffCount)),
                "description": .string("Names of coaches or staff to remove, ignoring case. Cannot be combined with staff."),
                "items": nameSchema,
            ]),
        ]
    }

    // MARK: - Parsing Helpers

    private static func parseName(_ value: MCPJSONValue?) throws -> String {
        guard let raw = value?.stringValue else { throw Failure.invalidArguments }
        let result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, raw.count <= 256, raw.utf8.count <= 1_024,
              !result.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.invalidArguments
        }
        return result
    }

    private static func parseEmblem(_ value: MCPJSONValue) throws -> TeamEmblem {
        guard let object = value.objectValue, Set(object.keys) == ["layout", "colors"],
              let layoutString = object["layout"]?.stringValue,
              let layout = TeamEmblem.Layout(rawValue: layoutString),
              case .array(let items) = object["colors"],
              (1...TeamEmblem.maxColors).contains(items.count) else {
            throw Failure.invalidArguments
        }
        return TeamEmblem(layout: layout, colors: try items.map { try parseColor($0) })
    }

    private static func parseColor(_ value: MCPJSONValue?) throws -> TeamKitColor {
        if let hex = value?.stringValue {
            let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let packed = UInt32(digits, radix: 16) else {
                throw Failure.invalidArguments
            }
            let r = Double((packed >> 16) & 0xFF) / 255.0
            let g = Double((packed >> 8) & 0xFF) / 255.0
            let b = Double(packed & 0xFF) / 255.0
            return TeamKitColor(r: r, g: g, b: b)
        }
        guard let object = value?.objectValue, Set(object.keys) == ["r", "g", "b"] else {
            throw Failure.invalidArguments
        }
        func component(_ key: String) throws -> Double {
            let number: Double
            switch object[key] {
            case .integer(let value): number = Double(value)
            case .number(let value): number = value
            default: throw Failure.invalidArguments
            }
            guard number.isFinite, (0...1).contains(number) else { throw Failure.invalidArguments }
            return number
        }
        return try TeamKitColor(r: component("r"), g: component("g"), b: component("b"))
    }

    private static func parseRosterRows(_ value: MCPJSONValue?) throws -> [RosterPlayer] {
        guard case .array(let rows) = value, rows.count <= 1_000 else {
            throw Failure.invalidArguments
        }
        var numbers = Set<Int64>()
        return try rows.map { row -> RosterPlayer in
            guard let object = row.objectValue, Set(object.keys) == ["number", "playerName"],
                  case .integer(let number) = object["number"], (0...9999).contains(number),
                  numbers.insert(number).inserted else { throw Failure.invalidArguments }
            return try RosterPlayer(number: Int(number), playerName: parseName(object["playerName"]))
        }.sorted { $0.number < $1.number }
    }

    /// A requested staff row; `role` is nil when the caller left it out.
    private struct StaffRow {
        let name: String
        let role: String?
    }

    private static func staffKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func parseStaffRows(_ value: MCPJSONValue?) throws -> [StaffRow] {
        guard case .array(let rows) = value, rows.count <= maximumStaffCount else {
            throw Failure.invalidArguments
        }
        var names = Set<String>()
        return try rows.map { row -> StaffRow in
            guard let object = row.objectValue, Set(object.keys).isSubset(of: ["name", "role"]) else {
                throw Failure.invalidArguments
            }
            let name = try parseName(object["name"])
            guard names.insert(staffKey(name)).inserted else { throw Failure.invalidArguments }
            return StaffRow(name: name, role: try object["role"].map { try parseName($0) })
        }
    }

    static func parse(_ arguments: [String: MCPJSONValue]) throws -> Team {
        guard Set(arguments.keys).isSubset(of: Set(properties.keys)),
              let idString = arguments["teamID"]?.stringValue, let id = UUID(uuidString: idString),
              let sportString = arguments["sport"]?.stringValue, let sport = TeamSport(rawValue: sportString) else {
            throw Failure.invalidArguments
        }
        let roster = try parseRosterRows(arguments["roster"])
        return try Team(
            id: id,
            name: parseName(arguments["name"]),
            primaryColor: parseColor(arguments["primaryColor"]),
            secondaryColor: arguments["secondaryColor"].map { try parseColor($0) },
            goalkeeperColor: arguments["goalkeeperColor"].map { try parseColor($0) },
            sport: sport,
            category: try arguments["category"].flatMap { try parseCategory($0) },
            roster: roster,
            staff: arguments["staff"].map { value in
                try parseStaffRows(value).map {
                    TeamStaffMember(name: $0.name, role: $0.role ?? TeamStaffMember.defaultRole)
                }
            },
            emblem: arguments["emblem"].map { try parseEmblem($0) }
        )
    }

    // MARK: - Read Operations

    func list(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(Self.listProperties.keys)) else {
            throw Failure.invalidArguments
        }

        let sportFilter: TeamSport?
        if let rawSport = arguments["sport"] {
            guard let string = rawSport.stringValue, let parsed = TeamSport(rawValue: string) else {
                throw Failure.invalidArguments
            }
            sportFilter = parsed
        } else {
            sportFilter = nil
        }

        let queryFilter: String?
        if let rawQuery = arguments["query"] {
            guard let string = rawQuery.stringValue, string.count <= 256 else {
                throw Failure.invalidArguments
            }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            queryFilter = trimmed.isEmpty ? nil : trimmed
        } else {
            queryFilter = nil
        }

        let scope = try resolvedReadScope()
        let (records, undownloadedCount) = try readAllTeams(in: scope.url)
        let filtered = records.filter { entry in
            (sportFilter == nil || entry.team.effectiveSport == sportFilter)
                && (queryFilter == nil || entry.team.name.lowercased().contains(queryFilter!))
        }
        .sorted { $0.team.name.localizedCaseInsensitiveCompare($1.team.name) == .orderedAscending }

        return [
            "teams": .array(filtered.map { summaryJSON($0.team, revision: $0.revision) }),
            "count": .integer(Int64(filtered.count)),
            "storage": .string(scope.storage),
            "teamCreationEnabled": .bool(configuration.isEnabled && configuration.allowsTeamCreation == true),
            "undownloadedCount": .integer(Int64(undownloadedCount)),
        ]
    }

    func get(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys) == ["teamID"],
              let idString = arguments["teamID"]?.stringValue,
              let id = UUID(uuidString: idString) else {
            throw Failure.invalidArguments
        }

        let scope = try resolvedReadScope()
        let (team, revision) = try readSingleTeam(id: id, in: scope.url)
        return detailJSON(team, revision: revision, storage: scope.storage)
    }

    /// Internal helper used by `MCPPlanningLibrary` to resolve live team snapshots by UUID.
    func loadTeam(id: UUID) throws -> Team {
        let scope = try resolvedReadScope()
        return try readSingleTeam(id: id, in: scope.url).team
    }

    // MARK: - Create Operation

    func create(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsTeamCreation == true else { throw Failure.teamCreationDisabled }
        let team = try Self.parse(arguments)
        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            return try MCPTeamReviewQueue(directory: resolveReviewDirectory()).submit(arguments: arguments, authorizationStore: authorizationStore)
        }
        // Once queued, retries keep their manual-review lifecycle even if sync is switched off.
        let reviewDirectory = try resolveReviewDirectory()
        if directory != reviewDirectory,
           FileManager.default.fileExists(atPath: reviewDirectory.appendingPathComponent(team.id.uuidString + ".json").path) {
            return try MCPTeamReviewQueue(directory: reviewDirectory).submit(arguments: arguments, authorizationStore: authorizationStore)
        }
        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors = try Self.openNoFollowDirectoryChain(directory, createIfMissing: true)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = team.id.uuidString + ".json"
        var info = stat()
        guard Darwin.fstatat(fd, team.id.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw Failure.teamAlreadyExists }
        let existing = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existing >= 0 {
            let handle = FileHandle(fileDescriptor: existing, closeOnDealloc: true)
            defer { try? handle.close() }
            guard Darwin.fstat(existing, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_nlink == 1, info.st_size <= 2_097_152,
                  let bytes = try handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152,
                  let saved = try? JSONDecoder().decode(Team.self, from: bytes) else { throw Failure.storageUnavailable }
            guard saved.id == team.id, saved.name == team.name, saved.sport == team.sport,
                  saved.category == team.category,
                  saved.primaryColor == team.primaryColor, saved.secondaryColor == team.secondaryColor,
                  saved.goalkeeperColor == team.goalkeeperColor,
                  saved.roster.sorted(by: { $0.number < $1.number }).map({ "\($0.number):\($0.playerName)" }) == team.roster.map({ "\($0.number):\($0.playerName)" }),
                  saved.effectiveStaff.map({ [$0.trimmedName, $0.displayRole] }) == team.effectiveStaff.map({ [$0.trimmedName, $0.displayRole] }) else { throw Failure.teamAlreadyExists }
            try validate(configuration: configuration, directory: directory, descriptors: descriptors)
            return result(team, created: false, revision: Self.revision(for: bytes))
        }
        guard errno == ENOENT else { throw Failure.storageUnavailable }
        let encoded = try JSONEncoder().encode(team)
        let temporary = ".mcp-\(UUID().uuidString).tmp"
        let output = Darwin.openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.storageUnavailable }
        defer { _ = Darwin.unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: encoded)
        try handle.synchronize()
        try validate(configuration: configuration, directory: directory, descriptors: descriptors)
        // Atomic publication that cannot overwrite an existing record, including a racing writer.
        guard Darwin.linkat(fd, temporary, fd, filename, 0) == 0 else {
            throw errno == EEXIST ? Failure.teamAlreadyExists : Failure.storageUnavailable
        }
        _ = Darwin.unlinkat(fd, temporary, 0)
        _ = Darwin.fsync(fd)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(Self.didCreateNotification), object: nil, userInfo: nil, deliverImmediately: true)
        return result(team, created: true, revision: Self.revision(for: encoded))
    }

    // MARK: - Update Operation

    private struct UpdatePatch {
        let teamID: UUID
        let expectedRevision: String?
        let name: String?
        let sport: TeamSport?
        /// nil leaves the category alone; `.some(nil)` clears it.
        let category: TeamCategory??
        let primaryColor: TeamKitColor?
        let secondaryColor: OptionalColorPatch
        let goalkeeperColor: OptionalColorPatch
        /// nil leaves the emblem alone; `.some(nil)` removes it.
        let emblem: TeamEmblem??
        let rosterReplacement: [RosterPlayer]?
        let upsertPlayers: [RosterPlayer]?
        let removeNumbers: Set<Int>?
        let staffReplacement: [StaffRow]?
        let upsertStaff: [StaffRow]?
        let removeStaff: Set<String>?

        var changesStaff: Bool {
            staffReplacement != nil || upsertStaff != nil || removeStaff != nil
        }
        var changesCategory: Bool { category != nil }
        var changesEmblem: Bool { emblem != nil }

        enum OptionalColorPatch {
            case unchanged
            case clear
            case set(TeamKitColor)
        }
    }

    private static func parseUpdatePatch(_ arguments: [String: MCPJSONValue]) throws -> UpdatePatch {
        guard Set(arguments.keys).isSubset(of: Set(updateProperties.keys)),
              let idString = arguments["teamID"]?.stringValue,
              let teamID = UUID(uuidString: idString) else {
            throw Failure.invalidArguments
        }

        let expectedRevision: String?
        if let rawRev = arguments["expectedRevision"] {
            guard let rev = rawRev.stringValue, !rev.isEmpty else { throw Failure.invalidArguments }
            expectedRevision = rev
        } else {
            expectedRevision = nil
        }

        let name = try arguments["name"].map { try parseName($0) }
        let sport: TeamSport?
        if let rawSport = arguments["sport"] {
            guard let string = rawSport.stringValue, let parsed = TeamSport(rawValue: string) else {
                throw Failure.invalidArguments
            }
            sport = parsed
        } else {
            sport = nil
        }
        let category: TeamCategory?? = try arguments["category"].map { raw in
            if case .null = raw { return nil }
            return try parseCategory(raw)
        }
        let primaryColor = try arguments["primaryColor"].map { try parseColor($0) }

        func parseOptionalColor(_ key: String) throws -> UpdatePatch.OptionalColorPatch {
            guard let raw = arguments[key] else { return .unchanged }
            if case .null = raw { return .clear }
            return .set(try parseColor(raw))
        }
        let secondaryColor = try parseOptionalColor("secondaryColor")
        let goalkeeperColor = try parseOptionalColor("goalkeeperColor")
        let emblem: TeamEmblem?? = try arguments["emblem"].map { raw in
            if case .null = raw { return nil }
            return try parseEmblem(raw)
        }

        let hasReplacement = arguments["roster"] != nil
        let hasIncremental = arguments["upsertPlayers"] != nil || arguments["removeNumbers"] != nil
        guard !(hasReplacement && hasIncremental) else { throw Failure.invalidArguments }

        let rosterReplacement = try arguments["roster"].map { try parseRosterRows($0) }
        let upsertPlayers = try arguments["upsertPlayers"].map { try parseRosterRows($0) }

        let removeNumbers: Set<Int>?
        if let rawRemove = arguments["removeNumbers"] {
            guard case .array(let items) = rawRemove, items.count <= 1_000 else {
                throw Failure.invalidArguments
            }
            var numbers = Set<Int>()
            for item in items {
                guard case .integer(let number) = item, (0...9999).contains(number) else {
                    throw Failure.invalidArguments
                }
                numbers.insert(Int(number))
            }
            removeNumbers = numbers
        } else {
            removeNumbers = nil
        }

        guard arguments["staff"] == nil
                || (arguments["upsertStaff"] == nil && arguments["removeStaff"] == nil) else {
            throw Failure.invalidArguments
        }
        let staffReplacement = try arguments["staff"].map { try parseStaffRows($0) }
        let upsertStaff = try arguments["upsertStaff"].map { try parseStaffRows($0) }
        let removeStaff = try arguments["removeStaff"].map { value -> Set<String> in
            guard case .array(let items) = value, items.count <= maximumStaffCount else {
                throw Failure.invalidArguments
            }
            return Set(try items.map { staffKey(try parseName($0)) })
        }

        let hasAnyChange = name != nil || sport != nil || category != nil || primaryColor != nil
            || !{ if case .unchanged = secondaryColor { true } else { false } }()
            || !{ if case .unchanged = goalkeeperColor { true } else { false } }()
            || emblem != nil
            || rosterReplacement != nil || upsertPlayers != nil || removeNumbers != nil
            || staffReplacement != nil || upsertStaff != nil || removeStaff != nil
        guard hasAnyChange else { throw Failure.invalidArguments }

        return UpdatePatch(
            teamID: teamID,
            expectedRevision: expectedRevision,
            name: name,
            sport: sport,
            category: category,
            primaryColor: primaryColor,
            secondaryColor: secondaryColor,
            goalkeeperColor: goalkeeperColor,
            emblem: emblem,
            rosterReplacement: rosterReplacement,
            upsertPlayers: upsertPlayers,
            removeNumbers: removeNumbers,
            staffReplacement: staffReplacement,
            upsertStaff: upsertStaff,
            removeStaff: removeStaff
        )
    }

    private struct UpdateOutcome {
        let team: Team
        let playersAdded: Int
        let playersUpdated: Int
        let playersRemoved: Int
        let preservedFaceLinks: Int
        let staffAdded: Int
        let staffUpdated: Int
        let staffRemoved: Int

        var changes: [String: MCPJSONValue] {
            [
                "playersAdded": .integer(Int64(playersAdded)),
                "playersUpdated": .integer(Int64(playersUpdated)),
                "playersRemoved": .integer(Int64(playersRemoved)),
                "staffAdded": .integer(Int64(staffAdded)),
                "staffUpdated": .integer(Int64(staffUpdated)),
                "staffRemoved": .integer(Int64(staffRemoved)),
            ]
        }
    }

    /// Applies the staff part of a patch. People already listed keep their identity, and their
    /// role when the caller gave none.
    private static func staff(applying patch: UpdatePatch, to existing: [TeamStaffMember]) throws -> [TeamStaffMember] {
        func merged(_ row: StaffRow, with current: TeamStaffMember?) -> TeamStaffMember {
            guard var member = current else {
                return TeamStaffMember(name: row.name, role: row.role ?? TeamStaffMember.defaultRole)
            }
            member.name = row.name
            if let role = row.role { member.role = role }
            return member
        }
        if let replacement = patch.staffReplacement {
            return replacement.map { row in
                merged(row, with: existing.first { staffKey($0.name) == staffKey(row.name) })
            }
        }
        var result = existing.filter { patch.removeStaff?.contains(staffKey($0.name)) != true }
        for row in patch.upsertStaff ?? [] {
            if let index = result.firstIndex(where: { staffKey($0.name) == staffKey(row.name) }) {
                result[index] = merged(row, with: result[index])
            } else {
                result.append(merged(row, with: nil))
            }
        }
        guard result.count <= max(maximumStaffCount, existing.count) else { throw Failure.invalidArguments }
        return result
    }

    private static func apply(_ patch: UpdatePatch, to existing: Team, preserveFaceLinks: Bool) throws -> UpdateOutcome {
        let updatedSecondary: TeamKitColor?
        switch patch.secondaryColor {
        case .unchanged: updatedSecondary = existing.secondaryColor
        case .clear: updatedSecondary = nil
        case .set(let color): updatedSecondary = color
        }

        let updatedGoalkeeper: TeamKitColor?
        switch patch.goalkeeperColor {
        case .unchanged: updatedGoalkeeper = existing.goalkeeperColor
        case .clear: updatedGoalkeeper = nil
        case .set(let color): updatedGoalkeeper = color
        }

        let finalRoster: [RosterPlayer]
        if let replacement = patch.rosterReplacement {
            finalRoster = preserveFaceLinks
                ? Team.preservingFaceLinks(in: replacement, from: existing.roster)
                : replacement
        } else if patch.upsertPlayers != nil || patch.removeNumbers != nil {
            var byNumber = Dictionary(
                existing.roster.map { ($0.number, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for number in patch.removeNumbers ?? [] {
                byNumber.removeValue(forKey: number)
            }
            for incoming in patch.upsertPlayers ?? [] {
                if var current = byNumber[incoming.number] {
                    current.playerName = incoming.playerName
                    byNumber[incoming.number] = current
                } else {
                    byNumber[incoming.number] = RosterPlayer(
                        number: incoming.number,
                        playerName: incoming.playerName,
                        knownPersonID: nil
                    )
                }
            }
            guard byNumber.count <= 1_000 else { throw Failure.invalidArguments }
            let stripped = byNumber.values
                .sorted { $0.number < $1.number }
                .map { RosterPlayer(id: $0.id, number: $0.number, playerName: $0.playerName, knownPersonID: nil) }
            finalRoster = preserveFaceLinks
                ? Team.preservingFaceLinks(in: stripped, from: existing.roster)
                : stripped
        } else {
            finalRoster = preserveFaceLinks
                ? existing.roster.sorted { $0.number < $1.number }
                : existing.roster.sorted { $0.number < $1.number }.map {
                    RosterPlayer(id: $0.id, number: $0.number, playerName: $0.playerName, knownPersonID: nil)
                }
        }

        let oldByNumber = Dictionary(existing.roster.map { ($0.number, $0.playerName) }, uniquingKeysWith: { first, _ in first })
        let newByNumber = Dictionary(finalRoster.map { ($0.number, $0.playerName) }, uniquingKeysWith: { first, _ in first })
        let added = newByNumber.keys.filter { oldByNumber[$0] == nil }.count
        let removed = oldByNumber.keys.filter { newByNumber[$0] == nil }.count
        let renamed = newByNumber.filter { key, value in
            if let previous = oldByNumber[key] { return previous != value }
            return false
        }.count
        let preserved = finalRoster.filter { $0.knownPersonID != nil }.count

        let oldStaff = existing.effectiveStaff
        let finalStaff = patch.changesStaff ? try staff(applying: patch, to: oldStaff) : oldStaff
        let oldStaffByID = Dictionary(oldStaff.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newStaffIDs = Set(finalStaff.map(\.id))

        let updated = Team(
            id: existing.id,
            name: patch.name ?? existing.name,
            primaryColor: patch.primaryColor ?? existing.primaryColor,
            secondaryColor: updatedSecondary,
            goalkeeperColor: updatedGoalkeeper,
            sport: patch.sport ?? existing.effectiveSport,
            category: patch.category ?? existing.category,
            taggingKey: existing.effectiveTaggingKey,
            roster: finalRoster,
            staff: finalStaff,
            emblem: patch.emblem ?? existing.emblem,
            createdAt: existing.createdAt,
            updatedAt: Date()
        )
        return UpdateOutcome(
            team: updated,
            playersAdded: added,
            playersUpdated: renamed,
            playersRemoved: removed,
            preservedFaceLinks: preserved,
            staffAdded: newStaffIDs.filter { oldStaffByID[$0] == nil }.count,
            staffUpdated: finalStaff.filter { member in oldStaffByID[member.id].map { $0 != member } ?? false }.count,
            staffRemoved: oldStaffByID.keys.filter { !newStaffIDs.contains($0) }.count
        )
    }

    func update(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsTeamCreation == true else {
            throw Failure.teamCreationDisabled
        }
        let patch = try Self.parseUpdatePatch(arguments)

        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            let scope = try resolvedReadScope()
            let (existing, revision) = try readSingleTeam(id: patch.teamID, in: scope.url)
            let reviewQueue = MCPTeamReviewQueue(directory: try resolveReviewDirectory())
            if let expected = patch.expectedRevision, expected != revision {
                if let outcome = try? Self.apply(patch, to: existing, preserveFaceLinks: false) {
                    if let accepted = try reviewQueue.acceptedUpdateResult(
                        for: outcome.team,
                        baseRevision: expected,
                        matchingExisting: existing,
                        changes: outcome.changes
                    ) {
                        return accepted
                    }
                }
                throw Failure.staleRevision
            }
            let outcome = try Self.apply(patch, to: existing, preserveFaceLinks: false)
            let alreadyMatchesExisting = MCPTeamReviewQueue.canonicalUpdateContentFingerprint(for: outcome.team)
                == MCPTeamReviewQueue.canonicalUpdateContentFingerprint(for: existing)
            return try reviewQueue.submitUpdate(
                team: outcome.team,
                baseRevision: revision,
                alreadyMatchesExisting: alreadyMatchesExisting,
                changesStaff: patch.changesStaff,
                changesCategory: patch.changesCategory,
                changesEmblem: patch.changesEmblem,
                changes: outcome.changes,
                authorizationStore: authorizationStore
            )
        }

        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors = try Self.openNoFollowDirectoryChain(directory, createIfMissing: false)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = patch.teamID.uuidString + ".json"
        var info = stat()
        guard Darwin.fstatat(fd, patch.teamID.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) != 0,
              errno == ENOENT else {
            throw Failure.teamNotFound
        }
        let existingFD = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard existingFD >= 0 else {
            throw errno == ENOENT ? Failure.teamNotFound : Failure.storageUnavailable
        }
        let existingBytes: Data
        let existing: Team
        do {
            let handle = FileHandle(fileDescriptor: existingFD, closeOnDealloc: true)
            defer { try? handle.close() }
            guard Darwin.fstat(existingFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_nlink == 1, info.st_size <= 2_097_152,
                  let bytes = try handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152,
                  let decoded = try? JSONDecoder().decode(Team.self, from: bytes),
                  decoded.id == patch.teamID else {
                throw Failure.storageUnavailable
            }
            existingBytes = bytes
            existing = decoded
        }

        let currentRevision = Self.revision(for: existingBytes)
        if let expected = patch.expectedRevision, expected != currentRevision {
            throw Failure.staleRevision
        }

        let outcome = try Self.apply(patch, to: existing, preserveFaceLinks: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(outcome.team)

        let temporary = ".mcp-update-\(UUID().uuidString).tmp"
        let output = Darwin.openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.storageUnavailable }
        defer { _ = Darwin.unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: encoded)
        try handle.synchronize()
        try validate(configuration: configuration, directory: directory, descriptors: descriptors)
        guard Darwin.renameat(fd, temporary, fd, filename) == 0 else {
            throw Failure.storageUnavailable
        }
        _ = Darwin.fsync(fd)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(Self.didCreateNotification), object: nil, userInfo: nil, deliverImmediately: true)
        return [
            "teamID": .string(outcome.team.id.uuidString.lowercased()),
            "name": .string(outcome.team.name),
            "sport": .string(outcome.team.effectiveSport.rawValue),
            "category": Self.categoryJSON(outcome.team.category),
            "playerCount": .integer(Int64(outcome.team.roster.count)),
            "staffCount": .integer(Int64(outcome.team.effectiveStaff.count)),
            "updated": .bool(true),
            "storage": .string("local"),
            "revision": .string(Self.revision(for: encoded)),
            "changes": .object(outcome.changes.merging(
                ["preservedFaceLinks": .integer(Int64(outcome.preservedFaceLinks))]) { current, _ in current }),
        ]
    }

    // MARK: - Filesystem & Encoding Helpers

    static func openNoFollowDirectoryChain(_ directory: URL, createIfMissing: Bool) throws -> [Int32] {
        var descriptors = [Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)]
        guard descriptors[0] >= 0 else { throw Failure.storageUnavailable }
        let components = directory.pathComponents.dropFirst()
        for component in components {
            let parent = descriptors.last!
            if createIfMissing {
                if Darwin.mkdirat(parent, component, 0o700) != 0 && errno != EEXIST {
                    descriptors.reversed().forEach { _ = Darwin.close($0) }
                    throw Failure.storageUnavailable
                }
            }
            let next = Darwin.openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                let err = errno
                descriptors.reversed().forEach { _ = Darwin.close($0) }
                if !createIfMissing && err == ENOENT {
                    throw Failure.teamNotFound
                }
                throw Failure.storageUnavailable
            }
            descriptors.append(next)
        }
        return descriptors
    }

    static func validateDirectoryChain(_ directory: URL, descriptors: [Int32]) throws {
        for (index, component) in directory.pathComponents.dropFirst().enumerated() {
            var pathInfo = stat(), openedInfo = stat()
            guard Darwin.fstatat(descriptors[index], component, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0,
                  Darwin.fstat(descriptors[index + 1], &openedInfo) == 0,
                  (pathInfo.st_mode & S_IFMT) == S_IFDIR,
                  pathInfo.st_dev == openedInfo.st_dev, pathInfo.st_ino == openedInfo.st_ino else {
                throw Failure.storageUnavailable
            }
        }
    }

    private func readAllTeams(in directory: URL) throws -> (records: [(team: Team, revision: String)], undownloadedCount: Int) {
        let descriptors: [Int32]
        do {
            descriptors = try Self.openNoFollowDirectoryChain(directory, createIfMissing: false)
        } catch Failure.teamNotFound {
            return ([], 0)
        }
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!

        let entries = try Self.directoryEntryNames(in: fd)

        var tombstoned = Set<UUID>()
        var undownloadedCount = 0
        for name in entries {
            if name.hasSuffix(".deleted") {
                let stem = String(name.dropLast(".deleted".count))
                if let id = UUID(uuidString: stem) {
                    tombstoned.insert(id)
                }
            } else if name.hasPrefix(".") && name.hasSuffix(".json.icloud") {
                undownloadedCount += 1
            }
        }

        let decoder = JSONDecoder()
        var results: [(Team, String)] = []
        for name in entries where name.hasSuffix(".json") {
            let stem = String(name.dropLast(".json".count))
            guard let id = UUID(uuidString: stem), !tombstoned.contains(id) else { continue }
            guard let bytes = readRegularFile(named: name, in: fd),
                  let team = try? decoder.decode(Team.self, from: bytes),
                  team.id == id else { continue }
            results.append((team, Self.revision(for: bytes)))
        }
        try Self.validateDirectoryChain(directory, descriptors: descriptors)
        return (results, undownloadedCount)
    }

    static func directoryEntryNames(in directoryFD: Int32) throws -> [String] {
        let scanFD = Darwin.openat(directoryFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scanFD >= 0 else { throw Failure.storageUnavailable }
        guard let stream = Darwin.fdopendir(scanFD) else {
            _ = Darwin.close(scanFD)
            throw Failure.storageUnavailable
        }
        defer { Darwin.closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                guard errno == 0 else { throw Failure.storageUnavailable }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }

    private func readSingleTeam(id: UUID, in directory: URL) throws -> (team: Team, revision: String) {
        let descriptors = try Self.openNoFollowDirectoryChain(directory, createIfMissing: false)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!

        var info = stat()
        if Darwin.fstatat(fd, id.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) == 0 {
            throw Failure.teamNotFound
        }
        guard errno == ENOENT else { throw Failure.storageUnavailable }

        let filename = id.uuidString + ".json"
        let fileFD = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            throw errno == ENOENT ? Failure.teamNotFound : Failure.storageUnavailable
        }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        defer { try? handle.close() }
        guard Darwin.fstat(fileFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size <= 2_097_152,
              let bytes = try handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152,
              let team = try? JSONDecoder().decode(Team.self, from: bytes),
              team.id == id else {
            throw Failure.storageUnavailable
        }
        return (team, Self.revision(for: bytes))
    }

    private func readRegularFile(named filename: String, in directoryFD: Int32) -> Data? {
        let fileFD = Darwin.openat(directoryFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fileFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size <= 2_097_152,
              let bytes = try? handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152 else {
            return nil
        }
        return bytes
    }

    static func revision(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private func validate(configuration: MCPAuthorizationConfiguration, directory: URL, descriptors: [Int32]) throws {
        guard try authorizationStore.load() == configuration, try resolveDirectory() == directory else { throw Failure.teamCreationDisabled }
        try Self.validateDirectoryChain(directory, descriptors: descriptors)
    }

    private func colorJSON(_ color: TeamKitColor) -> MCPJSONValue {
        .object(["r": .number(color.r), "g": .number(color.g), "b": .number(color.b)])
    }

    private func emblemJSON(_ emblem: TeamEmblem) -> MCPJSONValue {
        .object(["layout": .string(emblem.layout.rawValue), "colors": .array(emblem.colors.map(colorJSON))])
    }

    private func summaryJSON(_ team: Team, revision: String) -> MCPJSONValue {
        var object: [String: MCPJSONValue] = [
            "teamID": .string(team.id.uuidString.lowercased()),
            "name": .string(team.name),
            "sport": .string(team.effectiveSport.rawValue),
            "primaryColor": colorJSON(team.primaryColor),
            "playerCount": .integer(Int64(team.roster.count)),
            "staffCount": .integer(Int64(team.effectiveStaff.count)),
            "linkedFaceCount": .integer(Int64(team.roster.filter { $0.knownPersonID != nil }.count)),
            "updatedAt": .string(ISO8601DateFormatter().string(from: team.updatedAt)),
            "revision": .string(revision),
        ]
        if let secondary = team.secondaryColor { object["secondaryColor"] = colorJSON(secondary) }
        if let goalkeeper = team.goalkeeperColor { object["goalkeeperColor"] = colorJSON(goalkeeper) }
        object["category"] = Self.categoryJSON(team.category)
        return .object(object)
    }

    private func detailJSON(_ team: Team, revision: String, storage: String) -> [String: MCPJSONValue] {
        var object: [String: MCPJSONValue] = [
            "teamID": .string(team.id.uuidString.lowercased()),
            "name": .string(team.name),
            "sport": .string(team.effectiveSport.rawValue),
            "primaryColor": colorJSON(team.primaryColor),
            "playerCount": .integer(Int64(team.roster.count)),
            "staffCount": .integer(Int64(team.effectiveStaff.count)),
            "updatedAt": .string(ISO8601DateFormatter().string(from: team.updatedAt)),
            "revision": .string(revision),
            "storage": .string(storage),
            "roster": .array(team.roster.sorted { $0.number < $1.number }.map { player in
                .object([
                    "number": .integer(Int64(player.number)),
                    "playerName": .string(player.playerName),
                    "hasLinkedFace": .bool(player.knownPersonID != nil),
                ])
            }),
            "staff": .array(team.effectiveStaff.map {
                .object(["name": .string($0.trimmedName), "role": .string($0.displayRole)])
            }),
        ]
        if let secondary = team.secondaryColor { object["secondaryColor"] = colorJSON(secondary) }
        if let goalkeeper = team.goalkeeperColor { object["goalkeeperColor"] = colorJSON(goalkeeper) }
        object["category"] = Self.categoryJSON(team.category)
        if let emblem = team.emblem { object["emblem"] = emblemJSON(emblem) }
        return object
    }

    private func result(_ team: Team, created: Bool, revision: String) -> [String: MCPJSONValue] {
        [
            "teamID": .string(team.id.uuidString.lowercased()),
            "name": .string(team.name),
            "sport": .string(team.effectiveSport.rawValue),
            "category": Self.categoryJSON(team.category),
            "playerCount": .integer(Int64(team.roster.count)),
            "staffCount": .integer(Int64(team.effectiveStaff.count)),
            "created": .bool(created),
            "storage": .string("local"),
            "revision": .string(revision),
        ]
    }
}

/// A queued MCP proposal awaiting in-app review (either a new team creation or an update to an existing team).
nonisolated struct MCPTeamReviewProposal: Identifiable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case create
        case update
    }

    let id: UUID
    let kind: Kind
    let team: Team
    let baseRevision: String?
    let submittedAt: Date
    /// True when the client asked to change coaches or staff. Otherwise approval keeps the staff
    /// saved at that moment, including anyone added while the proposal was waiting.
    var changesStaff: Bool? = nil
    /// Like `changesStaff`, for the category and the emblem: unless the client changed them,
    /// approval keeps what the team has then. Absent in older proposals, which never changed them.
    var changesCategory: Bool? = nil
    var changesEmblem: Bool? = nil
}

/// Local, immutable requests awaiting an in-app decision. The helper never touches iCloud.
nonisolated struct MCPTeamReviewQueue: Sendable {
    let directory: URL

    private var updatesDirectory: URL {
        directory.appendingPathComponent("updates", isDirectory: true)
    }

    static func defaultDirectory() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw MCPTeamLibrary.Failure.storageUnavailable
        }
        return base.appendingPathComponent("Aagedal Photo Agent/Automation/TeamImports", isDirectory: true)
    }

    func submit(arguments: [String: MCPJSONValue], authorizationStore: MCPAuthorizationStore) throws -> [String: MCPJSONValue] {
        // Reuse the validated, atomic create-only writer for the local proposal, never the cloud library.
        let team = try MCPTeamLibrary.parse(arguments)
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        if !entries.contains(where: { $0.lastPathComponent == team.id.uuidString + ".json" }) {
            var pendingCount = 0
            for entry in entries where entry.pathExtension == "json" {
                if let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent), try decision(for: id) == nil {
                    pendingCount += 1
                }
                guard pendingCount < 256 else { throw MCPTeamLibrary.Failure.reviewQueueFull }
            }
        }
        let writer = MCPTeamLibrary(authorizationStore: authorizationStore, resolveDirectory: { directory }, resolveReviewDirectory: { directory })
        _ = try writer.create(arguments: arguments)
        let status = try decision(for: team.id) ?? "awaiting_confirmation"
        return ["teamID": .string(team.id.uuidString.lowercased()), "name": .string(team.name),
                "playerCount": .integer(Int64(team.roster.count)),
                "staffCount": .integer(Int64(team.effectiveStaff.count)), "status": .string(status),
                "created": .bool(status == "accepted"), "storage": .string("app-managed"),
                "nextAction": .string(status == "awaiting_confirmation"
                    ? "Open Teams in Photo Agent, choose Review Imports, inspect the roster and click Add Team. The app saves to the selected local or iCloud library. Retry this call with the same teamID and content to check the outcome."
                    : "This request has already been reviewed in Photo Agent.")]
    }

    static func canonicalUpdateContentFingerprint(for team: Team) -> String {
        // Staff is appended only when present, so proposals queued before staff existed keep their IDs.
        // Built in separate statements: one big expression exceeds Xcode 26's type-checker time limit.
        let staff: String = team.effectiveStaff.map { "\($0.trimmedName):\($0.displayRole)" }.joined(separator: "|")
        let primary: String = "\(team.primaryColor.r),\(team.primaryColor.g),\(team.primaryColor.b)"
        let secondary: String = team.secondaryColor.map { "\($0.r),\($0.g),\($0.b)" } ?? ""
        let goalkeeper: String = team.goalkeeperColor.map { "\($0.r),\($0.g),\($0.b)" } ?? ""
        let sortedRoster: [RosterPlayer] = team.roster.sorted { $0.number < $1.number }
        let roster: String = sortedRoster.map { "\($0.number):\($0.playerName)" }.joined(separator: "|")
        var parts: [String] = [
            team.id.uuidString.lowercased(),
            team.name,
            team.effectiveSport.rawValue,
            primary,
            secondary,
            goalkeeper,
            roster,
        ]
        if !staff.isEmpty { parts.append(staff) }
        // Appended only when set, so proposals queued before categories existed keep their IDs.
        if let category = team.category { parts.append("category:\(category.rawValue)") }
        // The same for the emblem. Without it, an emblem-only update matched the current team and
        // was answered with an earlier accepted decision instead of being queued for review.
        if let emblem = team.emblem {
            let colors = emblem.colors.map { "\($0.r),\($0.g),\($0.b)" }.joined(separator: ";")
            parts.append("emblem:\(emblem.layout.rawValue):\(colors)")
        }
        return parts.joined(separator: "\n")
    }

    func acceptedUpdateResult(
        for team: Team,
        baseRevision: String,
        matchingExisting existing: Team,
        changes: [String: MCPJSONValue]
    ) throws -> [String: MCPJSONValue]? {
        let existingFingerprint = Self.canonicalUpdateContentFingerprint(for: existing)
        let targetFingerprint = Self.canonicalUpdateContentFingerprint(for: team)
        guard targetFingerprint == existingFingerprint else { return nil }
        guard let descriptors = try? MCPTeamLibrary.openNoFollowDirectoryChain(updatesDirectory, createIfMissing: false) else {
            return nil
        }
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        guard let existingEntries = try? FileManager.default.contentsOfDirectory(
            at: updatesDirectory,
            includingPropertiesForKeys: nil
        ) else { return nil }
        for entry in existingEntries where entry.pathExtension == "json" {
            guard let existingID = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  try updateDecision(for: existingID) == "accepted",
                  let data = try? read(entry, limit: 2_097_152),
                  let prior = try? JSONDecoder().decode(MCPTeamReviewProposal.self, from: data),
                  prior.kind == .update,
                  prior.team.id == team.id,
                  prior.baseRevision == baseRevision,
                  Self.canonicalUpdateContentFingerprint(for: prior.team) == targetFingerprint else {
                continue
            }
            return [
                "teamID": .string(team.id.uuidString.lowercased()),
                "proposalID": .string(existingID.uuidString.lowercased()),
                "name": .string(team.name),
                "sport": .string(team.effectiveSport.rawValue),
                "playerCount": .integer(Int64(team.roster.count)),
                "staffCount": .integer(Int64(team.effectiveStaff.count)),
                "status": .string("accepted"),
                "updated": .bool(true),
                "storage": .string("app-managed"),
                "changes": .object(changes),
                "nextAction": .string("This update request has already been reviewed in Photo Agent."),
            ]
        }
        return nil
    }

    func submitUpdate(
        team: Team,
        baseRevision: String,
        alreadyMatchesExisting: Bool = false,
        changesStaff: Bool = false,
        changesCategory: Bool = false,
        changesEmblem: Bool = false,
        changes: [String: MCPJSONValue],
        authorizationStore: MCPAuthorizationStore
    ) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsTeamCreation == true else {
            throw MCPTeamLibrary.Failure.teamCreationDisabled
        }

        let reservation = try MCPProcessReservation.acquireFolder(updatesDirectory)
        defer { reservation.release() }
        let descriptors = try MCPTeamLibrary.openNoFollowDirectoryChain(updatesDirectory, createIfMissing: true)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!

        let targetContentFingerprint = Self.canonicalUpdateContentFingerprint(for: team)

        // When a client retries `update_team` after Photo Agent approved and wrote the update
        // to disk, the file's revision has advanced and the team already matches the target
        // state. Return the prior accepted decision instead of queuing a duplicate no-op review.
        if alreadyMatchesExisting {
            let existingEntries = (try? FileManager.default.contentsOfDirectory(
                at: updatesDirectory,
                includingPropertiesForKeys: nil
            )) ?? []
            for entry in existingEntries where entry.pathExtension == "json" {
                guard let existingID = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                      try updateDecision(for: existingID) == "accepted",
                      let data = try? read(entry, limit: 2_097_152),
                      let prior = try? JSONDecoder().decode(MCPTeamReviewProposal.self, from: data),
                      prior.kind == .update,
                      prior.team.id == team.id,
                      Self.canonicalUpdateContentFingerprint(for: prior.team) == targetContentFingerprint else {
                    continue
                }
                return [
                    "teamID": .string(team.id.uuidString.lowercased()),
                    "proposalID": .string(existingID.uuidString.lowercased()),
                    "name": .string(team.name),
                    "sport": .string(team.effectiveSport.rawValue),
                    "playerCount": .integer(Int64(team.roster.count)),
                    "staffCount": .integer(Int64(team.effectiveStaff.count)),
                    "status": .string("accepted"),
                    "updated": .bool(true),
                    "storage": .string("app-managed"),
                    "changes": .object(changes),
                    "nextAction": .string("This update request has already been reviewed in Photo Agent."),
                ]
            }
        }

        // Deterministic proposal ID from teamID + baseRevision + canonical updated content so retries are idempotent.
        let fingerprintInput = [baseRevision, targetContentFingerprint].joined(separator: "\n")
        let digest = Array(SHA256.hash(data: Data(fingerprintInput.utf8)))
        let uuidBytes = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], (digest[6] & 0x0F) | 0x50, digest[7],
            (digest[8] & 0x3F) | 0x80, digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        let proposalID = UUID(uuid: uuidBytes)

        let filename = proposalID.uuidString + ".json"
        let existingFD = Darwin.openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existingFD >= 0 {
            let handle = FileHandle(fileDescriptor: existingFD, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard Darwin.fstat(existingFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_nlink == 1, info.st_size <= 2_097_152,
                  let bytes = try handle.read(upToCount: 2_097_153), bytes.count <= 2_097_152,
                  let saved = try? JSONDecoder().decode(MCPTeamReviewProposal.self, from: bytes),
                  saved.id == proposalID, saved.kind == .update,
                  Self.canonicalUpdateContentFingerprint(for: saved.team) == targetContentFingerprint else {
                throw MCPTeamLibrary.Failure.storageUnavailable
            }
            guard try authorizationStore.load() == configuration else {
                throw MCPTeamLibrary.Failure.teamCreationDisabled
            }
            try MCPTeamLibrary.validateDirectoryChain(updatesDirectory, descriptors: descriptors)
        } else {
            guard errno == ENOENT else { throw MCPTeamLibrary.Failure.storageUnavailable }
            let existingEntries = (try? FileManager.default.contentsOfDirectory(at: updatesDirectory, includingPropertiesForKeys: nil)) ?? []
            var pendingCount = 0
            for entry in existingEntries where entry.pathExtension == "json" {
                if let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                   try updateDecision(for: id) == nil {
                    pendingCount += 1
                }
                guard pendingCount < 256 else { throw MCPTeamLibrary.Failure.reviewQueueFull }
            }
            let sanitized = Team(
                id: team.id,
                name: team.name,
                primaryColor: team.primaryColor,
                secondaryColor: team.secondaryColor,
                goalkeeperColor: team.goalkeeperColor,
                sport: team.effectiveSport,
                category: team.category,
                taggingKey: team.effectiveTaggingKey,
                roster: team.roster.map { RosterPlayer(id: $0.id, number: $0.number, playerName: $0.playerName, knownPersonID: nil) },
                staff: team.staff,
                emblem: team.emblem,
                createdAt: team.createdAt,
                updatedAt: team.updatedAt
            )
            let proposal = MCPTeamReviewProposal(
                id: proposalID,
                kind: .update,
                team: sanitized,
                baseRevision: baseRevision,
                submittedAt: Date(),
                changesStaff: changesStaff,
                changesCategory: changesCategory,
                changesEmblem: changesEmblem
            )
            let data = try JSONEncoder().encode(proposal)
            let temporary = ".mcp-update-proposal-\(UUID().uuidString).tmp"
            let output = Darwin.openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw MCPTeamLibrary.Failure.storageUnavailable }
            defer { _ = Darwin.unlinkat(fd, temporary, 0) }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard try authorizationStore.load() == configuration else {
                throw MCPTeamLibrary.Failure.teamCreationDisabled
            }
            try MCPTeamLibrary.validateDirectoryChain(updatesDirectory, descriptors: descriptors)
            guard Darwin.linkat(fd, temporary, fd, filename, 0) == 0 else {
                throw errno == EEXIST ? MCPTeamLibrary.Failure.teamAlreadyExists : MCPTeamLibrary.Failure.storageUnavailable
            }
            _ = Darwin.unlinkat(fd, temporary, 0)
        }

        let status = try updateDecision(for: proposalID) ?? "awaiting_confirmation"
        return [
            "teamID": .string(team.id.uuidString.lowercased()),
            "proposalID": .string(proposalID.uuidString.lowercased()),
            "name": .string(team.name),
            "sport": .string(team.effectiveSport.rawValue),
            "playerCount": .integer(Int64(team.roster.count)),
            "staffCount": .integer(Int64(team.effectiveStaff.count)),
            "status": .string(status),
            "updated": .bool(status == "accepted"),
            "storage": .string("app-managed"),
            "changes": .object(changes),
            "nextAction": .string(status == "awaiting_confirmation"
                ? "Open Teams in Photo Agent, choose Review Imports, inspect the proposed changes and click Apply Update. The app updates the team in your local or iCloud library while preserving linked faces. Retry this call with the same arguments to check the outcome."
                : "This update request has already been reviewed in Photo Agent."),
        ]
    }

    func pending() throws -> [Team] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var teams: [Team] = []
        for entry in entries where entry.pathExtension == "json" {
            guard let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  try decision(for: id) == nil else { continue }
            guard teams.count < 256 else { throw MCPTeamLibrary.Failure.storageUnavailable }
            let data = try read(entry, limit: 2_097_152)
            let team = try JSONDecoder().decode(Team.self, from: data)
            guard team.id == id, team.roster.allSatisfy({ $0.knownPersonID == nil }) else {
                throw MCPTeamLibrary.Failure.invalidArguments
            }
            teams.append(team)
        }
        return teams.sorted { $0.createdAt < $1.createdAt }
    }

    func pendingProposals() throws -> [MCPTeamReviewProposal] {
        var proposals = try pending().map { team in
            MCPTeamReviewProposal(
                id: team.id,
                kind: .create,
                team: team,
                baseRevision: nil,
                submittedAt: team.createdAt
            )
        }
        if FileManager.default.fileExists(atPath: updatesDirectory.path) {
            let entries = try FileManager.default.contentsOfDirectory(at: updatesDirectory, includingPropertiesForKeys: nil)
            for entry in entries where entry.pathExtension == "json" {
                guard let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                      try updateDecision(for: id) == nil else { continue }
                guard proposals.count < 512 else { throw MCPTeamLibrary.Failure.storageUnavailable }
                let data = try read(entry, limit: 2_097_152)
                let proposal = try JSONDecoder().decode(MCPTeamReviewProposal.self, from: data)
                guard proposal.id == id,
                      proposal.kind == .update,
                      proposal.team.roster.allSatisfy({ $0.knownPersonID == nil }) else {
                    throw MCPTeamLibrary.Failure.invalidArguments
                }
                proposals.append(proposal)
            }
        }
        return proposals.sorted { $0.submittedAt < $1.submittedAt }
    }

    func decision(for id: UUID) throws -> String? {
        try readDecision(at: receiptURL(id))
    }

    func updateDecision(for proposalID: UUID) throws -> String? {
        try readDecision(at: updateReceiptURL(proposalID))
    }

    /// Called only by the app following a local UI decision, never exposed as an MCP tool.
    func finish(_ team: Team, accepted: Bool) throws {
        try writeDecision(at: receiptURL(team.id), accepted: accepted)
    }

    func finishProposal(_ proposal: MCPTeamReviewProposal, accepted: Bool) throws {
        switch proposal.kind {
        case .create:
            try finish(proposal.team, accepted: accepted)
        case .update:
            try writeDecision(at: updateReceiptURL(proposal.id), accepted: accepted)
        }
    }

    private func receiptURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".decision")
    }

    private func updateReceiptURL(_ id: UUID) -> URL {
        updatesDirectory.appendingPathComponent(id.uuidString + ".decision")
    }

    private func readDecision(at url: URL) throws -> String? {
        var info = stat()
        if Darwin.lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw MCPTeamLibrary.Failure.storageUnavailable }
            return nil
        }
        let data = try read(url, limit: 32)
        guard let status = String(data: data, encoding: .utf8), ["accepted", "rejected"].contains(status) else {
            throw MCPTeamLibrary.Failure.storageUnavailable
        }
        return status
    }

    private func writeDecision(at url: URL, accepted: Bool) throws {
        let requested = accepted ? "accepted" : "rejected"
        if let existing = try readDecision(at: url) {
            guard existing == requested else { throw MCPTeamLibrary.Failure.teamAlreadyExists }
            return
        }
        try Data(requested.utf8).write(to: url, options: .atomic)
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MCPTeamLibrary.Failure.storageUnavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit, let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw MCPTeamLibrary.Failure.storageUnavailable
        }
        return data
    }
}
