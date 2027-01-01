import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Validated access to the shared Events record format for local MCP automation, mirroring
/// `MCPTeamLibrary`: `list_events`, `get_event`, `create_event`, `update_event`, `add_guests` and
/// `remove_guests`. No caller-controlled filesystem paths are accepted; iCloud writes always go
/// through in-app review (`MCPEventReviewQueue`). Guest dedupe is `EventGuestBulkAdd`, the same
/// code path as paste import, so an agent batch behaves exactly like a pasted list.
///
/// Agents never write Known People links: no tool accepts `knownPersonID`.
nonisolated struct MCPEventLibrary: Sendable {
    static let didChangeNotification = "com.aagedal.photo-agent.events-changed"
    static let maximumGuestsPerCall = 2_000
    static let maximumGuestsPerEvent = 10_000
    static let maximumRecordBytes = 8_388_608
    static let maximumTextLength = 256
    static let maximumNoteLength = 1_000

    enum Failure: String, LocalizedError {
        case eventMutationsDisabled = "event_mutations_disabled"
        case cloudLibraryUnavailable = "cloud_library_unavailable"
        case invalidArguments = "invalid_arguments"
        case eventAlreadyExists = "event_already_exists"
        case eventNotFound = "event_not_found"
        case staleRevision = "stale_event_revision"
        case storageUnavailable = "event_storage_unavailable"
        case reviewQueueFull = "event_review_queue_full"
        case guestLimitExceeded = "event_guest_limit_exceeded"

        var errorDescription: String? {
            switch self {
            case .eventMutationsDisabled: "Enable local automation and Allow event creation and updates in Photo Agent Settings."
            case .cloudLibraryUnavailable: "Direct event writes require Events iCloud sync to be off; the cloud library was not modified."
            case .invalidArguments: "Supply a UUID eventID, a nonempty name (at most 256 characters), dates as yyyy-MM-dd (endDate on or after startDate, never without startDate), and guests as objects with name and optional role, affiliation, category and note. Unknown fields are refused."
            case .eventAlreadyExists: "This eventID already exists with different content or was deleted. Use update_event or add_guests for an existing event, or a new UUID to create another event."
            case .eventNotFound: "No event with that eventID exists in the Events library. Call list_events to inspect available events."
            case .staleRevision: "This event changed since you read it. Call get_event to fetch the latest revision before retrying."
            case .storageUnavailable: "The Events storage is unavailable or changed. Refresh and try again."
            case .reviewQueueFull: "Review pending event changes in Photo Agent before submitting more."
            case .guestLimitExceeded: "Send at most 2,000 guests per call; an event holds at most 10,000 guests."
            }
        }
    }

    let authorizationStore: MCPAuthorizationStore
    var resolveDirectory: @Sendable () throws -> URL = Self.localDirectory
    var resolveReadDirectory: (@Sendable () throws -> (url: URL, storage: String))? = nil
    var resolveReviewDirectory: @Sendable () throws -> URL = MCPEventReviewQueue.defaultDirectory
    var now: @Sendable () -> Date = { Date() }

    static func localDirectory() throws -> URL {
        let domain = MCPServerConstants.preferencesSuiteName as CFString
        guard CFPreferencesAppSynchronize(domain) else { throw Failure.storageUnavailable }
        let cloud = CFPreferencesCopyAppValue("events.iCloudEnabled" as CFString, domain)
        guard cloud == nil || (cloud as? Bool) == false else { throw Failure.cloudLibraryUnavailable }
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.storageUnavailable
        }
        return base.appendingPathComponent("Aagedal Photo Agent/Events/events", isDirectory: true)
    }

    static func iCloudReadDirectory() throws -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~aagedal~Aagedal-Photo-Agent/Documents/Events/events", isDirectory: true)
    }

    private func resolvedReadScope() throws -> (url: URL, storage: String) {
        if let resolveReadDirectory { return try resolveReadDirectory() }
        do {
            return (try resolveDirectory(), "local")
        } catch Failure.cloudLibraryUnavailable {
            return (try Self.iCloudReadDirectory(), "icloud")
        }
    }

    // MARK: - Tool Schemas

    private static func textSchema(_ description: String, maxLength: Int = maximumTextLength) -> MCPJSONValue {
        .object([
            "type": .string("string"), "minLength": .integer(1), "maxLength": .integer(Int64(maxLength)),
            "description": .string(description),
        ])
    }

    private static func nullableTextSchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .array([.string("string"), .string("null")]), "maxLength": .integer(Int64(maximumTextLength)),
            "description": .string(description),
        ])
    }

    private static let dayPattern = "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"

    private static func daySchema(_ description: String) -> MCPJSONValue {
        .object(["type": .string("string"), "pattern": .string(dayPattern), "description": .string(description)])
    }

    private static func nullableDaySchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .array([.string("string"), .string("null")]),
            "pattern": .string(dayPattern),
            "description": .string(description),
        ])
    }

    private static var eventIDSchema: MCPJSONValue {
        .object(["type": .string("string"), "format": .string("uuid"), "description": .string("UUID of the event from list_events.")])
    }

    private static var expectedRevisionSchema: MCPJSONValue {
        .object(["type": .string("string"), "description": .string("sha256 revision from list_events or get_event, guarding against concurrent edits.")])
    }

    private static var kindDescription: String {
        let builtIns = EventKind.builtIns.map(\.rawValue).joined(separator: ", ")
        return "Event type: one of \(builtIns), or any short custom label (for example \"Film Festival\"). The type is only a label."
    }

    static let guestKeys: Set<String> = ["name", "role", "affiliation", "category", "note"]

    private static var guestSchema: MCPJSONValue {
        .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array([.string("name")]),
            "properties": .object([
                "name": textSchema("The person's name exactly as printed on the guest list, without titles or roles (\"Anne Hathaway\", not \"Actress Anne Hathaway\")."),
                "role": textSchema("Title or role at this event, such as Nominee, Host, Director or Minister of Culture."),
                "affiliation": textSchema("Film, company, party, team or organisation they represent."),
                "category": textSchema("Optional grouping such as Cast, Jury, Politicians or VIP."),
                "note": textSchema("Optional private note for the photographer.", maxLength: maximumNoteLength),
            ]),
        ])
    }

    private static var guestsArraySchema: MCPJSONValue {
        .object([
            "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(maximumGuestsPerCall)),
            "items": guestSchema,
            "description": .string("Guests in list order, at most 2,000 per call. Copy names exactly as printed; put titles and roles in role, never in name."),
        ])
    }

    static var listProperties: [String: MCPJSONValue] {
        [
            "year": .object(["type": .string("integer"), "minimum": .integer(1900), "maximum": .integer(2200), "description": .string("Only events starting in this year.")]),
            "kind": .object(["type": .string("string"), "maxLength": .integer(64), "description": .string("Only events of this type (built-in value or custom label).")]),
            "when": .object(["type": .string("string"), "enum": .array([.string("upcoming"), .string("past"), .string("undated")]),
                             "description": .string("upcoming: today is on or before the last day; past: ended; undated: no dates.")]),
            "query": .object(["type": .string("string"), "maxLength": .integer(256), "description": .string("Case-insensitive text matched against event name, venue, city, type and guest names.")]),
        ]
    }

    static var getProperties: [String: MCPJSONValue] {
        ["eventID": eventIDSchema]
    }

    static var createProperties: [String: MCPJSONValue] {
        [
            "eventID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("Client-generated UUID; reuse the same ID and content when retrying.")]),
            "name": textSchema("Event name, for example \"Amanda 2027\"."),
            "kind": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(64), "description": .string(kindDescription)]),
            "startDate": daySchema("First day, yyyy-MM-dd."),
            "endDate": daySchema("Last day for multi-day events, yyyy-MM-dd. Requires startDate."),
            "venue": textSchema("Venue, for example \"Haugesund Theatre\"."),
            "city": textSchema("City."),
            "guests": guestsArraySchema,
        ]
    }

    static var updateProperties: [String: MCPJSONValue] {
        [
            "eventID": eventIDSchema,
            "expectedRevision": .object(["type": .string("string"), "description": .string("Required sha256 revision from get_event or list_events.")]),
            "name": textSchema("New event name."),
            "kind": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(64), "description": .string(kindDescription)]),
            "startDate": nullableDaySchema("First day, yyyy-MM-dd; null clears both dates."),
            "endDate": nullableDaySchema("Last day, yyyy-MM-dd; null makes it a one-day event."),
            "venue": nullableTextSchema("Venue; null clears it."),
            "city": nullableTextSchema("City; null clears it."),
        ]
    }

    static var addGuestsProperties: [String: MCPJSONValue] {
        [
            "eventID": eventIDSchema,
            "expectedRevision": expectedRevisionSchema,
            "guests": guestsArraySchema,
        ]
    }

    static var removeGuestsProperties: [String: MCPJSONValue] {
        [
            "eventID": eventIDSchema,
            "expectedRevision": expectedRevisionSchema,
            "guestIDs": .object([
                "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(maximumGuestsPerEvent)),
                "items": .object(["type": .string("string"), "format": .string("uuid")]),
                "description": .string("guestID values from get_event. Give either guestIDs or batchID."),
            ]),
            "batchID": .object(["type": .string("string"), "format": .string("uuid"),
                                "description": .string("batchID returned by add_guests or create_event: removes every guest that batch added (batch undo).")]),
        ]
    }

    // MARK: - Parsing

    private static func parseText(_ value: MCPJSONValue?, maxLength: Int = maximumTextLength) throws -> String {
        guard let raw = value?.stringValue else { throw Failure.invalidArguments }
        let cleaned = EventGuest.cleanedName(raw)
        guard !cleaned.isEmpty, raw.count <= maxLength, raw.utf8.count <= maxLength * 4,
              !cleaned.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.invalidArguments
        }
        return cleaned
    }

    /// nil: key absent. `.some(nil)`: JSON null (clear). Only allowed where `allowsNull`.
    private static func parseOptionalText(_ value: MCPJSONValue?, allowsNull: Bool, maxLength: Int = maximumTextLength) throws -> String?? {
        guard let value else { return nil }
        if case .null = value {
            guard allowsNull else { throw Failure.invalidArguments }
            return .some(nil)
        }
        return .some(try parseText(value, maxLength: maxLength))
    }

    private static func parseKind(_ value: MCPJSONValue?) throws -> EventKind? {
        guard let value else { return nil }
        let text = try parseText(value, maxLength: 64)
        return EventKind(userText: text)
    }

    private static func parseDay(_ value: MCPJSONValue) throws -> Date {
        guard let text = value.stringValue, text.utf8.count == 10,
              let date = EventDay.date(from: text) else { throw Failure.invalidArguments }
        return date
    }

    private static func parseOptionalDay(_ value: MCPJSONValue?, allowsNull: Bool) throws -> Date?? {
        guard let value else { return nil }
        if case .null = value {
            guard allowsNull else { throw Failure.invalidArguments }
            return .some(nil)
        }
        return .some(try parseDay(value))
    }

    private static func parseEventID(_ value: MCPJSONValue?) throws -> UUID {
        guard let text = value?.stringValue, let id = UUID(uuidString: text) else { throw Failure.invalidArguments }
        return id
    }

    private static func parseExpectedRevision(_ value: MCPJSONValue?) throws -> String? {
        guard let value else { return nil }
        guard let text = value.stringValue, !text.isEmpty, text.utf8.count <= 128 else { throw Failure.invalidArguments }
        return text
    }

    /// Guests in list order. Each row must have a name; unknown keys (including any Known People
    /// link) are refused rather than ignored.
    static func parseGuests(_ value: MCPJSONValue?) throws -> [EventGuestCandidate] {
        guard case .array(let rows) = value, !rows.isEmpty else { throw Failure.invalidArguments }
        guard rows.count <= maximumGuestsPerCall else { throw Failure.guestLimitExceeded }
        return try rows.map { row in
            guard let object = row.objectValue, Set(object.keys).isSubset(of: guestKeys) else {
                throw Failure.invalidArguments
            }
            func field(_ key: String, maxLength: Int = maximumTextLength) throws -> String? {
                guard let raw = object[key] else { return nil }
                if case .null = raw { return nil }
                return try parseText(raw, maxLength: maxLength)
            }
            return EventGuestCandidate(
                name: try parseText(object["name"]),
                role: try field("role"),
                affiliation: try field("affiliation"),
                category: try field("category"),
                note: try field("note", maxLength: maximumNoteLength)
            )
        }
    }

    // MARK: - Deterministic identity

    /// A UUID derived from `input`, so retries of the same request land on the same ID.
    static func deterministicUUID(_ input: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], (digest[6] & 0x0F) | 0x50, digest[7],
            (digest[8] & 0x3F) | 0x80, digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }

    static func canonicalGuestLines(_ candidates: [EventGuestCandidate]) -> [String] {
        candidates.map { candidate in
            [candidate.name, candidate.role ?? "", candidate.affiliation ?? "", candidate.category ?? "", candidate.note ?? ""]
                .joined(separator: "\u{1F}")
        }
    }

    /// The batch ID of an `add_guests` call: the event plus the exact cleaned guest rows. Re-sending
    /// the same batch yields the same ID (and, through the dedupe rules, adds nothing).
    static func batchID(eventID: UUID, candidates: [EventGuestCandidate]) -> UUID {
        deterministicUUID((["add_guests", eventID.uuidString.lowercased()] + canonicalGuestLines(candidates)).joined(separator: "\n"))
    }

    static func headerFingerprint(_ event: PhotoEvent) -> String {
        [
            event.name,
            event.kind.rawValue,
            event.startDate.map { EventDay.string(from: $0) } ?? "",
            event.endDate.map { EventDay.string(from: $0) } ?? "",
            event.venue ?? "",
            event.city ?? "",
        ].joined(separator: "\u{1F}")
    }

    static func contentFingerprint(_ event: PhotoEvent) -> String {
        ([event.id.uuidString.lowercased(), headerFingerprint(event)]
         + canonicalGuestLines(event.guests.map { EventGuestCandidate(copying: $0) })).joined(separator: "\n")
    }

    // MARK: - Read Operations

    func list(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(Self.listProperties.keys)) else { throw Failure.invalidArguments }

        var year: Int?
        if let raw = arguments["year"] {
            guard case .integer(let value) = raw, (1900...2200).contains(value) else { throw Failure.invalidArguments }
            year = Int(value)
        }
        let kind = try arguments["kind"].map { try Self.parseText($0, maxLength: 64) }.map { EventKind(userText: $0) }
        var when: String?
        if let raw = arguments["when"] {
            guard let text = raw.stringValue, ["upcoming", "past", "undated"].contains(text) else { throw Failure.invalidArguments }
            when = text
        }
        var query: String?
        if let raw = arguments["query"] {
            guard let text = raw.stringValue, text.count <= 256 else { throw Failure.invalidArguments }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            query = trimmed.isEmpty ? nil : trimmed
        }

        let today = now()
        let scope = try resolvedReadScope()
        let (records, undownloaded) = try readAllEvents(in: scope.url)
        var filtered = records.filter { entry in
            let event = entry.event
            if let year, event.year() != year { return false }
            if let kind, event.kind.rawValue.caseInsensitiveCompare(kind.rawValue) != .orderedSame { return false }
            switch when {
            case "upcoming": if event.isUpcoming(today: today) != true { return false }
            case "past": if event.isUpcoming(today: today) != false { return false }
            case "undated": if event.startDate != nil { return false }
            default: break
            }
            if let query {
                let haystack = [event.name, event.venue ?? "", event.city ?? "", event.kind.rawValue, event.kind.mcpEnglishName]
                    + event.guests.map(\.name)
                if !haystack.contains(where: { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }) {
                    return false
                }
            }
            return true
        }
        filtered.sort { lhs, rhs in
            switch (lhs.event.startDate, rhs.event.startDate) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.event.name.localizedCaseInsensitiveCompare(rhs.event.name) == .orderedAscending
            }
        }
        return [
            "events": .array(filtered.map { Self.summaryJSON($0.event, revision: $0.revision) }),
            "count": .integer(Int64(filtered.count)),
            "storage": .string(scope.storage),
            "eventMutationsEnabled": .bool(configuration.isEnabled && configuration.allowsEventMutations == true),
            "undownloadedCount": .integer(Int64(undownloaded)),
        ]
    }

    func get(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys) == ["eventID"] else { throw Failure.invalidArguments }
        let id = try Self.parseEventID(arguments["eventID"])
        let scope = try resolvedReadScope()
        let (event, revision) = try readSingleEvent(id: id, in: scope.url)
        return Self.detailJSON(event, revision: revision, storage: scope.storage)
    }

    // MARK: - Create

    private func requireMutations() throws -> MCPAuthorizationConfiguration {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsEventMutations == true else { throw Failure.eventMutationsDisabled }
        return configuration
    }

    /// Builds the event a `create_event` call describes. Initial guests go through the shared
    /// bulk-add path like any other agent batch.
    static func parseCreate(_ arguments: [String: MCPJSONValue], now: Date) throws -> (event: PhotoEvent, batchID: UUID?) {
        guard Set(arguments.keys).isSubset(of: Set(createProperties.keys)) else { throw Failure.invalidArguments }
        let id = try parseEventID(arguments["eventID"])
        let name = try parseText(arguments["name"])
        let kind = try parseKind(arguments["kind"]) ?? .other
        let start = try parseOptionalDay(arguments["startDate"], allowsNull: false) ?? nil
        let end = try parseOptionalDay(arguments["endDate"], allowsNull: false) ?? nil
        if let end {
            guard let start, end >= start else { throw Failure.invalidArguments }
        }
        let venue = try parseOptionalText(arguments["venue"], allowsNull: false) ?? nil
        let city = try parseOptionalText(arguments["city"], allowsNull: false) ?? nil
        var event = PhotoEvent(
            id: id, name: name, kind: kind,
            startDate: start, endDate: end == start ? nil : end,
            venue: venue, city: city,
            revision: 1, modifiedAt: now
        )
        var batch: UUID?
        if arguments["guests"] != nil {
            let candidates = try parseGuests(arguments["guests"])
            let batchID = batchID(eventID: id, candidates: candidates)
            let result = EventGuestBulkAdd.apply(candidates, to: [], provenance: .agent(batchID: batchID), needsReview: true, now: now)
            event.guests = result.guests
            batch = batchID
        }
        return (event, batch)
    }

    func create(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try requireMutations()
        let (event, batchID) = try Self.parseCreate(arguments, now: now())
        let reviewDirectory = try resolveReviewDirectory()
        let queue = MCPEventReviewQueue(directory: reviewDirectory)
        let proposal = MCPEventReviewProposal.create(event, batchID: batchID, submittedAt: now())

        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            // Already in the cloud library with the same content: nothing to review.
            if let existing = try? readSingleEvent(id: event.id, in: resolvedReadScope().url) {
                guard Self.contentFingerprint(existing.event) == Self.contentFingerprint(event) else { throw Failure.eventAlreadyExists }
                return Self.createResult(existing.event, created: false, revision: existing.revision, storage: "icloud", batchID: batchID)
            }
            return try queue.submit(proposal, authorizationStore: authorizationStore)
        }
        // Once queued, retries keep their manual-review lifecycle even if sync is switched off.
        if directory != reviewDirectory, queue.contains(proposal.id) {
            return try queue.submit(proposal, authorizationStore: authorizationStore)
        }

        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors = try Self.openDirectoryChain(directory, createIfMissing: true)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = event.id.uuidString + ".json"
        var info = stat()
        guard Darwin.fstatat(fd, event.id.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw Failure.eventAlreadyExists
        }
        if let bytes = Self.readRegularFile(named: filename, in: fd) {
            guard let saved = try? JSONDecoder().decode(PhotoEvent.self, from: bytes), saved.id == event.id else {
                throw Failure.storageUnavailable
            }
            guard Self.contentFingerprint(saved) == Self.contentFingerprint(event) else { throw Failure.eventAlreadyExists }
            try validate(configuration: configuration, directory: directory, descriptors: descriptors)
            return Self.createResult(saved, created: false, revision: Self.revision(for: bytes), storage: "local", batchID: batchID)
        }
        let encoded = try Self.encode(event)
        try Self.publish(encoded, as: filename, in: fd, replacing: false) {
            try validate(configuration: configuration, directory: directory, descriptors: descriptors)
        }
        Self.postChange()
        return Self.createResult(event, created: true, revision: Self.revision(for: encoded), storage: "local", batchID: batchID)
    }

    // MARK: - Update

    struct HeaderPatch: Codable, Equatable, Sendable {
        var name: String?
        var kind: String?
        /// Day strings; `clear…` set when the caller sent null.
        var startDate: String?
        var clearStartDate: Bool = false
        var endDate: String?
        var clearEndDate: Bool = false
        var venue: String?
        var clearVenue: Bool = false
        var city: String?
        var clearCity: Bool = false

        var fingerprint: String {
            [name ?? "", kind ?? "", startDate ?? "", clearStartDate ? "1" : "", endDate ?? "", clearEndDate ? "1" : "",
             venue ?? "", clearVenue ? "1" : "", city ?? "", clearCity ? "1" : ""].joined(separator: "\u{1F}")
        }

        /// The event with the patch applied; throws when the resulting dates are inconsistent.
        func applied(to event: PhotoEvent) throws -> PhotoEvent {
            var updated = event
            if let name { updated.name = name }
            if let kind { updated.kind = EventKind(userText: kind) }
            if clearStartDate {
                updated.startDate = nil
                updated.endDate = nil
            } else if let startDate {
                guard let date = EventDay.date(from: startDate) else { throw Failure.invalidArguments }
                updated.startDate = date
            }
            if clearEndDate {
                updated.endDate = nil
            } else if let endDate {
                guard let date = EventDay.date(from: endDate) else { throw Failure.invalidArguments }
                updated.endDate = date
            }
            if let end = updated.endDate {
                guard let start = updated.startDate, end >= start else { throw Failure.invalidArguments }
                if end == start { updated.endDate = nil }
            }
            if clearVenue { updated.venue = nil } else if let venue { updated.venue = venue }
            if clearCity { updated.city = nil } else if let city { updated.city = city }
            return updated
        }
    }

    static func parseUpdate(_ arguments: [String: MCPJSONValue]) throws -> (eventID: UUID, expectedRevision: String, patch: HeaderPatch) {
        guard Set(arguments.keys).isSubset(of: Set(updateProperties.keys)) else { throw Failure.invalidArguments }
        let id = try parseEventID(arguments["eventID"])
        guard let expected = try parseExpectedRevision(arguments["expectedRevision"]) else { throw Failure.invalidArguments }
        var patch = HeaderPatch()
        patch.name = try arguments["name"].map { try parseText($0) }
        patch.kind = try parseKind(arguments["kind"])?.rawValue
        switch try parseOptionalDay(arguments["startDate"], allowsNull: true) {
        case .none: break
        case .some(.none): patch.clearStartDate = true
        case .some(.some(let date)): patch.startDate = EventDay.string(from: date)
        }
        switch try parseOptionalDay(arguments["endDate"], allowsNull: true) {
        case .none: break
        case .some(.none): patch.clearEndDate = true
        case .some(.some(let date)): patch.endDate = EventDay.string(from: date)
        }
        switch try parseOptionalText(arguments["venue"], allowsNull: true) {
        case .none: break
        case .some(.none): patch.clearVenue = true
        case .some(.some(let text)): patch.venue = text
        }
        switch try parseOptionalText(arguments["city"], allowsNull: true) {
        case .none: break
        case .some(.none): patch.clearCity = true
        case .some(.some(let text)): patch.city = text
        }
        guard patch != HeaderPatch() else { throw Failure.invalidArguments }
        return (id, expected, patch)
    }

    func update(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try requireMutations()
        let (eventID, expected, patch) = try Self.parseUpdate(arguments)
        let queue = MCPEventReviewQueue(directory: try resolveReviewDirectory())

        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            let scope = try resolvedReadScope()
            let (current, revision) = try readSingleEvent(id: eventID, in: scope.url)
            let target = try patch.applied(to: current)
            let proposal = MCPEventReviewProposal.update(
                eventID: eventID, eventName: target.displayName, baseRevision: expected, patch: patch, submittedAt: now())
            if queue.contains(proposal.id) { return try queue.submit(proposal, authorizationStore: authorizationStore) }
            if expected != revision {
                guard Self.headerFingerprint(target) == Self.headerFingerprint(current) else { throw Failure.staleRevision }
                return Self.updateResult(current, updated: false, revision: revision, storage: scope.storage)
            }
            return try queue.submit(proposal, authorizationStore: authorizationStore)
        }

        let outcome = try mutateExisting(eventID: eventID, directory: directory, configuration: configuration) { current, revision in
            let target = try patch.applied(to: current)
            let unchanged = Self.headerFingerprint(target) == Self.headerFingerprint(current)
            if expected != revision {
                // A retry after the update already landed succeeds without another write.
                guard unchanged else { throw Failure.staleRevision }
                return nil
            }
            return unchanged ? nil : target
        }
        return Self.updateResult(outcome.event, updated: outcome.written, revision: outcome.revision, storage: "local")
    }

    // MARK: - Add guests

    func addGuests(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try requireMutations()
        guard Set(arguments.keys).isSubset(of: Set(Self.addGuestsProperties.keys)) else { throw Failure.invalidArguments }
        let eventID = try Self.parseEventID(arguments["eventID"])
        let expected = try Self.parseExpectedRevision(arguments["expectedRevision"])
        let candidates = try Self.parseGuests(arguments["guests"])
        let batchID = Self.batchID(eventID: eventID, candidates: candidates)
        let queue = MCPEventReviewQueue(directory: try resolveReviewDirectory())
        let timestamp = now()

        func applying(to current: PhotoEvent) throws -> EventGuestBulkAdd.Result {
            let result = EventGuestBulkAdd.apply(
                candidates, to: current.guests, provenance: .agent(batchID: batchID), needsReview: true, now: timestamp)
            guard result.guests.count <= Self.maximumGuestsPerEvent else { throw Failure.guestLimitExceeded }
            return result
        }

        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            let scope = try resolvedReadScope()
            let (current, revision) = try readSingleEvent(id: eventID, in: scope.url)
            let preview = try applying(to: current)
            let proposal = MCPEventReviewProposal.addGuests(
                eventID: eventID, eventName: current.displayName, baseRevision: expected ?? revision,
                batchID: batchID, guests: candidates.map(MCPEventGuestInput.init), submittedAt: timestamp)
            if queue.contains(proposal.id) {
                return Self.guestsResult(preview, event: current, revision: revision, storage: "app-managed",
                                         queueStatus: try queue.submit(proposal, authorizationStore: authorizationStore))
            }
            guard preview.changed else {
                return Self.guestsResult(preview, event: current, revision: revision, storage: scope.storage, queueStatus: nil)
            }
            if let expected, expected != revision { throw Failure.staleRevision }
            return Self.guestsResult(preview, event: current, revision: revision, storage: "app-managed",
                                     queueStatus: try queue.submit(proposal, authorizationStore: authorizationStore))
        }

        var result: EventGuestBulkAdd.Result?
        let outcome = try mutateExisting(eventID: eventID, directory: directory, configuration: configuration) { current, revision in
            let applied = try applying(to: current)
            result = applied
            guard applied.changed else { return nil }
            // A stale caller is refused unless the batch is already fully present (handled above).
            if let expected, expected != revision { throw Failure.staleRevision }
            var updated = current
            updated.guests = applied.guests
            return updated
        }
        return Self.guestsResult(result!, event: outcome.event, revision: outcome.revision, storage: "local", queueStatus: nil)
    }

    // MARK: - Remove guests

    enum RemovalSelector: Codable, Equatable, Sendable {
        case guestIDs([UUID])
        case batch(UUID)

        func matches(_ guest: EventGuest) -> Bool {
            switch self {
            case .guestIDs(let ids): ids.contains(guest.id)
            case .batch(let id): guest.provenance.batchID == id
            }
        }

        var fingerprint: String {
            switch self {
            case .guestIDs(let ids): "ids:" + ids.map { $0.uuidString.lowercased() }.sorted().joined(separator: ",")
            case .batch(let id): "batch:" + id.uuidString.lowercased()
            }
        }
    }

    static func parseRemoval(_ arguments: [String: MCPJSONValue]) throws -> (eventID: UUID, expectedRevision: String?, selector: RemovalSelector) {
        guard Set(arguments.keys).isSubset(of: Set(removeGuestsProperties.keys)) else { throw Failure.invalidArguments }
        let id = try parseEventID(arguments["eventID"])
        let expected = try parseExpectedRevision(arguments["expectedRevision"])
        switch (arguments["guestIDs"], arguments["batchID"]) {
        case (.some(let raw), nil):
            guard case .array(let items) = raw, !items.isEmpty, items.count <= maximumGuestsPerEvent else { throw Failure.invalidArguments }
            let ids = try items.map { item -> UUID in
                guard let text = item.stringValue, let uuid = UUID(uuidString: text) else { throw Failure.invalidArguments }
                return uuid
            }
            return (id, expected, .guestIDs(Array(Set(ids))))
        case (nil, .some(let raw)):
            guard let text = raw.stringValue, let batch = UUID(uuidString: text) else { throw Failure.invalidArguments }
            return (id, expected, .batch(batch))
        default:
            throw Failure.invalidArguments
        }
    }

    func removeGuests(arguments: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let configuration = try requireMutations()
        let (eventID, expected, selector) = try Self.parseRemoval(arguments)
        let queue = MCPEventReviewQueue(directory: try resolveReviewDirectory())

        let directory: URL
        do { directory = try resolveDirectory() }
        catch Failure.cloudLibraryUnavailable {
            let scope = try resolvedReadScope()
            let (current, revision) = try readSingleEvent(id: eventID, in: scope.url)
            let removing = current.guests.filter(selector.matches)
            let proposal = MCPEventReviewProposal.removeGuests(
                eventID: eventID, eventName: current.displayName, baseRevision: expected ?? revision,
                selector: selector, submittedAt: now())
            if queue.contains(proposal.id) {
                return Self.removalResult(current, removed: removing.count, revision: revision, storage: "app-managed",
                                          queueStatus: try queue.submit(proposal, authorizationStore: authorizationStore))
            }
            guard !removing.isEmpty else {
                return Self.removalResult(current, removed: 0, revision: revision, storage: scope.storage, queueStatus: nil)
            }
            if let expected, expected != revision { throw Failure.staleRevision }
            return Self.removalResult(current, removed: removing.count, revision: revision, storage: "app-managed",
                                      queueStatus: try queue.submit(proposal, authorizationStore: authorizationStore))
        }

        var removed = 0
        let outcome = try mutateExisting(eventID: eventID, directory: directory, configuration: configuration) { current, revision in
            let remaining = current.guests.filter { !selector.matches($0) }
            removed = current.guests.count - remaining.count
            guard removed > 0 else { return nil }
            if let expected, expected != revision { throw Failure.staleRevision }
            var updated = current
            updated.guests = remaining
            return updated
        }
        return Self.removalResult(outcome.event, removed: removed, revision: outcome.revision, storage: "local", queueStatus: nil)
    }

    // MARK: - Local read-modify-write

    /// Reads the event under a folder reservation, lets `body` return the new version (nil: no
    /// change), and replaces the record atomically. The stored `revision` counter is bumped like
    /// the app's own writes so its stale-write guard sees the change.
    private func mutateExisting(
        eventID: UUID,
        directory: URL,
        configuration: MCPAuthorizationConfiguration,
        body: (PhotoEvent, String) throws -> PhotoEvent?
    ) throws -> (event: PhotoEvent, revision: String, written: Bool) {
        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors = try Self.openDirectoryChain(directory, createIfMissing: false)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        var info = stat()
        guard Darwin.fstatat(fd, eventID.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw Failure.eventNotFound
        }
        let filename = eventID.uuidString + ".json"
        guard let bytes = Self.readRegularFile(named: filename, in: fd) else {
            throw errno == ENOENT ? Failure.eventNotFound : Failure.storageUnavailable
        }
        guard let current = try? JSONDecoder().decode(PhotoEvent.self, from: bytes), current.id == eventID else {
            throw Failure.storageUnavailable
        }
        let currentRevision = Self.revision(for: bytes)
        guard var updated = try body(current, currentRevision) else {
            try validate(configuration: configuration, directory: directory, descriptors: descriptors)
            return (current, currentRevision, false)
        }
        updated.revision = max(current.revision, updated.revision) + 1
        updated.modifiedAt = now()
        let encoded = try Self.encode(updated)
        try Self.publish(encoded, as: filename, in: fd, replacing: true) {
            try validate(configuration: configuration, directory: directory, descriptors: descriptors)
        }
        Self.postChange()
        return (updated, Self.revision(for: encoded), true)
    }

    // MARK: - Filesystem helpers

    static func openDirectoryChain(_ directory: URL, createIfMissing: Bool) throws -> [Int32] {
        do {
            return try MCPTeamLibrary.openNoFollowDirectoryChain(directory, createIfMissing: createIfMissing)
        } catch MCPTeamLibrary.Failure.teamNotFound {
            throw Failure.eventNotFound
        } catch {
            throw Failure.storageUnavailable
        }
    }

    static func validateDirectoryChain(_ directory: URL, descriptors: [Int32]) throws {
        do { try MCPTeamLibrary.validateDirectoryChain(directory, descriptors: descriptors) }
        catch { throw Failure.storageUnavailable }
    }

    private func validate(configuration: MCPAuthorizationConfiguration, directory: URL, descriptors: [Int32]) throws {
        guard try authorizationStore.load() == configuration, try resolveDirectory() == directory else {
            throw Failure.eventMutationsDisabled
        }
        try Self.validateDirectoryChain(directory, descriptors: descriptors)
    }

    static func encode(_ event: PhotoEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(event)
        guard data.count <= maximumRecordBytes else { throw Failure.guestLimitExceeded }
        return data
    }

    /// Writes `data` to a private temporary file and publishes it: `linkat` for a new record (never
    /// overwrites, even a racing writer), `renameat` to replace an existing one.
    static func publish(_ data: Data, as filename: String, in fd: Int32, replacing: Bool, validate: () throws -> Void) throws {
        let temporary = ".mcp-event-\(UUID().uuidString).tmp"
        let output = Darwin.openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.storageUnavailable }
        defer { _ = Darwin.unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try validate()
        if replacing {
            guard Darwin.renameat(fd, temporary, fd, filename) == 0 else { throw Failure.storageUnavailable }
        } else {
            guard Darwin.linkat(fd, temporary, fd, filename, 0) == 0 else {
                throw errno == EEXIST ? Failure.eventAlreadyExists : Failure.storageUnavailable
            }
            _ = Darwin.unlinkat(fd, temporary, 0)
        }
        _ = Darwin.fsync(fd)
    }

    static func postChange() {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(didChangeNotification), object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func readAllEvents(in directory: URL) throws -> (records: [(event: PhotoEvent, revision: String)], undownloaded: Int) {
        let descriptors: [Int32]
        do { descriptors = try Self.openDirectoryChain(directory, createIfMissing: false) }
        catch Failure.eventNotFound { return ([], 0) }
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let entries: [String]
        do { entries = try MCPTeamLibrary.directoryEntryNames(in: fd) }
        catch { throw Failure.storageUnavailable }

        var tombstoned = Set<UUID>()
        var undownloaded = 0
        for name in entries {
            if name.hasSuffix(".deleted"), let id = UUID(uuidString: String(name.dropLast(".deleted".count))) {
                tombstoned.insert(id)
            } else if name.hasPrefix("."), name.hasSuffix(".json.icloud") {
                undownloaded += 1
            }
        }
        let decoder = JSONDecoder()
        var results: [(PhotoEvent, String)] = []
        for name in entries where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(".json".count))), !tombstoned.contains(id),
                  let bytes = Self.readRegularFile(named: name, in: fd),
                  let event = try? decoder.decode(PhotoEvent.self, from: bytes), event.id == id else { continue }
            results.append((event, Self.revision(for: bytes)))
        }
        try Self.validateDirectoryChain(directory, descriptors: descriptors)
        return (results, undownloaded)
    }

    func readSingleEvent(id: UUID, in directory: URL) throws -> (event: PhotoEvent, revision: String) {
        let descriptors = try Self.openDirectoryChain(directory, createIfMissing: false)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        var info = stat()
        if Darwin.fstatat(fd, id.uuidString + ".deleted", &info, AT_SYMLINK_NOFOLLOW) == 0 { throw Failure.eventNotFound }
        guard errno == ENOENT else { throw Failure.storageUnavailable }
        guard let bytes = Self.readRegularFile(named: id.uuidString + ".json", in: fd) else {
            throw errno == ENOENT ? Failure.eventNotFound : Failure.storageUnavailable
        }
        guard let event = try? JSONDecoder().decode(PhotoEvent.self, from: bytes), event.id == id else {
            throw Failure.storageUnavailable
        }
        return (event, Self.revision(for: bytes))
    }

    /// nil with `errno` set (ENOENT when missing) when the file can't be read as a single-link
    /// regular file within the size limit.
    static func readRegularFile(named filename: String, in directoryFD: Int32) -> Data? {
        let fileFD = Darwin.openat(directoryFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fileFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size <= maximumRecordBytes,
              let bytes = try? handle.read(upToCount: maximumRecordBytes + 1), bytes.count <= maximumRecordBytes else {
            errno = EIO
            return nil
        }
        return bytes
    }

    static func revision(for data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - JSON

    private static func day(_ date: Date?) -> MCPJSONValue {
        date.map { .string(EventDay.string(from: $0)) } ?? .null
    }

    private static func optional(_ text: String?) -> MCPJSONValue {
        text.map(MCPJSONValue.string) ?? .null
    }

    static func sourceName(_ provenance: GuestProvenance) -> String {
        switch provenance {
        case .user: "user"
        case .paste: "paste"
        case .agent: "agent"
        case .copied: "copied"
        }
    }

    static func summaryJSON(_ event: PhotoEvent, revision: String) -> MCPJSONValue {
        .object([
            "eventID": .string(event.id.uuidString.lowercased()),
            "name": .string(event.name),
            "kind": .string(event.kind.rawValue),
            "startDate": day(event.startDate),
            "endDate": day(event.endDate),
            "venue": optional(event.venue),
            "city": optional(event.city),
            "guestCount": .integer(Int64(event.guests.count)),
            "guestsNeedingReview": .integer(Int64(event.guestsNeedingReview)),
            "updatedAt": .string(ISO8601DateFormatter().string(from: event.modifiedAt)),
            "revision": .string(revision),
        ])
    }

    static func detailJSON(_ event: PhotoEvent, revision: String, storage: String) -> [String: MCPJSONValue] {
        guard case .object(var object) = summaryJSON(event, revision: revision) else { return [:] }
        object["storage"] = .string(storage)
        object["guests"] = .array(event.guests.map { guest in
            var row: [String: MCPJSONValue] = [
                "guestID": .string(guest.id.uuidString.lowercased()),
                "name": .string(guest.name),
                "role": optional(guest.role),
                "affiliation": optional(guest.affiliation),
                "category": optional(guest.category),
                "note": optional(guest.note),
                "needsReview": .bool(guest.needsReview),
                "source": .string(sourceName(guest.provenance)),
                "hasLinkedFace": .bool(guest.knownPersonID != nil),
            ]
            if let batch = guest.provenance.batchID { row["batchID"] = .string(batch.uuidString.lowercased()) }
            return .object(row)
        })
        return object
    }

    private static func createResult(_ event: PhotoEvent, created: Bool, revision: String, storage: String, batchID: UUID?) -> [String: MCPJSONValue] {
        var object: [String: MCPJSONValue] = [
            "eventID": .string(event.id.uuidString.lowercased()),
            "name": .string(event.name),
            "guestCount": .integer(Int64(event.guests.count)),
            "created": .bool(created),
            "status": .string("applied"),
            "storage": .string(storage),
            "revision": .string(revision),
        ]
        if let batchID { object["batchID"] = .string(batchID.uuidString.lowercased()) }
        return object
    }

    private static func updateResult(_ event: PhotoEvent, updated: Bool, revision: String, storage: String) -> [String: MCPJSONValue] {
        guard case .object(var object) = summaryJSON(event, revision: revision) else { return [:] }
        object["updated"] = .bool(updated)
        object["status"] = .string("applied")
        object["storage"] = .string(storage)
        return object
    }

    private static func guestsResult(
        _ result: EventGuestBulkAdd.Result,
        event: PhotoEvent,
        revision: String,
        storage: String,
        queueStatus: [String: MCPJSONValue]?
    ) -> [String: MCPJSONValue] {
        let names = Dictionary(result.guests.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var object: [String: MCPJSONValue] = [
            "eventID": .string(event.id.uuidString.lowercased()),
            "batchID": .string(result.batchID?.uuidString.lowercased() ?? ""),
            "added": .integer(Int64(result.addedGuestIDs.count)),
            "merged": .integer(Int64(result.mergedGuestIDs.count)),
            "possibleDuplicates": .integer(Int64(result.possibleDuplicates.count)),
            "skipped": .integer(Int64(result.skippedRows.count)),
            "possibleDuplicateRows": .array(result.possibleDuplicates.map { duplicate in
                .object([
                    "row": .integer(Int64(duplicate.row)),
                    "name": .string(duplicate.name),
                    "similarTo": .string(names[duplicate.similarGuestID] ?? ""),
                ])
            }),
            "storage": .string(storage),
            "revision": .string(revision),
        ]
        if let queueStatus {
            for key in ["status", "proposalID", "nextAction"] { object[key] = queueStatus[key] }
            object["applied"] = .bool(queueStatus["status"] == .string("accepted"))
        } else {
            object["status"] = .string("applied")
            object["applied"] = .bool(true)
            object["guestCount"] = .integer(Int64(result.guests.count))
        }
        return object
    }

    private static func removalResult(_ event: PhotoEvent, removed: Int, revision: String, storage: String,
                                      queueStatus: [String: MCPJSONValue]?) -> [String: MCPJSONValue] {
        var object: [String: MCPJSONValue] = [
            "eventID": .string(event.id.uuidString.lowercased()),
            "removed": .integer(Int64(removed)),
            "guestCount": .integer(Int64(event.guests.count)),
            "storage": .string(storage),
            "revision": .string(revision),
        ]
        if let queueStatus {
            for key in ["status", "proposalID", "nextAction"] { object[key] = queueStatus[key] }
        } else {
            object["status"] = .string("applied")
        }
        return object
    }
}

extension EventKind {
    /// The untranslated name, for matching queries in the helper regardless of UI language.
    nonisolated var mcpEnglishName: String {
        switch self {
        case .redCarpet: "Red Carpet"
        case .premiere: "Premiere"
        case .awards: "Awards"
        case .gala: "Gala"
        case .festival: "Festival"
        case .political: "Political"
        case .other: "Other"
        case .custom(let text): text
        }
    }
}

// MARK: - Review queue

/// One guest row as an agent sent it, kept in a proposal until the user decides.
nonisolated struct MCPEventGuestInput: Codable, Equatable, Sendable {
    var name: String
    var role: String?
    var affiliation: String?
    var category: String?
    var note: String?

    init(_ candidate: EventGuestCandidate) {
        name = candidate.name
        role = candidate.role
        affiliation = candidate.affiliation
        category = candidate.category
        note = candidate.note
    }

    var candidate: EventGuestCandidate {
        EventGuestCandidate(name: name, role: role, affiliation: affiliation, category: category, note: note)
    }
}

/// A queued MCP change to the iCloud Events library, awaiting an in-app decision. Changes are
/// stored as operations, not whole events, so approving one applies it to the event as it is
/// then (guests added meanwhile are kept, and dedupe runs against the current list).
nonisolated struct MCPEventReviewProposal: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case create
        case update
        case addGuests
        case removeGuests
    }

    let id: UUID
    let kind: Kind
    let eventID: UUID
    let eventName: String
    let baseRevision: String?
    let submittedAt: Date
    /// `create`: the complete event (agent guests already flagged for review).
    var event: PhotoEvent?
    /// `update`: header fields to change.
    var patch: MCPEventLibrary.HeaderPatch?
    /// `addGuests` / `create`: the batch the guests belong to.
    var batchID: UUID?
    var guests: [MCPEventGuestInput]?
    /// `removeGuests`.
    var removal: MCPEventLibrary.RemovalSelector?
    /// Canonical content, compared when a retry lands on an existing proposal.
    let fingerprint: String

    static func create(_ event: PhotoEvent, batchID: UUID?, submittedAt: Date) -> MCPEventReviewProposal {
        MCPEventReviewProposal(
            id: event.id, kind: .create, eventID: event.id, eventName: event.displayName, baseRevision: nil,
            submittedAt: submittedAt, event: event, batchID: batchID,
            fingerprint: "create\n" + MCPEventLibrary.contentFingerprint(event))
    }

    static func update(eventID: UUID, eventName: String, baseRevision: String, patch: MCPEventLibrary.HeaderPatch,
                       submittedAt: Date) -> MCPEventReviewProposal {
        let fingerprint = ["update", eventID.uuidString.lowercased(), baseRevision, patch.fingerprint].joined(separator: "\n")
        return MCPEventReviewProposal(
            id: MCPEventLibrary.deterministicUUID(fingerprint), kind: .update, eventID: eventID, eventName: eventName,
            baseRevision: baseRevision, submittedAt: submittedAt, patch: patch, fingerprint: fingerprint)
    }

    static func addGuests(eventID: UUID, eventName: String, baseRevision: String, batchID: UUID,
                          guests: [MCPEventGuestInput], submittedAt: Date) -> MCPEventReviewProposal {
        // The batch ID already covers the event and the exact rows; it doubles as the proposal ID.
        MCPEventReviewProposal(
            id: batchID, kind: .addGuests, eventID: eventID, eventName: eventName, baseRevision: baseRevision,
            submittedAt: submittedAt, batchID: batchID, guests: guests,
            fingerprint: "addGuests\n" + batchID.uuidString.lowercased())
    }

    static func removeGuests(eventID: UUID, eventName: String, baseRevision: String,
                             selector: MCPEventLibrary.RemovalSelector, submittedAt: Date) -> MCPEventReviewProposal {
        let fingerprint = ["removeGuests", eventID.uuidString.lowercased(), selector.fingerprint].joined(separator: "\n")
        return MCPEventReviewProposal(
            id: MCPEventLibrary.deterministicUUID(fingerprint), kind: .removeGuests, eventID: eventID, eventName: eventName,
            baseRevision: baseRevision, submittedAt: submittedAt, removal: selector, fingerprint: fingerprint)
    }

    /// Only the app may hold Known People links; a proposal carrying one is refused.
    var isWellFormed: Bool {
        switch kind {
        case .create:
            guard let event, event.id == eventID, id == eventID else { return false }
            return event.guests.allSatisfy { $0.knownPersonID == nil }
                && event.guests.count <= MCPEventLibrary.maximumGuestsPerEvent
        case .update: return patch != nil
        case .addGuests:
            guard let guests, batchID == id else { return false }
            return !guests.isEmpty && guests.count <= MCPEventLibrary.maximumGuestsPerCall
        case .removeGuests: return removal != nil
        }
    }
}

