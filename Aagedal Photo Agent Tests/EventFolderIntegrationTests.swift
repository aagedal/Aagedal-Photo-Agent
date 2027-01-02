import Foundation
import Testing
@testable import Aagedal_Photo_Agent

// Events & Guest Lists, phases 2–6: the folder's guest list as a priority source, mission links,
// caption variables, coverage, date suggestions and CSV import.

@Suite("Event guest lists in folders")
struct EventFolderIntegrationTests {
    private func event(
        name: String = "Amanda 2027",
        guests: [EventGuest],
        start: String? = "2027-08-20",
        end: String? = nil,
        venue: String? = nil,
        city: String? = nil
    ) -> PhotoEvent {
        PhotoEvent(
            name: name,
            kind: .awards,
            startDate: start.flatMap { EventDay.date(from: $0) },
            endDate: end.flatMap { EventDay.date(from: $0) },
            venue: venue,
            city: city,
            guests: guests
        )
    }

    // MARK: Priority merge

    @Test("Guests come after mission people and before roster players, named once")
    func mergeOrder() {
        let linked = UUID()
        let guests = [
            EventGuest(name: "Ada Nilsen", role: "Nominee"),
            EventGuest(name: "per hansen"),            // same person as the mission's "Per Hansen"
            EventGuest(name: "Kari Nordmann", knownPersonID: linked),
        ]
        let slots = FolderPrioritizedPeopleMerger.slots(
            missionPeople: [MissionPerson(name: "Per Hansen")],
            matchRoster: nil,
            eventGuests: guests,
            eventName: "Amanda 2027"
        )
        #expect(slots.map(\.person.name) == ["Per Hansen", "Ada Nilsen", "Kari Nordmann"])
        #expect(slots.map(\.slotNumber) == [1, 2, 3])
        // Badge: the guest's role, else the event's name.
        #expect(slots[1].badge == "Nominee")
        #expect(slots[2].badge == "Amanda 2027")
        // A Known People link rides along, so matching prefers the guest.
        #expect(slots[2].person.knownPersonID == linked)
        #expect(slots[1].shortcutCodes == ["2"])
    }

    @Test("Without guests the merge is unchanged")
    func mergeWithoutGuests() {
        let people = [MissionPerson(name: "A"), MissionPerson(name: "B")]
        let before = FolderPrioritizedPeopleMerger.slots(missionPeople: people, matchRoster: nil)
        let after = FolderPrioritizedPeopleMerger.slots(missionPeople: people, matchRoster: nil, eventGuests: [], eventName: "X")
        #expect(before == after)
    }

    // MARK: Which event applies

    @Test("A folder's own setup wins over the mission's event; a deleted mission event drops out")
    func resolverPrecedence() {
        let own = event(name: "Own", guests: [])
        let mission = event(name: "Mission", guests: [])
        let setup = FolderEventSetup(folderURL: URL(fileURLWithPath: "/tmp/f"), event: own)
        #expect(FolderEventResolver.event(setup: setup, missionEventID: mission.id, library: [own, mission])?.name == "Own")
        #expect(FolderEventResolver.event(setup: nil, missionEventID: mission.id, library: [own, mission])?.name == "Mission")
        #expect(FolderEventResolver.event(setup: nil, missionEventID: mission.id, library: [own]) == nil)
        #expect(FolderEventResolver.event(setup: nil, missionEventID: nil, library: [own]) == nil)
    }

    @Test("The setup reads the live event, or its snapshot once the event is deleted")
    func setupSnapshotFallback() {
        var live = event(name: "Amanda 2027", guests: [EventGuest(name: "Ada")])
        let setup = FolderEventSetup(folderURL: URL(fileURLWithPath: "/tmp/f"), event: live)
        live.guests.append(EventGuest(name: "Bo"))
        #expect(setup.resolvedEvent(in: [live]).guests.count == 2)
        #expect(setup.resolvedEvent(in: []).guests.map(\.name) == ["Ada"])
    }

