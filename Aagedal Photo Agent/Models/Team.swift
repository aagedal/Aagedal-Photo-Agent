import Foundation

nonisolated extension TeamKitColor {
    /// Bridge to the colour type used by detection/clustering.
    var colorRGB: ColorRGB { ColorRGB(r: r, g: g, b: b) }

    init(_ color: ColorRGB) {
        self.r = color.r
        self.g = color.g
        self.b = color.b
    }
}

nonisolated extension Team {
    /// All configured kit colours (primary, secondary, goalkeeper), used to match a sampled
    /// jersey colour to this team regardless of which kit they wore.
    var kitColors: [ColorRGB] {
        [primaryColor.colorRGB, secondaryColor?.colorRGB, goalkeeperColor?.colorRGB].compactMap { $0 }
    }
}

/// Deterministic parser shared by the team-sheet/startlist Paste and File import paths.
/// Imported rows merge by number, preserving a previously confirmed Known-People link when only
/// the display name changes. Invalid/header rows are ignored and the result is number-sorted.
nonisolated enum RosterTextImporter {
    static func merge(_ text: String, into existing: [RosterPlayer]) -> [RosterPlayer] {
        var byNumber = Dictionary(
            existing.map { ($0.number, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let normalizedText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        for line in normalizedText.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let firstSep = trimmed.firstIndex(where: { $0 == " " || $0 == "," || $0 == "\t" }) else {
                continue
            }
            let separators = CharacterSet(charactersIn: " ,\t")
            let numberPart = trimmed[..<firstSep].trimmingCharacters(in: separators)
            let namePart = trimmed[firstSep...].trimmingCharacters(in: separators)
            guard let number = Int(numberPart), (0...9999).contains(number), !namePart.isEmpty else {
                continue
            }
            if var player = byNumber[number] {
                player.playerName = namePart
                byNumber[number] = player
            } else {
                byNumber[number] = RosterPlayer(number: number, playerName: namePart)
            }
        }
        return byNumber.values.sorted { ($0.number, $0.playerName) < ($1.number, $1.playerName) }
    }
}

/// Supplies the trusted value for the Sports `(number)` / `{number}` caption token.
/// Raw OCR suggestions are deliberately excluded: only confirmed number claims, explicit manual
/// assignments, or an identified face mapped through the current roster may contribute.
nonisolated enum SportsCaptionNumberResolver {
    static func value(
        for imageURL: URL,
        faceData: FolderFaceData?,
        match: MatchRoster?
    ) -> String {
        guard let faceData else { return "" }
        let target = imageURL.standardizedFileURL
        var numbers = Set<Int>()

        for detection in faceData.numberDetections ?? [] {
            guard detection.imageURL.standardizedFileURL == target,
                  detection.effectiveClaimState == .confirmed else { continue }
            numbers.insert(detection.number)
        }

        let groupsByID = Dictionary(uniqueKeysWithValues: faceData.groups.map { ($0.id, $0) })
        let groupsInImage = Set(faceData.faces.compactMap { face -> UUID? in
            guard face.imageURL.standardizedFileURL == target else { return nil }
            return face.groupID
        })
        let roster = [match?.homeTeamSnapshot, match?.awayTeamSnapshot]
            .compactMap { $0 }
            .flatMap(\.roster)

        for groupID in groupsInImage {
            guard let group = groupsByID[groupID], !group.isExcludedFromPersonShown else { continue }
            if let manual = group.manualNumber {
                numbers.insert(manual)
                continue
            }
            if let personID = group.knownPersonID,
               let player = roster.first(where: { $0.knownPersonID == personID }) {
                numbers.insert(player.number)
                continue
            }
            let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { continue }
            let matching = roster.filter {
                $0.playerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(name) == .orderedSame
            }
            if matching.count == 1, let player = matching.first {
                numbers.insert(player.number)
            }
        }

        return numbers.sorted().map(String.init).joined(separator: ", ")
    }
}

/// Portable JSON envelope for sharing one or more teams between Photo Agent installations.
/// Personal face links (`knownPersonID`) are stripped on export and ignored on import so
/// colleagues never receive broken UUIDs from another user's Known People database.
nonisolated struct TeamLibraryBundle: Codable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let exportedAt: Date
    let teams: [Team]

    enum BundleError: LocalizedError, Equatable {
        case unsupportedSchemaVersion(Int)
        case invalidFormat
        case emptyBundle

        var errorDescription: String? {
            switch self {
            case .unsupportedSchemaVersion(let version):
                String(localized: "This teams file uses a newer format (version \(version)) than this version of Photo Agent supports.")
            case .invalidFormat:
                String(localized: "The selected file is not a valid Photo Agent teams export.")
            case .emptyBundle:
                String(localized: "The selected file does not contain any teams.")
            }
        }
    }

    enum ImportConflictStrategy: String, CaseIterable, Identifiable, Sendable {
        case updateExistingPreservingFaces
        case skipExisting
        case importAsNewCopies

        var id: String { rawValue }

        var title: String {
            switch self {
            case .updateExistingPreservingFaces: String(localized: "Update existing (keep face links)")
            case .skipExisting: String(localized: "Skip existing teams")
            case .importAsNewCopies: String(localized: "Import as new copies")
            }
        }
    }

    /// Strips local Known People face links and normalizes roster order for portable sharing.
    static func sanitizedForSharing(_ team: Team) -> Team {
        let portableRoster = team.roster
            .sorted { ($0.number, $0.playerName) < ($1.number, $1.playerName) }
            .map { RosterPlayer(id: $0.id, number: $0.number, playerName: $0.playerName, knownPersonID: nil) }
        return Team(
            id: team.id,
            name: team.name,
            primaryColor: team.primaryColor,
            secondaryColor: team.secondaryColor,
            goalkeeperColor: team.goalkeeperColor,
            sport: team.effectiveSport,
            category: team.category,
            taggingKey: team.effectiveTaggingKey,
            roster: portableRoster,
            staff: team.staff,
            emblem: team.emblem,
            createdAt: team.createdAt,
            updatedAt: team.updatedAt
        )
    }

    static func exportData(for teams: [Team], exportedAt: Date = Date()) throws -> Data {
        let sorted = teams
            .map(sanitizedForSharing)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let bundle = TeamLibraryBundle(
            schemaVersion: currentSchemaVersion,
            exportedAt: exportedAt,
            teams: sorted
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(bundle)
    }

    /// Decodes a `TeamLibraryBundle`, a bare `[Team]` array, or a single `Team` JSON file.
    /// Supports both ISO-8601 dates (bundle export) and default Foundation dates (raw team JSON files).
    static func decodeTeams(from data: Data) throws -> [Team] {
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let defaultDecoder = JSONDecoder()

        for decoder in [isoDecoder, defaultDecoder] {
            if let bundle = try? decoder.decode(TeamLibraryBundle.self, from: data) {
                guard bundle.schemaVersion <= currentSchemaVersion else {
                    throw BundleError.unsupportedSchemaVersion(bundle.schemaVersion)
                }
                let sanitized = deduplicated(bundle.teams.map(sanitizedForSharing))
                guard !sanitized.isEmpty else { throw BundleError.emptyBundle }
                return sanitized
            }
        }
        for decoder in [isoDecoder, defaultDecoder] {
            if let array = try? decoder.decode([Team].self, from: data) {
                let sanitized = deduplicated(array.map(sanitizedForSharing))
                guard !sanitized.isEmpty else { throw BundleError.emptyBundle }
                return sanitized
            }
        }
        for decoder in [isoDecoder, defaultDecoder] {
            if let single = try? decoder.decode(Team.self, from: data) {
                return [sanitizedForSharing(single)]
            }
        }
        throw BundleError.invalidFormat
    }

    /// Finds an existing library team that matches `incoming` either by UUID or by
    /// case-insensitive `(name, effectiveSport)` when the name is non-empty.
    static func matchingExistingTeam(for incoming: Team, in existing: [Team]) -> Team? {
        if let exact = existing.first(where: { $0.id == incoming.id }) {
            return exact
        }
        let normalizedName = incoming.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return nil }
        return existing.first {
            $0.effectiveSport == incoming.effectiveSport
                // "Norge" women and "Norge" men are different teams; unset matches either.
                && ($0.category == nil || incoming.category == nil || $0.category == incoming.category)
                && $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(normalizedName) == .orderedSame
        }
    }

    /// Produces the final list of `Team` records to upsert into `RosterStore` according to `strategy`.
    static func prepareImport(
        _ incoming: [Team],
        existing: [Team],
        strategy: ImportConflictStrategy,
        now: Date = Date()
    ) -> [Team] {
        var workingExisting = existing
        var toUpsert: [Team] = []

        for raw in incoming {
            let clean = sanitizedForSharing(raw)
            let match = matchingExistingTeam(for: clean, in: workingExisting)
            switch strategy {
            case .skipExisting:
                if match != nil { continue }
                let ready = Team(
                    id: clean.id,
                    name: clean.name,
                    primaryColor: clean.primaryColor,
                    secondaryColor: clean.secondaryColor,
                    goalkeeperColor: clean.goalkeeperColor,
                    sport: clean.effectiveSport,
                    category: clean.category,
                    taggingKey: clean.effectiveTaggingKey,
                    roster: clean.roster,
                    staff: clean.staff,
                    emblem: clean.emblem,
                    createdAt: clean.createdAt,
                    updatedAt: now
                )
                toUpsert.append(ready)
                workingExisting.append(ready)

            case .updateExistingPreservingFaces:
                if let match {
                    let mergedRoster = Team.preservingFaceLinks(in: clean.roster, from: match.roster)
                    let updated = Team(
                        id: match.id,
                        name: clean.name,
                        primaryColor: clean.primaryColor,
                        secondaryColor: clean.secondaryColor,
                        goalkeeperColor: clean.goalkeeperColor,
                        sport: clean.effectiveSport,
                        category: clean.category ?? match.category,
                        taggingKey: clean.effectiveTaggingKey ?? match.effectiveTaggingKey,
                        roster: mergedRoster,
                        staff: clean.staff ?? match.staff,
                        emblem: clean.emblem ?? match.emblem,
                        createdAt: match.createdAt,
                        updatedAt: now
                    )
                    if let upsertIndex = toUpsert.firstIndex(where: { $0.id == match.id }) {
                        toUpsert[upsertIndex] = updated
                    } else {
                        toUpsert.append(updated)
                    }
                    if let idx = workingExisting.firstIndex(where: { $0.id == match.id }) {
                        workingExisting[idx] = updated
                    }
                } else {
                    let ready = Team(
                        id: clean.id,
                        name: clean.name,
                        primaryColor: clean.primaryColor,
                        secondaryColor: clean.secondaryColor,
                        goalkeeperColor: clean.goalkeeperColor,
                        sport: clean.effectiveSport,
                        category: clean.category,
                        taggingKey: clean.effectiveTaggingKey,
                        roster: clean.roster,
                        staff: clean.staff,
                        emblem: clean.emblem,
                        createdAt: clean.createdAt,
                        updatedAt: now
                    )
                    toUpsert.append(ready)
                    workingExisting.append(ready)
                }

            case .importAsNewCopies:
                let needsNewID = match != nil
                let copyRoster = needsNewID
                    ? clean.roster.map { RosterPlayer(id: UUID(), number: $0.number, playerName: $0.playerName, knownPersonID: nil) }
                    : clean.roster
                let ready = Team(
                    id: needsNewID ? UUID() : clean.id,
                    name: clean.name,
                    primaryColor: clean.primaryColor,
                    secondaryColor: clean.secondaryColor,
                    goalkeeperColor: clean.goalkeeperColor,
                    sport: clean.effectiveSport,
                    category: clean.category,
                    taggingKey: clean.effectiveTaggingKey,
                    roster: copyRoster,
                    staff: clean.staff,
                    emblem: clean.emblem,
                    createdAt: needsNewID ? now : clean.createdAt,
                    updatedAt: now
                )
                toUpsert.append(ready)
                workingExisting.append(ready)
            }
        }
        return toUpsert
    }

    static func deduplicated(_ teams: [Team]) -> [Team] {
        var byID: [UUID: Team] = [:]
        var order: [UUID] = []
        for team in teams {
            if let existing = byID[team.id] {
                if team.updatedAt >= existing.updatedAt {
                    byID[team.id] = team
                }
            } else {
                byID[team.id] = team
                order.append(team.id)
            }
        }
        return order.compactMap { byID[$0] }
    }
}