/// Local, immutable requests awaiting an in-app decision. The helper never touches iCloud.
nonisolated struct MCPEventReviewQueue: Sendable {
    let directory: URL
    static let maximumPending = 256

    static func defaultDirectory() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw MCPEventLibrary.Failure.storageUnavailable
        }
        return base.appendingPathComponent("Aagedal Photo Agent/Automation/EventImports", isDirectory: true)
    }

    func contains(_ id: UUID) -> Bool {
        var info = stat()
        return Darwin.lstat(directory.appendingPathComponent(id.uuidString + ".json").path, &info) == 0
    }

    /// Queues `proposal` (or finds the identical one already queued) and reports its status.
    func submit(_ proposal: MCPEventReviewProposal, authorizationStore: MCPAuthorizationStore) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsEventMutations == true else {
            throw MCPEventLibrary.Failure.eventMutationsDisabled
        }
        let reservation = try MCPProcessReservation.acquireFolder(directory)
        defer { reservation.release() }
        let descriptors = try MCPEventLibrary.openDirectoryChain(directory, createIfMissing: true)
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        let fd = descriptors.last!
        let filename = proposal.id.uuidString + ".json"

        if let bytes = MCPEventLibrary.readRegularFile(named: filename, in: fd) {
            guard let saved = try? JSONDecoder().decode(MCPEventReviewProposal.self, from: bytes),
                  saved.id == proposal.id, saved.kind == proposal.kind else {
                throw MCPEventLibrary.Failure.storageUnavailable
            }
            guard saved.fingerprint == proposal.fingerprint else { throw MCPEventLibrary.Failure.eventAlreadyExists }
        } else {
            guard errno == ENOENT else { throw MCPEventLibrary.Failure.storageUnavailable }
            let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            var pending = 0
            for entry in entries where entry.pathExtension == "json" {
                if let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent), try decision(for: id) == nil {
                    pending += 1
                }
                guard pending < Self.maximumPending else { throw MCPEventLibrary.Failure.reviewQueueFull }
            }
            let data = try JSONEncoder().encode(proposal)
            try MCPEventLibrary.publish(data, as: filename, in: fd, replacing: false) {
                guard try authorizationStore.load() == configuration else { throw MCPEventLibrary.Failure.eventMutationsDisabled }
                try MCPEventLibrary.validateDirectoryChain(directory, descriptors: descriptors)
            }
        }
        let status = try decision(for: proposal.id) ?? "awaiting_confirmation"
        return [
            "eventID": .string(proposal.eventID.uuidString.lowercased()),
            "proposalID": .string(proposal.id.uuidString.lowercased()),
            "name": .string(proposal.eventName),
            "status": .string(status),
            "created": .bool(proposal.kind == .create && status == "accepted"),
            "storage": .string("app-managed"),
            "nextAction": .string(status == "awaiting_confirmation"
                ? "Events iCloud sync is on, so this change waits for review: open Events in Photo Agent, choose Review Changes and click Apply. Retry this call with the same arguments to check the outcome."
                : "This request has already been reviewed in Photo Agent."),
        ]
    }

    func pendingProposals() throws -> [MCPEventReviewProposal] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var proposals: [MCPEventReviewProposal] = []
        for entry in entries where entry.pathExtension == "json" {
            guard let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  try decision(for: id) == nil else { continue }
            guard proposals.count < Self.maximumPending * 2 else { throw MCPEventLibrary.Failure.storageUnavailable }
            let data = try read(entry, limit: MCPEventLibrary.maximumRecordBytes)
            let proposal = try JSONDecoder().decode(MCPEventReviewProposal.self, from: data)
            guard proposal.id == id, proposal.isWellFormed else { throw MCPEventLibrary.Failure.invalidArguments }
            proposals.append(proposal)
        }
        return proposals.sorted { $0.submittedAt < $1.submittedAt }
    }

    func decision(for id: UUID) throws -> String? {
        let url = directory.appendingPathComponent(id.uuidString + ".decision")
        var info = stat()
        if Darwin.lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw MCPEventLibrary.Failure.storageUnavailable }
            return nil
        }
        let data = try read(url, limit: 32)
        guard let status = String(data: data, encoding: .utf8), ["accepted", "rejected"].contains(status) else {
            throw MCPEventLibrary.Failure.storageUnavailable
        }
        return status
    }

    /// Called only by the app following a local UI decision, never exposed as an MCP tool.
    func finish(_ proposal: MCPEventReviewProposal, accepted: Bool) throws {
        let requested = accepted ? "accepted" : "rejected"
        if let existing = try decision(for: proposal.id) {
            guard existing == requested else { throw MCPEventLibrary.Failure.eventAlreadyExists }
            return
        }
        try Data(requested.utf8).write(to: directory.appendingPathComponent(proposal.id.uuidString + ".decision"), options: .atomic)
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MCPEventLibrary.Failure.storageUnavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit, let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw MCPEventLibrary.Failure.storageUnavailable
        }
        return data
    }
}