    @Test("Folder setup saves, loads, is inherited by RAW/JPEG subfolders, and removes")
    func setupServiceRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventSetup-\(UUID().uuidString)", isDirectory: true)
        let raw = root.appendingPathComponent("RAW", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let service = FolderEventSetupService()
        let saved = FolderEventSetup(folderURL: root, event: event(guests: [EventGuest(name: "Ada")]))
        try await service.save(saved)
        #expect(await service.load(for: root) == saved)
        #expect(await service.loadWithOwnerFolder(for: raw) == saved)
        #expect(await service.load(for: raw) == nil)
        try await service.remove(for: root)
        #expect(await service.load(for: root) == nil)
    }

    // MARK: Missions

    @Test("Missions and folder contexts carry the event id, and older files still decode")
    func missionEventIDCodec() throws {
        let eventID = UUID()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let mission = PlannedMission(title: "Gala", startDate: start, endDate: start.addingTimeInterval(3600), eventID: eventID)
        let data = try JSONEncoder().encode(mission)
        #expect(try JSONDecoder().decode(PlannedMission.self, from: data).eventID == eventID)
        #expect(mission.makeFolderContext().eventID == eventID)

        // A mission written before events existed.
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "eventID")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(PlannedMission.self, from: legacy).eventID == nil)

        let context = mission.makeFolderContext()
        let contextData = try JSONEncoder().encode(context)
        #expect(try JSONDecoder().decode(FolderMissionContext.self, from: contextData).eventID == eventID)
        var contextObject = try #require(JSONSerialization.jsonObject(with: contextData) as? [String: Any])
        contextObject.removeValue(forKey: "eventID")
        let legacyContext = try JSONSerialization.data(withJSONObject: contextObject)
        #expect(try JSONDecoder().decode(FolderMissionContext.self, from: legacyContext).eventID == nil)
    }

    @Test("Copying a mission keeps its event")
    func missionCopyKeepsEvent() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let mission = PlannedMission(title: "Gala", startDate: start, endDate: start.addingTimeInterval(3600), eventID: UUID())
        #expect(PlanningMissionActions.copied(mission, byDays: 1).eventID == mission.eventID)
    }

    // MARK: Caption variables

    @Test("Event variables resolve from the guest list and the photo's Person Shown")
    func captionVariables() {
        let amanda = event(
            guests: [
                EventGuest(name: "Ada Nilsen", role: "Nominee", affiliation: "Film X"),
                EventGuest(name: "Bo Berg", role: "Presenter", affiliation: "NRK"),
                EventGuest(name: "Cy Dahl", role: "Nominee"),
            ],
            venue: "Haugesund Theatre",
            city: "Haugesund"
        )
        let values = EventCaptionVariables(event: amanda, personShown: ["cy dahl", "Ada Nilsen", "Someone Else"])
        #expect(values.value(for: "{event}") == "Amanda 2027")
        #expect(values.value(for: "{eventVenue}") == "Haugesund Theatre, Haugesund")
        // Person Shown order; a repeated role appears once.
        #expect(values.value(for: "{guestRole}") == "Nominee")
        #expect(values.value(for: "{guestAffiliation}") == "Film X")
        #expect(values.value(for: "{unknown}") == nil)

        let none = EventCaptionVariables(event: nil, personShown: ["Ada Nilsen"])
        #expect(none == .empty)
        #expect(none.value(for: "{event}") == "")
    }

    @Test("Event tokens ride along with the match variables everywhere those resolve")
    func captionVariablesIntegration() {
        let amanda = event(guests: [EventGuest(name: "Ada Nilsen", role: "Nominee")], city: "Oslo")
        let values = SportsMatchVariables(roster: nil, event: EventCaptionVariables(event: amanda, personShown: ["Ada Nilsen"]))
        #expect(values.resolving(in: "{persons}, {guestRole}, at {event} ({eventVenue})")
            == "{persons}, Nominee, at Amanda 2027 (Oslo)")

        for token in EventCaptionVariables.allTokens {
            #expect(SportsMatchVariables.isMatchToken(token))
            #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("Caption \(token)"))
            #expect(MetadataTemplatePlaceholderDetector.unrecognizedTokens(in: token).isEmpty)
        }
        #expect(!SportsMatchVariables.isMatchToken("{events}"))

        let resolver = VariableSpanResolver()
        var context = VariableSpanResolutionContext()
        context.applyAffixes = false
        context.sportsMatch = values
        let result = resolver.resolveTemplate("{event}: {guestRole}", context: context)
        #expect(result.text == "Amanda 2027: Nominee")
        #expect(result.provenance.spans.map(\.variableToken) == ["{event}", "{guestRole}"])

        var notLookedUp = context
        notLookedUp.sportsMatch = nil
        #expect(resolver.resolveTemplate("{event}", context: notLookedUp).text == "{event}")

        var metadata = IPTCMetadata()
        metadata.title = "{event}"
        let resolved = PresetVariableInterpolator().resolvingSportsMatchVariables(in: metadata, values: values)
        #expect(resolved.title == "Amanda 2027")
    }

    // MARK: Coverage

    @Test("Coverage counts Person Shown, not faces, with not-yet-photographed first")
    func coverage() {
        let guests = [
            EventGuest(name: "Ada Nilsen"),
            EventGuest(name: "Bo Berg"),
            EventGuest(name: "Cy Dahl"),
            EventGuest(name: "Dag Ek"),
        ]
        let photos: [[String]] = [
            ["Cy Dahl", "cy dahl"],        // same person twice in one photo counts once
            ["Cy Dahl"],
            ["Ada Nilsén"],               // accents ignored
            ["Not A Guest"],
        ]
        let summary = EventCoverage.summary(guests: guests, personShownPerPhoto: photos)
        #expect(summary.photographedCount == 2)
        #expect(summary.guestCount == 4)
        #expect(summary.entries.map(\.guest.name) == ["Bo Berg", "Dag Ek", "Ada Nilsen", "Cy Dahl"])
        #expect(summary.entries.map(\.photoCount) == [0, 0, 1, 2])
        #expect(EventCoverage.photo(["ADA NILSEN"], shows: "Ada Nilsen"))
        #expect(!EventCoverage.photo(["Ada"], shows: "Ada Nilsen"))
        #expect(!EventCoverage.photo(["Ada"], shows: "  "))
    }

    // MARK: Date suggestion

    @Test("Capture days suggest the event whose dates cover most photos")
    func dateSuggestion() throws {
        let festival = event(name: "Festival", guests: [], start: "2027-08-18", end: "2027-08-22")
        let gala = event(name: "Gala", guests: [], start: "2027-08-20")
        let undated = event(name: "Undated", guests: [], start: nil)
        let later = event(name: "Later", guests: [], start: "2027-09-01")
        let days = ["2027:08:20 19:00:00", "2027-08-21T10:00:00", "2027:08:21 11:00:00", "garbage", "2027:13:01 00:00:00"]
            .compactMap { EventDateSuggestion.captureDay(from: $0) }
        #expect(days.count == 3)
        let suggestions = EventDateSuggestion.suggestions(captureDays: days, events: [gala, undated, festival, later])
        #expect(suggestions.map(\.event.name) == ["Festival", "Gala"])
        #expect(suggestions.map(\.matchingPhotoCount) == [3, 1])
        #expect(EventDateSuggestion.suggestions(captureDays: [], events: [festival]).isEmpty)
    }

    // MARK: CSV

    @Test("A pasted table with a header is read by columns, quotes respected")
    func csvWithHeader() throws {
        let text = """
        Etternavn;Fornavn;Rolle;Film
        Nilsen;Ada;Nominee;"Film X; the sequel"
        Berg;Bo;;NRK
        """
        let table = try #require(EventGuestCSVImport.table(from: text))
        #expect(table.delimiter == ";")
        #expect(EventGuestCSVImport.hasHeaderRow(table))
        let mapping = EventGuestCSVImport.suggestedMapping(for: table, hasHeader: true)
        #expect(mapping == [.lastName, .firstName, .role, .affiliation])
        let candidates = EventGuestCSVImport.candidates(from: table, mapping: mapping, hasHeader: true)
        #expect(candidates.map(\.name) == ["Ada Nilsen", "Bo Berg"])
        #expect(candidates[0].affiliation == "Film X; the sequel")
        #expect(candidates[1].role == nil)
    }

    @Test("A plain list is not a table; a headerless table defaults to Name, Role, Affiliation")
    func csvDetection() throws {
        #expect(EventGuestCSVImport.table(from: "Ada Nilsen\nBo Berg\n") == nil)
        #expect(EventGuestCSVImport.table(from: "Ada Nilsen, Nominee") == nil) // one line

        let table = try #require(EventGuestCSVImport.table(from: "Ada Nilsen,Nominee,Film X\nBo Berg,Presenter,NRK"))
        #expect(!EventGuestCSVImport.hasHeaderRow(table))
        let mapping = EventGuestCSVImport.suggestedMapping(for: table, hasHeader: false)
        #expect(mapping == [.name, .role, .affiliation])
        let candidates = EventGuestCSVImport.candidates(from: table, mapping: mapping, hasHeader: false)
        #expect(candidates.map(\.name) == ["Ada Nilsen", "Bo Berg"])

        #expect(EventGuestCSVImport.splitRow(#""Hansen, Per","say ""hi""",x"#, delimiter: ",")
            == ["Hansen, Per", #"say "hi""#, "x"])
    }

    @MainActor
    @Test("Opening a folder with a guest list puts its guests in the face-naming suggestions")
    func faceViewModelLoadsGuestSuggestions() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventGuests-Rød-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let event = PhotoEvent(name: "Test Event", guests: [EventGuest(name: "Erica Norwich"), EventGuest(name: "Sophie Elise")])
        try await FolderEventSetupService.shared.save(FolderEventSetup(folderURL: folder, event: event))

        let viewModel = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        for _ in 0..<200 where viewModel.prioritizedPeopleSlots.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(viewModel.folderEvent?.name == "Test Event")
        #expect(viewModel.prioritizedPeopleSlots.map(\.person.name) == ["Erica Norwich", "Sophie Elise"])
    }

    @MainActor
    @Test("Opening a folder with a guest list puts its guests in the Person Shown suggestions")
    func browserViewModelLoadsGuestSuggestions() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventGuestsBrowser-Rød-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let event = PhotoEvent(name: "Test Event", guests: [EventGuest(name: "Erica Norwich"), EventGuest(name: "Sophie Elise")])
        try await FolderEventSetupService.shared.save(FolderEventSetup(folderURL: folder, event: event))

        let browser = BrowserViewModel()
        browser.loadFolder(url: folder, revealInSidebar: false, trackInRecentFolders: false)
        for _ in 0..<200 where browser.prioritizedFolderSlots.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(browser.prioritizedFolderSlots.map(\.person.name) == ["Erica Norwich", "Sophie Elise"])
    }

    @MainActor
    @Test("A few guests still to find are offered as answers in the face queue")
    func guestAnswersInReviewQueue() throws {
        let viewModel = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        let folder = URL(fileURLWithPath: "/tmp/guest-answers", isDirectory: true)
        let two = PhotoEvent(name: "Gala", guests: [EventGuest(name: "Erica Norwich"), EventGuest(name: "Sophie Elise")])
        viewModel.folderEventSetup = FolderEventSetup(folderURL: folder, event: two)
        #expect(viewModel.unnamedGuestAnswers() == ["Erica Norwich", "Sophie Elise"])

        let many = PhotoEvent(name: "Gala", guests: ["A One", "B Two", "C Three", "D Four"].map { EventGuest(name: $0) })
        viewModel.folderEventSetup = FolderEventSetup(folderURL: folder, event: many)
        #expect(viewModel.unnamedGuestAnswers().isEmpty)

        // A group named one letter off a guest is most likely that guest.
        #expect(FaceRecognitionViewModel.guestAnswers(
            guests: ["Erica Norwich", "Sophie Elise"], groupNames: ["Erika Norwich", "Carina Dahl"]
        ) == ["Sophie Elise"])
        #expect(FaceRecognitionViewModel.guestAnswers(
            guests: ["Erica Norwich", "Sophie Elise"], groupNames: ["sophie elise"]
        ) == ["Erica Norwich"])

        var item = FaceRecognitionViewModel.FaceReviewItem(kind: .unnamed(groupID: UUID()))
        item.guestAnswers = ["Erica Norwich"]
        #expect(item.alternatives.map(\.name) == ["Erica Norwich"])
        #expect(item.alternatives.first?.target == .guest)
        #expect(item.alternatives.first?.target.answersByName == true)
    }

    @MainActor
    @Test("The match row shows for a match or shirt numbers, and hides when dismissed")
    func matchRowVisibility() {
        #expect(!MatchRowVisibility.showsRow(hasMatch: false, isSportsLens: false, hasJerseyNumbers: false, isHidden: false))
        #expect(MatchRowVisibility.showsRow(hasMatch: true, isSportsLens: false, hasJerseyNumbers: false, isHidden: true))
        #expect(MatchRowVisibility.showsRow(hasMatch: false, isSportsLens: false, hasJerseyNumbers: true, isHidden: false))
        #expect(!MatchRowVisibility.showsRow(hasMatch: false, isSportsLens: true, hasJerseyNumbers: true, isHidden: true))
    }

    @MainActor
    @Test("Removing the match deletes the folder's match setup")
    func removeMatchDeletesRoster() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveMatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var roster = MatchRoster(folderURL: folder)
        roster.reviewsWithoutTeams = true
        _ = try await MatchRosterService.shared.save(roster, requestID: UUID())
        let file = MatchRosterService.fileURL(for: folder)
        #expect(FileManager.default.fileExists(atPath: file.path))

        let viewModel = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        viewModel.matchRoster = roster
        #expect(viewModel.hasMatchSetUp)
        #expect(await viewModel.removeMatch(folderURL: folder))
        #expect(viewModel.matchRoster == nil)
        #expect(!viewModel.hasMatchSetUp)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Face groups one letter off a guest are pointed out until settled")
    func guestSpellingMismatches() {
        let erica = EventGuest(name: "Erica Norwich")
        let sophie = EventGuest(name: "Sophie Elise")
        let erika = (id: UUID(), name: "Erika Norwich")
        let groups = [erika, (id: UUID(), name: "Sophie Elise"), (id: UUID(), name: "Carina Dahl")]

        let found = GuestSpellingMismatch.find(guests: [erica, sophie], groups: groups)
        #expect(found.count == 1)
        #expect(found.first?.groupID == erika.id)
        #expect(found.first?.guestID == erica.id)
        #expect(found.first?.groupName == "Erika Norwich")

        // Marked as different people: no longer pointed out.
        let key = GuestSpellingMismatch.pairKey(groupName: "Erika Norwich", guestName: "Erica Norwich")
        #expect(GuestSpellingMismatch.find(guests: [erica, sophie], groups: groups, differentPeople: [key]).isEmpty)
        // A guest some group already has exactly is found: a near group is another person.
        #expect(GuestSpellingMismatch.find(guests: [erica], groups: groups + [(id: UUID(), name: "erica norwich")]).isEmpty)
    }

    @MainActor
    @Test("Different people keep the guest offered in the face queue")
    func differentPeopleKeepsGuestAnswer() {
        let key = GuestSpellingMismatch.pairKey(groupName: "Erika Norwich", guestName: "Erica Norwich")
        #expect(FaceRecognitionViewModel.guestAnswers(
            guests: ["Erica Norwich"], groupNames: ["Erika Norwich"], differentPeople: [key]
        ) == ["Erica Norwich"])
    }

    @Test("Folder preferences save with the folder and merge changes")
    func folderPreferencesRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderPreferences-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = FolderPreferencesService()
        #expect(await service.load(for: folder) == FolderPreferences())

        _ = try await service.update(for: folder) { $0.hidesMatchRow = true }
        _ = try await service.update(for: folder) { $0.differentPeopleSpellings = ["a|b"] }
        let loaded = await service.load(for: folder)
        #expect(loaded.hidesMatchRow == true)
        #expect(loaded.differentPeopleSpellings == ["a|b"])
        #expect(loaded.hidesEventDateSuggestion == nil)
        #expect(FileManager.default.fileExists(atPath: FolderPreferencesService.fileURL(for: folder).path))
    }
}
