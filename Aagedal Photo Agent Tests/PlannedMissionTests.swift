import AppKit
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Mission planning & metadata pre-programming")
struct PlannedMissionTests {
    private var fixedCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        fixedCalendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        ))!
    }

    @Test("People list importer parses roles, preserves hyphenated names, and deduplicates")
    func peopleListImporterParsesAndMerges() {
        let raw = """
        \u{FEFF}# VIP guests
        Henrik Bjørdal — Vålerenga
        Anne-Marie Solberg, Mayor
        Bård Finne\tSK Brann
        henrik bjørdal
        Erna Solberg
        """
        let parsed = MissionPeopleListImporter.parse(raw)
        #expect(parsed.count == 4)
        #expect(parsed[0].name == "Henrik Bjørdal")
        #expect(parsed[0].role == "Vålerenga")
        #expect(parsed[1].name == "Anne-Marie Solberg")
        #expect(parsed[1].role == "Mayor")
        #expect(parsed[2].name == "Bård Finne")
        #expect(parsed[2].role == "SK Brann")
        #expect(parsed[3].name == "Erna Solberg")
        #expect(parsed[3].role == nil)

        // Merging a later line with a role enriches an existing role-less person without duplicating.
        let enriched = MissionPeopleListImporter.parse("Erna Solberg — MP", mergingInto: parsed)
        #expect(enriched.count == 4)
        #expect(enriched.last?.role == "MP")
    }

    @Test("Effective ingest metadata respects GPS toggle and defaults headline to title")
    func effectiveMetadataRespectsGPSToggle() {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.latitude = 59.9139
        meta.longitude = 10.7522

        var mission = PlannedMission(
            title: "Vålerenga vs Brann",
            startDate: utcDate(2026, 12, 21, 18, 0),
            endDate: utcDate(2026, 12, 21, 21, 0),
            metadata: meta,
            includeGPS: false,
            shootNotes: "Private gate code 4421",
            contact: MissionContact(name: "Kari", role: "Desk", phone: "+47 900 11 223", email: "desk@agency.no")
        )

        let withoutGPS = mission.effectiveMetadataForIngest()
        #expect(withoutGPS.title == "Vålerenga vs Brann")
        #expect(withoutGPS.city == "Oslo")
        #expect(withoutGPS.latitude == nil)
        #expect(withoutGPS.longitude == nil)

        mission.includeGPS = true
        let withGPS = mission.effectiveMetadataForIngest()
        #expect(withGPS.latitude == 59.9139)
        #expect(withGPS.longitude == 10.7522)
    }

    @Test("Suggestion matcher ranks exact EXIF capture time overlap above other same-day shoots")
    func suggestionMatcherPrefersCaptureTimeOverlap() {
        let morningPress = PlannedMission(
            title: "City Hall Briefing",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        let eveningMatch = PlannedMission(
            title: "Vålerenga vs Brann",
            startDate: utcDate(2026, 12, 22, 18, 0),
            endDate: utcDate(2026, 12, 22, 21, 0)
        )

        let suggestions = MissionSuggestionMatcher.suggestions(
            forCaptureDateString: "2026-12-22",
            captureTimes: [utcDate(2026, 12, 22, 18, 25), utcDate(2026, 12, 22, 20, 40)],
            missions: [morningPress, eveningMatch],
            referenceDate: utcDate(2026, 12, 24, 9, 0),
            calendar: fixedCalendar
        )

        #expect(suggestions.count == 2)
        #expect(suggestions[0].mission.id == eveningMatch.id)
        #expect(suggestions[0].reason == .timeWindowOverlap)
        #expect(suggestions[1].mission.id == morningPress.id)
        #expect(suggestions[1].reason == .sameCaptureDay)
    }

    @Test("Suggestion matcher still suggests Tuesday mission when ingesting flat on Thursday")
    func suggestionMatcherHandlesLateIngest() {
        let tuesdayMission = PlannedMission(
            title: "Tuesday Assignment",
            startDate: utcDate(2026, 12, 22, 14, 0),
            endDate: utcDate(2026, 12, 22, 17, 0)
        )
        let distantMission = PlannedMission(
            title: "Next Week Assignment",
            startDate: utcDate(2026, 12, 29, 14, 0),
            endDate: utcDate(2026, 12, 29, 17, 0)
        )

        let suggestions = MissionSuggestionMatcher.suggestions(
            forCaptureDateString: nil,
            captureTimes: [],
            missions: [tuesdayMission, distantMission],
            referenceDate: utcDate(2026, 12, 24, 11, 0),
            calendar: fixedCalendar
        )

        #expect(suggestions.count == 1)
        #expect(suggestions[0].mission.id == tuesdayMission.id)
        #expect(suggestions[0].reason == .nearbyDay(dayDelta: -2))
    }

    @Test("Track layouter stacks overlapping missions into separate sub-lanes")
    func trackLayouterStacksOverlaps() {
        let day = utcDate(2026, 12, 22, 0, 0)
        let m1 = PlannedMission(
            title: "All-Day Coverage",
            startDate: utcDate(2026, 12, 22, 9, 0),
            endDate: utcDate(2026, 12, 22, 16, 0)
        )
        let m2 = PlannedMission(
            title: "Noon Briefing",
            startDate: utcDate(2026, 12, 22, 11, 30),
            endDate: utcDate(2026, 12, 22, 13, 0)
        )
        let m3 = PlannedMission(
            title: "Evening Match",
            startDate: utcDate(2026, 12, 22, 18, 0),
            endDate: utcDate(2026, 12, 22, 21, 0)
        )

        let result = MissionTrackLayouter.layout(missions: [m1, m2, m3], onDay: day, calendar: fixedCalendar)
        #expect(result.laneCount == 2)
        #expect(result.clips.first { $0.mission.id == m1.id }?.subLaneIndex == 0)
        #expect(result.clips.first { $0.mission.id == m2.id }?.subLaneIndex == 1)
        #expect(result.clips.first { $0.mission.id == m3.id }?.subLaneIndex == 0)
    }

    @Test("MissionPlanStore and FolderMissionContextService round-trip persisted JSON")
    @MainActor
    func persistenceRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionPlanTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeFile = tempDir.appendingPathComponent("mission_plans.json")
        let store = MissionPlanStore(storageURL: storeFile)

        var meta = IPTCMetadata()
        meta.title = "Budget Briefing"
        meta.city = "Oslo"
        meta.keywords = ["politics", "oslo"]

        let created = PlannedMission(
            title: "City Hall Briefing",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 30),
            metadata: meta,
            prioritizedPeople: [MissionPerson(name: "Anne Lindboe", role: "Mayor")],
            shootNotes: "Embargo 12:00",
            contact: MissionContact(name: "Ola", role: "Press", phone: "98877665", email: "press@oslo.no")
        )

        store.upsert(created)
        await store.flushPendingSave()

        let reloadedStore = MissionPlanStore(storageURL: storeFile)
        await reloadedStore.reload()
        #expect(reloadedStore.missions.count == 1)
        #expect(reloadedStore.missions.first?.title == "City Hall Briefing")
        #expect(reloadedStore.missions.first?.prioritizedPeople.first?.name == "Anne Lindboe")
        #expect(reloadedStore.missions.first?.contact.email == "press@oslo.no")

        // Folder mission context sidecar round-trip
        let shootFolder = tempDir.appendingPathComponent("2026-12-22 – City Hall Briefing", isDirectory: true)
        try FileManager.default.createDirectory(at: shootFolder, withIntermediateDirectories: true)
        let context = created.makeFolderContext()
        try await FolderMissionContextService.shared.save(context, to: shootFolder)
        let loadedContext = await FolderMissionContextService.shared.load(for: shootFolder)
        #expect(loadedContext?.missionID == created.id)
        #expect(loadedContext?.prioritizedPersonNames == ["Anne Lindboe"])
        #expect(loadedContext?.shootNotes == "Embargo 12:00")
    }

    @Test("Caption autocomplete prioritizes planned mission people ahead of Known People and folder values")
    func autocompletePrioritizesPlannedMissionPeople() {
        let seeds = [
            CaptionAutocompleteSeed(field: .personShown, displayValue: "Henrik Folder", provenance: .currentFolder),
            CaptionAutocompleteSeed(field: .personShown, displayValue: "Henrik Known", provenance: .knownPeople),
            CaptionAutocompleteSeed(field: .personShown, displayValue: "Henrik Bjørdal", provenance: .plannedMission),
        ]

        let suggestions = CaptionAutocompleteService.suggestions(
            for: .personShown,
            query: "henrik",
            currentMetadata: IPTCMetadata(),
            seeds: seeds
        )

        #expect(suggestions.map(\.displayValue) == ["Henrik Bjørdal", "Henrik Known", "Henrik Folder"])
        #expect(suggestions.first?.provenances == [.plannedMission])
    }

    @Test("Planning workspace suppresses destructive commands against hidden browser selection")
    func planningSuppressesHiddenBrowserCommands() {
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.deleteSelected))
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.removeAllIPTC))
        #expect(!MainViewMode.planning.suppressesHiddenSelectionCommand(.openFolder))
    }

    @Test("Magnetic edge snapper resists accidental overlap but allows deliberate overlap")
    func magneticEdgeSnapperBehavior() {
        let day = utcDate(2026, 12, 22, 0, 0)
        let fixed = PlannedMission(
            title: "Morning Shoot",
            startDate: utcDate(2026, 12, 22, 9, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        let laidOut = MissionTrackLayouter.layout(missions: [fixed], onDay: day, calendar: fixedCalendar)

        // Dragging start to 11:45 (15 min overlap) is inside the magnetic threshold -> snaps flush to 12:00.
        let nearSnap = MissionClipSnapper.snapMove(
            rawStart: 11 * 60 + 45,
            duration: 120,
            otherClips: laidOut.clips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(nearSnap.start == 12 * 60)
        #expect(nearSnap.snappedGuideMinute == 12 * 60)

        // Dragging further into 11:15 (45 min overlap) breaks through magnetic snap -> deliberate overlap allowed.
        let intentionalOverlap = MissionClipSnapper.snapMove(
            rawStart: 11 * 60 + 15,
            duration: 120,
            otherClips: laidOut.clips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(intentionalOverlap.start == 11 * 60 + 15)
        #expect(intentionalOverlap.snappedGuideMinute == nil)
    }

    @Test("Track layouter surfaces rolling-edit seams for both flush and colliding clip pairs")
    func rollingEditSeamsDetected() {
        let day = utcDate(2026, 12, 22, 0, 0)
        let first = PlannedMission(
            title: "Shoot A",
            startDate: utcDate(2026, 12, 22, 9, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        let flushSecond = PlannedMission(
            title: "Shoot B",
            startDate: utcDate(2026, 12, 22, 12, 0),
            endDate: utcDate(2026, 12, 22, 15, 0)
        )
        let collidingThird = PlannedMission(
            title: "Shoot C",
            startDate: utcDate(2026, 12, 22, 14, 0),
            endDate: utcDate(2026, 12, 22, 17, 0)
        )

        let laidOut = MissionTrackLayouter.layout(
            missions: [first, flushSecond, collidingThird],
            onDay: day,
            calendar: fixedCalendar
        )
        let seams = MissionTrackLayouter.seams(in: laidOut.clips)
        #expect(seams.count == 2)

        #expect(seams[0].leftClipID == first.id)
        #expect(seams[0].rightClipID == flushSecond.id)
        #expect(seams[0].isOverlapping == false)
        #expect(seams[0].indicatorMinute == 12 * 60)
        #expect(seams[0].rollingBounds() == (9 * 60 + 15)...(15 * 60 - 15))

        #expect(seams[1].leftClipID == flushSecond.id)
        #expect(seams[1].rightClipID == collidingThird.id)
        #expect(seams[1].isOverlapping == true)
        #expect(seams[1].indicatorMinute == 14 * 60 + 30)
    }

    @Test("Primary toolbar switcher exposes all 6 main tabs with Analysis 6th")
    func primaryWorkspaceTabsIncludeAnalysisSixth() {
        #expect(PrimaryWorkspaceTab.allCases == [
            .planning, .organize, .develop, .review, .deliver, .analysis
        ])
        #expect(PrimaryWorkspaceTab.allCases.map(\.rawValue) == [
            "Planning", "Organize", "Develop", "Review", "Deliver", "Analysis"
        ])
        #expect(MainViewMode.planning.primaryWorkspaceTab == .planning)
        #expect(MainViewMode.browser.primaryWorkspaceTab == .organize)
        #expect(MainViewMode.editing.primaryWorkspaceTab == .develop)
        #expect(MainViewMode.caption.primaryWorkspaceTab == .review)
        #expect(MainViewMode.deliver.primaryWorkspaceTab == .deliver)
        #expect(MainViewMode.imageAnalysis.primaryWorkspaceTab == .analysis)
        #expect(MainViewMode.comparison.primaryWorkspaceTab == nil)
        #expect(MainViewMode.metadataReview.primaryWorkspaceTab == nil)
    }

    @Test("MissionPlanStore serializes rapid upserts so the latest snapshot wins on disk")
    @MainActor
    func missionPlanStoreSerializesRapidUpserts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionPlanStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storageURL = tempDir.appendingPathComponent("mission_plans.json")
        let persistence = MissionPlanPersistenceService()
        let store = MissionPlanStore(storageURL: storageURL, persistence: persistence)

        let id = UUID()
        for step in 1...25 {
            let mission = PlannedMission(
                id: id,
                title: "Draft \(step)",
                startDate: utcDate(2026, 12, 22, 10, 0),
                endDate: utcDate(2026, 12, 22, 12, 0)
            )
            store.upsert(mission)
        }
        await store.flushPendingSave()

        let reloaded = MissionPlanStore(storageURL: storageURL, persistence: persistence)
        await reloaded.loadIfNeeded()
        #expect(reloaded.missions.count == 1)
        #expect(reloaded.missions.first?.title == "Draft 25")
        #expect(reloaded.hasMissions(onDay: utcDate(2026, 12, 22, 0, 0), calendar: fixedCalendar))
        #expect(!reloaded.hasMissions(onDay: utcDate(2026, 12, 23, 0, 0), calendar: fixedCalendar))
    }

    @Test("Planning keyboard delete monitor matches Backspace, Forward Delete, and Cmd-Backspace only")
    func planningDeleteKeyMatcher() {
        #expect(PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 51, modifiers: []))
        #expect(PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 117, modifiers: []))
        #expect(PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 51, modifiers: [.command]))
        #expect(PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 117, modifiers: [.function]))
        #expect(!PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 51, modifiers: [.option]))
        #expect(!PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 51, modifiers: [.control]))
        #expect(!PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 51, modifiers: [.shift]))
        #expect(!PlanningKeyboardDeleteMonitor.isDeleteEvent(keyCode: 0, modifiers: []))
    }

    @Test("Planning clip duplicate and day shift preserve metadata and reset linked folders")
    func planningClipDuplicateAndShiftActions() {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        let original = PlannedMission(
            title: "Press Briefing",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0),
            colorHex: MissionColorPreset.teal.rawValue,
            metadata: meta,
            linkedFolderPaths: ["/tmp/ingested"]
        )

        let duplicate = PlanningMissionActions.duplicated(original, calendar: fixedCalendar)
        #expect(duplicate.id != original.id)
        #expect(duplicate.title == original.title)
        #expect(duplicate.metadata.city == "Oslo")
        #expect(duplicate.linkedFolderPaths.isEmpty)
        #expect(duplicate.startDate == utcDate(2026, 12, 22, 12, 0))
        #expect(duplicate.endDate == utcDate(2026, 12, 22, 14, 0))

        // Near midnight, duplicating wraps to the same time on the next day.
        let lateShoot = PlannedMission(
            title: "Late Concert",
            startDate: utcDate(2026, 12, 22, 21, 0),
            endDate: utcDate(2026, 12, 22, 23, 30)
        )
        let lateDuplicate = PlanningMissionActions.duplicated(lateShoot, calendar: fixedCalendar)
        #expect(lateDuplicate.startDate == utcDate(2026, 12, 23, 21, 0))
        #expect(lateDuplicate.endDate == utcDate(2026, 12, 23, 23, 30))

        let shifted = PlanningMissionActions.shifted(original, byDays: 1, calendar: fixedCalendar)
        #expect(shifted.id == original.id)
        #expect(shifted.startDate == utcDate(2026, 12, 23, 10, 0))
        #expect(shifted.endDate == utcDate(2026, 12, 23, 12, 0))
    }

    @Test("MissionPlanStore preserves existing missions on disk when upserted before initial load")
    @MainActor
    func missionPlanStoreMergesPreLoadUpsertWithDisk() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionPlanPreLoadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storageURL = tempDir.appendingPathComponent("mission_plans.json")
        let persistence = MissionPlanPersistenceService()

        let existing = PlannedMission(
            title: "Existing Mission",
            startDate: utcDate(2026, 12, 21, 10, 0),
            endDate: utcDate(2026, 12, 21, 12, 0)
        )
        try await persistence.save([existing], to: storageURL)

        let freshStore = MissionPlanStore(storageURL: storageURL, persistence: persistence)
        let addedEarly = PlannedMission(
            title: "Early New Mission",
            startDate: utcDate(2026, 12, 22, 14, 0),
            endDate: utcDate(2026, 12, 22, 16, 0)
        )
        // Mutate before loadIfNeeded() is called.
        freshStore.upsert(addedEarly)
        await freshStore.flushPendingSave()

        let verified = MissionPlanStore(storageURL: storageURL, persistence: persistence)
        await verified.loadIfNeeded()
        #expect(verified.missions.count == 2)
        #expect(Set(verified.missions.map(\.id)) == [existing.id, addedEarly.id])
    }

    @Test("MissionPlanStore backs up unreadable JSON before overwriting on subsequent save")
    @MainActor
    func missionPlanStoreBacksUpCorruptFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionPlanCorruptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storageURL = tempDir.appendingPathComponent("mission_plans.json")
        try Data("{ invalid json".utf8).write(to: storageURL)

        let persistence = MissionPlanPersistenceService()
        let store = MissionPlanStore(storageURL: storageURL, persistence: persistence)
        await store.loadIfNeeded()
        #expect(store.lastLoadError != nil)
        #expect(store.missions.isEmpty)

        let replacement = PlannedMission(
            title: "Recovered Entry",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        store.upsert(replacement)
        await store.flushPendingSave()

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let backups = files.filter { $0.hasPrefix("mission_plans.corrupt-") && $0.hasSuffix(".json") }
        #expect(backups.count == 1)
    }

    @Test("Date-sorted and flat mission folder sanitization produces valid SafePathComponents")
    @MainActor
    func missionFolderNameSanitization() throws {
        #expect(ImportViewModel.sanitizedMissionFolderComponent("Kickoff 18:00 / Final") == "Kickoff 18-00 - Final")
        #expect(ImportViewModel.sanitizedMissionFolderComponent("..") == "")
        #expect(ImportViewModel.sanitizedMissionFolderComponent(".") == "")

        let viewModel = ImportViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        let group = ImportDateGroup(
            dateString: "2026:12:20",
            folderName: "2026-12-20",
            files: [],
            captureTimes: [:]
        )
        viewModel.dateGroups = [group]

        let mission = PlannedMission(
            title: "Derby 18:00 / Oslo",
            startDate: utcDate(2026, 12, 20, 18, 0),
            endDate: utcDate(2026, 12, 20, 20, 0)
        )
        viewModel.applyMission(mission, toGroupID: group.id)
        let folderName = try #require(viewModel.dateGroups.first?.folderName)
        #expect(!folderName.contains(":"))
        #expect(!folderName.contains("/"))
        #expect(folderName.hasPrefix("2026-12-20"))
        _ = try SafePathComponent.validate(folderName, label: "Date folder name")

        viewModel.applyFlatMission(mission)
        #expect(!viewModel.configuration.importTitle.contains(":"))
        #expect(!viewModel.configuration.importTitle.contains("/"))
    }

    @Test("Updating mission headline keeps Planning clip title and displayTitle in sync")
    func headlineUpdatesMissionTitleAndDisplayTitle() {
        var mission = PlannedMission(
            title: "New Mission",
            startDate: utcDate(2026, 12, 20, 10, 0),
            endDate: utcDate(2026, 12, 20, 12, 0)
        )
        #expect(mission.displayTitle == "New Mission")

        mission.updateHeadline("City Hall Press Conference")
        #expect(mission.metadata.title == "City Hall Press Conference")
        #expect(mission.title == "City Hall Press Conference")
        #expect(mission.displayTitle == "City Hall Press Conference")

        // Subsequent headline edits keep updating the clip title.
        mission.updateHeadline("City Hall Budget Vote")
        #expect(mission.title == "City Hall Budget Vote")
        #expect(mission.displayTitle == "City Hall Budget Vote")

        // Clearing a synced headline clears the title instead of leaving stale text.
        mission.updateHeadline("")
        #expect(mission.metadata.title == nil)
        #expect(mission.title.isEmpty)
        #expect(mission.displayTitle == "Untitled Mission")

        // Existing saved missions with default "New Mission" title still surface their Headline.
        var legacyMeta = IPTCMetadata()
        legacyMeta.title = "Saved Headline"
        let legacyMission = PlannedMission(
            title: "New Mission",
            startDate: utcDate(2026, 12, 20, 10, 0),
            endDate: utcDate(2026, 12, 20, 12, 0),
            metadata: legacyMeta
        )
        #expect(legacyMission.displayTitle == "Saved Headline")
    }

    @Test("Suggestion matcher handles EXIF colon date strings and UTC wall-clock re-anchoring")
    @MainActor
    func suggestionMatcherColonDateAndReanchor() {
        var osloCal = Calendar(identifier: .gregorian)
        osloCal.timeZone = TimeZone(identifier: "Europe/Oslo")!

        let missionStart = osloCal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 18, minute: 0))!
        let missionEnd = osloCal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 20, minute: 0))!
        let mission = PlannedMission(title: "Evening Match", startDate: missionStart, endDate: missionEnd)

        // EXIF scanner parses 18:30 local wall-clock as 18:30 UTC.
        let exifUTCWallClock = utcDate(2026, 12, 20, 18, 30)
        let reanchored = ImportViewModel.reanchorUTCCaptureTimeToLocal(exifUTCWallClock, calendar: osloCal)
        let comps = osloCal.dateComponents([.year, .month, .day, .hour, .minute], from: reanchored)
        #expect(comps.hour == 18 && comps.minute == 30)

        let suggestionsWithTimes = MissionSuggestionMatcher.suggestions(
            forCaptureDateString: "2026:12:20",
            captureTimes: [reanchored],
            missions: [mission],
            calendar: osloCal
        )
        #expect(suggestionsWithTimes.first?.reason == .timeWindowOverlap)

        // Fallback when captureTimes is empty still parses EXIF yyyy:MM:dd.
        let suggestionsDateOnly = MissionSuggestionMatcher.suggestions(
            forCaptureDateString: "2026:12:20",
            captureTimes: [],
            missions: [mission],
            referenceDate: utcDate(2026, 12, 25, 12, 0),
            calendar: osloCal
        )
        #expect(suggestionsDateOnly.first?.reason == .sameCaptureDay)
    }

    @Test("Copy to next/previous day and copy/move to specific calendar day preserve metadata and time")
    func planningCopyAndMoveToDayActions() {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.latitude = 59.9139
        meta.longitude = 10.7522
        let original = PlannedMission(
            title: "Press Briefing",
            startDate: utcDate(2026, 12, 22, 13, 15),
            endDate: utcDate(2026, 12, 22, 15, 45),
            colorHex: MissionColorPreset.teal.rawValue,
            metadata: meta,
            includeGPS: true,
            prioritizedPeople: [MissionPerson(name: "Ola Nordmann")],
            shootNotes: "Entrance B",
            linkedFolderPaths: ["/tmp/ingested"]
        )

        let nextDayCopy = PlanningMissionActions.copied(original, byDays: 1, calendar: fixedCalendar)
        #expect(nextDayCopy.id != original.id)
        #expect(nextDayCopy.startDate == utcDate(2026, 12, 23, 13, 15))
        #expect(nextDayCopy.endDate == utcDate(2026, 12, 23, 15, 45))
        #expect(nextDayCopy.metadata.city == "Oslo")
        #expect(nextDayCopy.metadata.latitude == 59.9139)
        #expect(nextDayCopy.includeGPS == true)
        #expect(nextDayCopy.prioritizedPeople.count == 1)
        #expect(nextDayCopy.shootNotes == "Entrance B")
        #expect(nextDayCopy.linkedFolderPaths.isEmpty)

        let targetDay = utcDate(2027, 1, 5, 0, 0)
        let copiedToDate = PlanningMissionActions.copied(original, toDay: targetDay, calendar: fixedCalendar)
        #expect(copiedToDate.id != original.id)
        #expect(copiedToDate.startDate == utcDate(2027, 1, 5, 13, 15))
        #expect(copiedToDate.endDate == utcDate(2027, 1, 5, 15, 45))
        #expect(copiedToDate.linkedFolderPaths.isEmpty)

        let movedToDate = PlanningMissionActions.moved(original, toDay: targetDay, calendar: fixedCalendar)
        #expect(movedToDate.id == original.id)
        #expect(movedToDate.startDate == utcDate(2027, 1, 5, 13, 15))
        #expect(movedToDate.endDate == utcDate(2027, 1, 5, 15, 45))
    }

    @Test("Mini calendar month/year dropdown helpers switch month and year cleanly")
    func calendarMonthYearNavigationHelpers() {
        let dec2026 = utcDate(2026, 12, 21, 0, 0)

        let march2026 = PlanningCalendarNavigation.date(
            settingMonth: 3,
            in: dec2026,
            calendar: fixedCalendar
        )
        let marchComps = fixedCalendar.dateComponents([.year, .month, .day], from: march2026)
        #expect(marchComps.year == 2026)
        #expect(marchComps.month == 3)
        #expect(marchComps.day == 1)

        let dec2028 = PlanningCalendarNavigation.date(
            settingYear: 2028,
            in: dec2026,
            calendar: fixedCalendar
        )
        let dec2028Comps = fixedCalendar.dateComponents([.year, .month, .day], from: dec2028)
        #expect(dec2028Comps.year == 2028)
        #expect(dec2028Comps.month == 12)
        #expect(dec2028Comps.day == 1)

        let years = PlanningCalendarNavigation.yearOptions(
            around: dec2028,
            referenceDate: dec2026,
            calendar: fixedCalendar
        )
        #expect(years.contains(2026))
        #expect(years.contains(2028))
        #expect(years.first == 2021)
        #expect(years.last == 2038)
    }

    @Test("Timeline totalTracksHeight fits visible days tightly without vertical slack")
    @MainActor
    func timelineTotalTracksHeightFitsVisibleDaysTightly() async {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimelineHeight-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let store = MissionPlanStore(storageURL: tempFile)
        let startDay = utcDate(2026, 12, 21, 0, 0)

        // 7 single-lane days: 7 * 56 + 6 dividers = 398pt.
        let sevenDayHeight = PlanningTimelineView.totalTracksHeight(
            store: store,
            windowStartDay: startDay,
            visibleDayCount: 7,
            baseTrackHeight: 56,
            calendar: fixedCalendar
        )
        #expect(sevenDayHeight == CGFloat(7 * 56 + 6))

        // 5 single-lane days: 5 * 56 + 4 dividers = 284pt.
        let fiveDayHeight = PlanningTimelineView.totalTracksHeight(
            store: store,
            windowStartDay: startDay,
            visibleDayCount: 5,
            baseTrackHeight: 56,
            calendar: fixedCalendar
        )
        #expect(fiveDayHeight == CGFloat(5 * 56 + 4))

        // Adding two overlapping shoots on Tue 22 adds exactly one 56pt sub-lane.
        store.upsert(PlannedMission(
            title: "Overlap A",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 14, 0)
        ))
        store.upsert(PlannedMission(
            title: "Overlap B",
            startDate: utcDate(2026, 12, 22, 12, 0),
            endDate: utcDate(2026, 12, 22, 15, 0)
        ))
        let expandedHeight = PlanningTimelineView.totalTracksHeight(
            store: store,
            windowStartDay: startDay,
            visibleDayCount: 7,
            baseTrackHeight: 56,
            calendar: fixedCalendar
        )
        #expect(expandedHeight == sevenDayHeight + 56)
        await store.flushPendingSave()
    }

    @Test("Planning day span defaults to 5 days and persists 3, 5, and 7 day choices")
    func planningDaySpanPersistence() throws {
        let suiteName = "PlanningDaySpanTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlanningDaySpanOption.allCases.map(\.rawValue) == [3, 5, 7])
        #expect(PlanningDaySpanOption.load(from: defaults) == 5)

        PlanningDaySpanOption.save(3, to: defaults)
        #expect(PlanningDaySpanOption.load(from: defaults) == 3)

        PlanningDaySpanOption.save(7, to: defaults)
        #expect(PlanningDaySpanOption.load(from: defaults) == 7)

        // Unsupported values normalize safely back to the 5-day default.
        defaults.set(14, forKey: UserDefaultsKeys.planningVisibleDayCount)
        #expect(PlanningDaySpanOption.load(from: defaults) == 5)
    }

    @Test("Last opened primary workspace tab defaults to Organize and persists across launches")
    func lastOpenedPrimaryWorkspaceTabPersistence() throws {
        let suiteName = "LastWorkspaceTabTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PrimaryWorkspaceTab.loadLastOpened(from: defaults) == .organize)

        for tab in PrimaryWorkspaceTab.allCases {
            PrimaryWorkspaceTab.saveLastOpened(tab, to: defaults)
            #expect(PrimaryWorkspaceTab.loadLastOpened(from: defaults) == tab)
        }

        defaults.set("UnknownTab", forKey: UserDefaultsKeys.lastPrimaryWorkspaceTab)
        #expect(PrimaryWorkspaceTab.loadLastOpened(from: defaults) == .organize)
    }

    @Test("Effective ingest metadata strips personShown and header title edits keep headline synced")
    func effectiveMetadataStripsPersonShownAndSyncsTitle() {
        var meta = IPTCMetadata()
        meta.title = "Morning Briefing"
        meta.personShown = ["Should Never Be Stamped"]
        meta.keywords = ["news"]

        var mission = PlannedMission(
            title: "Morning Briefing",
            startDate: utcDate(2026, 12, 22, 9, 0),
            endDate: utcDate(2026, 12, 22, 11, 0),
            metadata: meta
        )

        let ingestMeta = mission.effectiveMetadataForIngest()
        #expect(ingestMeta.personShown.isEmpty)
        #expect(ingestMeta.keywords == ["news"])
        #expect(ingestMeta.title == "Morning Briefing")

        mission.updateTitle("Budget Press Conference")
        #expect(mission.title == "Budget Press Conference")
        #expect(mission.metadata.title == "Budget Press Conference")
        #expect(mission.effectiveMetadataForIngest().title == "Budget Press Conference")
    }

    @Test("Folder mission context lives in .photo_metadata, survives face-data deletion and rename, and inherits in RAW/JPEG")
    func folderMissionContextStorageMigrationAndSurvival() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionContextSurvival-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let shootFolder = tempDir.appendingPathComponent("2026-12-22 – Parliament", isDirectory: true)
        let rawSubfolder = shootFolder.appendingPathComponent("RAW", isDirectory: true)
        try FileManager.default.createDirectory(at: rawSubfolder, withIntermediateDirectories: true)

        let context = FolderMissionContext(
            missionID: UUID(),
            missionTitle: "Parliament",
            prioritizedPeople: [MissionPerson(name: "Jonas Gahr Støre", category: "Arbeiderpartiet")]
        )
        try await FolderMissionContextService.shared.save(context, to: shootFolder)

        // Stored under .photo_metadata, NOT .face_data
        let expectedURL = shootFolder.appendingPathComponent(".photo_metadata/mission_context.json")
        #expect(FileManager.default.fileExists(atPath: expectedURL.path))

        // Deleting .face_data does not touch mission_context.json
        let faceDir = shootFolder.appendingPathComponent(".face_data", isDirectory: true)
        try FileManager.default.createDirectory(at: faceDir, withIntermediateDirectories: true)
        try FaceDataStorageService().deleteFaceData(for: shootFolder)
        let afterFaceCleanup = await FolderMissionContextService.shared.load(for: shootFolder)
        #expect(afterFaceCleanup?.prioritizedPersonNames == ["Jonas Gahr Støre"])

        // RAW subfolder inherits parent shoot folder's mission context
        let inherited = await FolderMissionContextService.shared.loadWithOwnerFolder(for: rawSubfolder)
        #expect(inherited?.context.missionTitle == "Parliament")
        #expect(inherited?.ownerFolderURL.standardizedFileURL == shootFolder.standardizedFileURL)

        // Renaming/moving the folder preserves the hidden open JSON inside it
        let renamedFolder = tempDir.appendingPathComponent("Parliament Renamed", isDirectory: true)
        try FileManager.default.moveItem(at: shootFolder, to: renamedFolder)
        let afterRename = await FolderMissionContextService.shared.load(for: renamedFolder)
        #expect(afterRename?.missionID == context.missionID)
        #expect(afterRename?.prioritizedPeople.first?.category == "Arbeiderpartiet")

        // Legacy `.face_data/mission_context.json` transparently migrates to `.photo_metadata/mission_context.json`
        let legacyFolder = tempDir.appendingPathComponent("Legacy Shoot", isDirectory: true)
        let legacyFaceDir = legacyFolder.appendingPathComponent(".face_data", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyFaceDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacyData = try encoder.encode(context)
        try legacyData.write(to: legacyFaceDir.appendingPathComponent("mission_context.json"))
        let migrated = await FolderMissionContextService.shared.load(for: legacyFolder)
        #expect(migrated?.missionID == context.missionID)
        #expect(FileManager.default.fileExists(
            atPath: legacyFolder.appendingPathComponent(".photo_metadata/mission_context.json").path
        ))
    }

    @Test("MissionPlanStore self-heals renamed folder links, propagates Planning edits, and syncs in-tab quick edits")
    @MainActor
    func missionPlanStoreBookmarkSelfHealAndTwoWaySync() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionTwoWaySync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeFile = tempDir.appendingPathComponent("mission_plans.json")
        let store = MissionPlanStore(storageURL: storeFile)

        let originalFolder = tempDir.appendingPathComponent("Original Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: originalFolder, withIntermediateDirectories: true)

        let mission = store.upsert(PlannedMission(
            title: "City Council",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0),
            prioritizedPeople: [MissionPerson(name: "Person One", category: "Council")]
        ), syncLinkedFolders: false)

        var initialContext = mission.makeFolderContext(linkedAt: Date().addingTimeInterval(-120))
        initialContext.updatedAt = Date().addingTimeInterval(-120)
        try await FolderMissionContextService.shared.save(initialContext, to: originalFolder)
        store.recordIngestedFolder(originalFolder, for: mission.id)

        // Rename the folder on disk
        let movedFolder = tempDir.appendingPathComponent("Moved Shoot", isDirectory: true)
        try FileManager.default.moveItem(at: originalFolder, to: movedFolder)

        // Edit prioritized people in Planning while the folder is at its new name
        var editedMission = try #require(store.mission(withID: mission.id))
        editedMission.prioritizedPeople.append(MissionPerson(name: "Person Two", category: "Council"))
        store.upsert(editedMission, syncLinkedFolders: false)

        // Reconciling the moved folder repairs linkedFolderPaths AND updates the folder sidecar
        let loadedBeforeReconcile = try #require(await FolderMissionContextService.shared.load(for: movedFolder))
        let reconciled = await store.reconcileOpenedFolder(movedFolder, loadedContext: loadedBeforeReconcile)
        #expect(reconciled.prioritizedPersonNames == ["Person One", "Person Two"])
        #expect(store.mission(withID: mission.id)?.linkedFolderPaths == [movedFolder.standardizedFileURL.path])

        // Quick-adding a person from the photo tab updates both the folder JSON and the PlannedMission
        let quickUpdated = await store.updateFolderPrioritizedPeople(
            for: movedFolder,
            existingContext: reconciled,
            folderTitleFallback: "Moved Shoot",
            mutate: { $0.append(MissionPerson(name: "Late Arrival")) }
        )
        #expect(quickUpdated?.prioritizedPersonNames == ["Person One", "Person Two", "Late Arrival"])
        #expect(store.mission(withID: mission.id)?.prioritizedPeople.map(\.name) == ["Person One", "Person Two", "Late Arrival"])
        await store.flushPendingSave()
    }

    @Test("Reconcile preserves newer external folder edits, keeps offline drive links, and unlink resolves moved bookmarks")
    @MainActor
    func reconcilePreservesNewerExternalEditsOfflineDrivesAndMovedUnlink() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissionReconcileGuards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeFile = tempDir.appendingPathComponent("mission_plans.json")
        let store = MissionPlanStore(storageURL: storeFile)

        let originalFolder = tempDir.appendingPathComponent("Shoot A", isDirectory: true)
        try FileManager.default.createDirectory(at: originalFolder, withIntermediateDirectories: true)
        let offlineDrivePath = "/Volumes/OfflineSSD/Shoot B"

        let oldDate = Date().addingTimeInterval(-300)
        let mission = store.upsert(PlannedMission(
            title: "Summit",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0),
            prioritizedPeople: [MissionPerson(name: "Old Name")],
            linkedFolderPaths: [offlineDrivePath],
            updatedAt: oldDate
        ), syncLinkedFolders: false, touchUpdatedAt: false)

        store.recordIngestedFolder(originalFolder, for: mission.id)
        let movedFolder = tempDir.appendingPathComponent("Shoot A Renamed", isDirectory: true)
        try FileManager.default.moveItem(at: originalFolder, to: movedFolder)

        // Newer external folder sidecar edit
        let newerExternal = FolderMissionContext(
            missionID: mission.id,
            missionTitle: "Summit",
            prioritizedPeople: [MissionPerson(name: "Newer External Name")],
            linkedAt: oldDate,
            updatedAt: Date().addingTimeInterval(-10)
        )
        try await FolderMissionContextService.shared.save(newerExternal, to: movedFolder)

        // First reconcile heals path AND keeps offline drive link without bumping mission.updatedAt
        let firstReconcile = await store.reconcileOpenedFolder(movedFolder, loadedContext: newerExternal)
        #expect(firstReconcile.prioritizedPersonNames == ["Newer External Name"])
        let storedPaths = store.mission(withID: mission.id)?.linkedFolderPaths ?? []
        #expect(storedPaths.contains(offlineDrivePath))
        #expect(storedPaths.contains(movedFolder.standardizedFileURL.path))

        // Second reconcile must STILL keep the newer external edit (timestamp wasn't bumped!)
        let secondLoaded = try #require(await FolderMissionContextService.shared.load(for: movedFolder))
        let secondReconcile = await store.reconcileOpenedFolder(movedFolder, loadedContext: secondLoaded)
        #expect(secondReconcile.prioritizedPersonNames == ["Newer External Name"])

        // Move again and unlink via the stale path — bookmark resolution must delete the moved sidecar
        let movedAgain = tempDir.appendingPathComponent("Shoot A Moved Again", isDirectory: true)
        try FileManager.default.moveItem(at: movedFolder, to: movedAgain)
        store.unlinkFolder(movedFolder.standardizedFileURL.path, from: mission.id, removeFolderSidecar: true)
        // Give the fire-and-forget unlink removal task a moment to complete
        try await Task.sleep(for: .milliseconds(150))
        let afterUnlink = await FolderMissionContextService.shared.load(for: movedAgain)
        #expect(afterUnlink == nil)

        await store.flushPendingSave()
    }

    @Test("mergeStructuredNames keeps commas, dashes, and # prefixes intact")
    func mergeStructuredNamesPreservesSpecialCharacters() {
        let merged = MissionPeopleListImporter.mergeStructuredNames(
            ["Robert Downey, Jr.", "Anne-Marie - Guest", "#10 Player"],
            into: [],
            category: "VIP"
        )
        #expect(merged.map(\.name) == ["Robert Downey, Jr.", "Anne-Marie - Guest", "#10 Player"])
        #expect(merged.allSatisfy { $0.role == nil && $0.category == "VIP" })
    }

    @Test("Prioritized suggestions appear before typing, pin mission and roster players ahead of alphabetical global names, and dim assigned faces")
    func prioritizedSuggestionsRankingAndZeroQuery() {
        let homeTeam = Team(
            name: "Vålerenga",
            primaryColor: TeamKitColor(r: 0.1, g: 0.2, b: 0.8),
            roster: [
                RosterPlayer(number: 10, playerName: "Zlatko Tripić"),
                RosterPlayer(number: 7, playerName: "Henrik Bjørdal"),
            ]
        )
        let roster = MatchRoster(
            folderURL: URL(fileURLWithPath: "/tmp/match", isDirectory: true),
            homeTeamSnapshot: homeTeam,
            mode: .team
        )
        let merged = FolderPrioritizedPeopleMerger.merge(
            missionPeople: [MissionPerson(name: "Henrik Bjørdal", role: "Captain")],
            matchRoster: roster
        )
        // Deduplicates Henrik Bjørdal while keeping Mission first and Roster second.
        #expect(merged.map(\.name) == ["Henrik Bjørdal", "Zlatko Tripić"])

        let prioritized: [(name: String, badge: String?)] = [
            ("Zlatko Tripić", "Roster"),
            ("Henrik Bjørdal", "Mission"),
        ]
        let globalOthers = ["Aaron Anderson", "Zara Alpha", "Henrik Aasen"]

        // Empty query returns ONLY prioritized people, with dimmed (already assigned) names after unassigned ones.
        let zeroQuery = ApprovedListService.prioritizedSuggestions(
            prefix: "",
            prioritized: prioritized,
            other: globalOthers,
            dimmedNormalized: [ApprovedListService.normalize("Zlatko Tripić")],
            limit: 10
        )
        #expect(zeroQuery.map(\.canonical) == ["Henrik Bjørdal", "Zlatko Tripić"])
        #expect(zeroQuery[0].badge == "Mission")
        #expect(!zeroQuery[0].isDimmed)
        #expect(zeroQuery[1].isDimmed)

        // Non-empty query keeps prioritized matches pinned ahead of alphabetically-earlier global matches.
        let typed = ApprovedListService.prioritizedSuggestions(
            prefix: "Henrik",
            prioritized: prioritized,
            other: globalOthers,
            limit: 10
        )
        #expect(typed.map(\.canonical) == ["Henrik Bjørdal", "Henrik Aasen"])
        #expect(typed[0].badge == "Mission")
        #expect(typed[1].badge == nil)
    }

    @Test("Category grouping buckets prioritized people by category with Individual fallback")
    func categoryGroupingBuckets() {
        let people = [
            MissionPerson(name: "Jonas Gahr Støre", category: "Arbeiderpartiet"),
            MissionPerson(name: "Erna Solberg", category: "Høyre"),
            MissionPerson(name: "Jens Stoltenberg", category: "Arbeiderpartiet"),
            MissionPerson(name: "Freelance Fixer"),
        ]
        let buckets = MissionPeopleGrouping.buckets(from: people)
        #expect(buckets.map(\.title) == ["Arbeiderpartiet", "Høyre", "Individual"])
        #expect(buckets[0].people.map(\.name) == ["Jonas Gahr Støre", "Jens Stoltenberg"])
        #expect(buckets[2].isUncategorized)
    }

    @Test("ActivityEntry importedFolders round-trips and falls back cleanly for legacy entries")
    func activityEntryImportedFoldersRoundTrip() throws {
        let entry = ActivityEntry(
            kind: .importJob,
            date: utcDate(2026, 12, 22, 15, 0),
            title: "Two Shoots",
            successCount: 4,
            totalCount: 4,
            files: [],
            importedFolders: ["/tmp/2026-12-22 – Shoot 1", "/tmp/2026-12-22 – Shoot 2"]
        )
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(ActivityEntry.self, from: data)
        #expect(decoded.resolvedImportedFolderURLs.map(\.lastPathComponent) == [
            "2026-12-22 – Shoot 1",
            "2026-12-22 – Shoot 2",
        ])
    }

    @Test("BrowserAutoRefreshCoordinator defers all shoot folders and RAW/JPEG subfolders in a multi-folder import")
    @MainActor
    func multiFolderImportDeferralCoversAllTabs() {
        let thumbnailService = ThumbnailService()
        let fullScreenCache = FullScreenImageCache()
        let primary = BrowserViewModel(
            thumbnailService: thumbnailService,
            fullScreenImageCache: fullScreenCache
        )
        let panes = BrowserPanesModel(
            primary: primary,
            thumbnailService: thumbnailService,
            fullScreenImageCache: fullScreenCache
        )
        let metadataVM = MetadataViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        let coordinator = BrowserAutoRefreshCoordinator(
            panes: panes,
            metadataViewModel: metadataVM
        )
        let shoot1 = URL(fileURLWithPath: "/tmp/2026-12-22 – Shoot 1", isDirectory: true)
        let shoot2 = URL(fileURLWithPath: "/tmp/2026-12-22 – Shoot 2", isDirectory: true)
        let shoot2Raw = shoot2.appendingPathComponent("RAW", isDirectory: true)
        let unrelated = URL(fileURLWithPath: "/tmp/2026-12-22 – Shoot 3", isDirectory: true)

        coordinator.setImportDeferralFolders([shoot1, shoot2])
        #expect(coordinator.isDeferredForImport(shoot1))
        #expect(coordinator.isDeferredForImport(shoot2))
        #expect(coordinator.isDeferredForImport(shoot2Raw))
        #expect(!coordinator.isDeferredForImport(unrelated))

        coordinator.setImportDeferralFolders([])
        #expect(!coordinator.isDeferredForImport(shoot1))
        #expect(!coordinator.isDeferredForImport(shoot2))
    }

    @Test("FaceRecognitionViewModel inherits parent shoot folder MatchRoster for RAW/JPEG subfolders")
    @MainActor
    func faceRecognitionInheritsParentMatchRoster() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FaceRosterInherit-\(UUID().uuidString)", isDirectory: true)
        let rawSubfolder = tempDir.appendingPathComponent("RAW", isDirectory: true)
        try FileManager.default.createDirectory(at: rawSubfolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let team = Team(
            name: "Vålerenga",
            primaryColor: TeamKitColor(r: 0.1, g: 0.2, b: 0.8),
            roster: [RosterPlayer(number: 7, playerName: "Henrik Bjørdal")]
        )
        let roster = MatchRoster(folderURL: tempDir, homeTeamSnapshot: team, mode: .team)
        _ = try await MatchRosterService.shared.save(roster, requestID: UUID())

        let vm = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        let loaded = await vm.loadMatchRoster(for: rawSubfolder)
        #expect(loaded?.homeTeamSnapshot?.name == "Vålerenga")
        #expect(vm.matchRoster?.homeTeamSnapshot?.roster.first?.playerName == "Henrik Bjørdal")
    }

    @Test("PlannedMission and FolderMissionContext support multiple contacts and decode legacy single-contact JSON")
    @MainActor
    func multipleContactsPersistenceAndLegacyDecode() async throws {
        let first = MissionContact(name: "Kari Desk", role: "Picture Desk", phone: "+47 900 11 223", email: "desk@agency.no")
        let second = MissionContact(name: "Ola Press", role: "Press Officer", phone: "+47 988 77 665", email: "press@event.no")

        let mission = PlannedMission(
            title: "Press Briefing",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0),
            contacts: [first, second]
        )

        // Round-trip PlannedMission with multiple contacts
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let missionData = try encoder.encode(mission)
        let decodedMission = try decoder.decode(PlannedMission.self, from: missionData)
        #expect(decodedMission.nonEmptyContacts.map(\.name) == ["Kari Desk", "Ola Press"])
        #expect(decodedMission.contact.name == "Kari Desk")

        // Duplicating / copying preserves all contacts
        let copied = PlanningMissionActions.copied(mission, byDays: 1, calendar: fixedCalendar)
        #expect(copied.nonEmptyContacts.map(\.name) == ["Kari Desk", "Ola Press"])

        // FolderMissionContext round-trips all contacts AND populates legacy `contact`
        let context = mission.makeFolderContext()
        let contextData = try encoder.encode(context)
        let decodedContext = try decoder.decode(FolderMissionContext.self, from: contextData)
        #expect(decodedContext.effectiveContacts.map(\.email) == ["desk@agency.no", "press@event.no"])
        #expect(decodedContext.contact?.email == "desk@agency.no")

        // Legacy single-contact JSON (no `contacts` array, no `MissionContact.id`) decodes cleanly
        let legacyMissionJSON = """
        {
          "schemaVersion": 1,
          "id": "\(UUID().uuidString)",
          "title": "Legacy Shoot",
          "startDate": "2026-12-22T10:00:00Z",
          "endDate": "2026-12-22T12:00:00Z",
          "colorHex": "#3B82F6",
          "metadata": {},
          "includeGPS": false,
          "prioritizedPeople": [],
          "shootNotes": "Gate B",
          "contact": { "name": "Legacy Contact", "role": "Editor", "phone": "12345", "email": "old@agency.no" },
          "linkedFolderPaths": [],
          "createdAt": "2026-12-22T09:00:00Z",
          "updatedAt": "2026-12-22T09:00:00Z"
        }
        """
        let decodedLegacyMission = try decoder.decode(PlannedMission.self, from: Data(legacyMissionJSON.utf8))
        #expect(decodedLegacyMission.nonEmptyContacts.count == 1)
        #expect(decodedLegacyMission.nonEmptyContacts.first?.name == "Legacy Contact")
        #expect(decodedLegacyMission.contact.email == "old@agency.no")

        let legacyContextJSON = """
        {
          "schemaVersion": 1,
          "missionID": "\(UUID().uuidString)",
          "missionTitle": "Legacy Shoot",
          "prioritizedPeople": [],
          "shootNotes": "Gate B",
          "contact": { "name": "Legacy Contact", "role": "Editor", "phone": "12345", "email": "old@agency.no" },
          "linkedAt": "2026-12-22T09:00:00Z"
        }
        """
        let decodedLegacyContext = try decoder.decode(FolderMissionContext.self, from: Data(legacyContextJSON.utf8))
        #expect(decodedLegacyContext.effectiveContacts.map(\.name) == ["Legacy Contact"])
    }

    @Test("ImportViewModel.prepareForNewSession(preselectingMission:) pre-applies mission and import title")
    @MainActor
    func prepareForNewSessionPreselectingMission() {
        let mission = PlannedMission(
            title: "Parliament Vote",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        let importVM = ImportViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        importVM.prepareForNewSession(preselectingMission: mission)

        #expect(importVM.preselectedMissionID == mission.id)
        #expect(importVM.appliedFlatMissionID == mission.id)
        #expect(importVM.configuration.importTitle == "Parliament Vote")

        importVM.clearPreselectedMission()
        #expect(importVM.preselectedMissionID == nil)
        #expect(importVM.appliedFlatMissionID == nil)
    }

    @Test("QuickMissionPreset defaults to 2 hours, round-trips drag payload, and persists in MissionPlanStore")
    @MainActor
    func quickMissionPresetDefaultsAndPersistence() async throws {
        #expect(PlannedMission.defaultDurationMinutes == 120)
        #expect(QuickMissionPreset.defaults.allSatisfy { $0.durationMinutes == 120 })

        let custom = QuickMissionPreset(
            title: "Cup Final",
            colorHex: MissionColorPreset.rose.rawValue,
            durationMinutes: 150,
            keywords: ["football", "cup"],
            matchMode: .team,
            defaultEvent: "NM Cup",
            defaultCity: "Oslo",
            defaultSublocation: "Ullevaal Stadion",
            shootNotes: "Gate 4 press entrance"
        )
        #expect(QuickMissionPreset.presetID(fromDragPayload: custom.dragPayload) == custom.id)
        #expect(QuickMissionPreset.presetID(fromDragPayload: "random text") == nil)

        let start = utcDate(2026, 12, 23, 14, 0)
        let generated = custom.makeMission(startDate: start)
        #expect(generated.title == "Cup Final")
        #expect(generated.endDate.timeIntervalSince(generated.startDate) == 150 * 60)
        #expect(generated.metadata.keywords == ["football", "cup"])
        #expect(generated.metadata.event == "NM Cup")
        #expect(generated.metadata.city == "Oslo")
        #expect(generated.metadata.sublocation == "Ullevaal Stadion")
        #expect(generated.matchConfiguration?.mode == .team)
        #expect(generated.shootNotes == "Gate 4 press entrance")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickPresetStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mission_plans.json")

        let store = MissionPlanStore(storageURL: file)
        await store.loadIfNeeded()
        store.upsertQuickPreset(custom)
        await store.flushPendingSave()

        let reloaded = MissionPlanStore(storageURL: file)
        await reloaded.loadIfNeeded()
        let loadedCustom = try #require(reloaded.quickPreset(withID: custom.id))
        #expect(loadedCustom == custom)
    }

    @Test("MissionTrackLayouter preserves wall-clock minutes across DST transitions and finds seams past contained clips")
    func timelineLayoutDSTWallClockAndContainedSeams() throws {
        var osloCalendar = Calendar(identifier: .gregorian)
        osloCalendar.timeZone = try #require(TimeZone(identifier: "Europe/Oslo"))

        // Spring-forward day (2026-03-29: 02:00 jumps to 03:00 — 23-hour day)
        let springDay = try #require(osloCalendar.date(from: DateComponents(year: 2026, month: 3, day: 29)))
        let springNoon = MissionTrackLayouter.wallClockDate(onDayStart: springDay, minuteOffset: 12 * 60, calendar: osloCalendar)
        let springEnd = MissionTrackLayouter.wallClockDate(onDayStart: springDay, minuteOffset: 23 * 60 + 30, calendar: osloCalendar)
        let springMission = PlannedMission(title: "Spring DST", startDate: springNoon, endDate: springEnd)
        let springLayout = MissionTrackLayouter.layout(missions: [springMission], onDay: springDay, calendar: osloCalendar)
        #expect(springLayout.clips.first?.startMinuteInDay == 12 * 60)
        #expect(springLayout.clips.first?.endMinuteInDay == 23 * 60 + 30)

        // Fall-back day (2026-10-25: 02:00 repeats — 25-hour day)
        let fallDay = try #require(osloCalendar.date(from: DateComponents(year: 2026, month: 10, day: 25)))
        let fallNoon = MissionTrackLayouter.wallClockDate(onDayStart: fallDay, minuteOffset: 12 * 60, calendar: osloCalendar)
        let fallEnd = MissionTrackLayouter.wallClockDate(onDayStart: fallDay, minuteOffset: 23 * 60 + 30, calendar: osloCalendar)
        let fallMission = PlannedMission(title: "Fall DST", startDate: fallNoon, endDate: fallEnd)
        let fallLayout = MissionTrackLayouter.layout(missions: [fallMission], onDay: fallDay, calendar: osloCalendar)
        #expect(fallLayout.clips.first?.startMinuteInDay == 12 * 60)
        #expect(fallLayout.clips.first?.endMinuteInDay == 23 * 60 + 30)

        // Flush seam between clip A (09:00-12:00) and clip C (12:00-15:00) despite contained clip B (10:00-11:00)
        let normalDay = try #require(osloCalendar.date(from: DateComponents(year: 2026, month: 6, day: 15)))
        let clipA = PlannedMission(
            title: "Morning",
            startDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 9 * 60, calendar: osloCalendar),
            endDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 12 * 60, calendar: osloCalendar)
        )
        let clipB = PlannedMission(
            title: "Sub-event",
            startDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 10 * 60, calendar: osloCalendar),
            endDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 11 * 60, calendar: osloCalendar)
        )
        let clipC = PlannedMission(
            title: "Afternoon",
            startDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 12 * 60, calendar: osloCalendar),
            endDate: MissionTrackLayouter.wallClockDate(onDayStart: normalDay, minuteOffset: 15 * 60, calendar: osloCalendar)
        )
        let laidOut = MissionTrackLayouter.layout(missions: [clipA, clipB, clipC], onDay: normalDay, calendar: osloCalendar)
        let seams = MissionTrackLayouter.seams(in: laidOut.clips)
        #expect(seams.contains { $0.leftClipID == clipA.id && $0.rightClipID == clipC.id && $0.indicatorMinute == 12 * 60 })
    }

    @Test("Default New Mission placeholder is never stamped into IPTC Headline on ingest")
    func defaultNewMissionPlaceholderNotStampedAsHeadline() {
        let placeholder = PlannedMission(
            title: "New Mission",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0),
            prioritizedPeople: [MissionPerson(name: "Ola Nordmann")]
        )
        #expect(placeholder.effectiveMetadataForIngest().title == nil)
        #expect(!placeholder.hasPreprogrammedMetadata)

        let titled = PlannedMission(
            title: "City Council",
            startDate: utcDate(2026, 12, 22, 10, 0),
            endDate: utcDate(2026, 12, 22, 12, 0)
        )
        #expect(titled.effectiveMetadataForIngest().title == "City Council")
        #expect(titled.hasPreprogrammedMetadata)
    }

    @Test("reconcileOpenedFolder propagates rescheduled mission dates onto offline linked folders")
    @MainActor
    func reconcileOpenedFolderPropagatesRescheduledDates() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReconcileDates-\(UUID().uuidString)", isDirectory: true)
        let folder = tempDir.appendingPathComponent("Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MissionPlanStore(storageURL: tempDir.appendingPathComponent("plans.json"))
        let originalStart = utcDate(2026, 12, 22, 10, 0)
        let originalEnd = utcDate(2026, 12, 22, 12, 0)
        let rescheduledStart = utcDate(2026, 12, 22, 14, 0)
        let rescheduledEnd = utcDate(2026, 12, 22, 16, 0)

        let olderTime = Date().addingTimeInterval(-120)
        let newerTime = Date().addingTimeInterval(-5)
        let mission = store.upsert(PlannedMission(
            title: "Briefing",
            startDate: rescheduledStart,
            endDate: rescheduledEnd,
            linkedFolderPaths: [folder.standardizedFileURL.path],
            updatedAt: newerTime
        ), syncLinkedFolders: false, touchUpdatedAt: false)

        let staleContext = FolderMissionContext(
            missionID: mission.id,
            missionTitle: "Briefing",
            scheduledStart: originalStart,
            scheduledEnd: originalEnd,
            linkedAt: olderTime,
            updatedAt: olderTime
        )
        try await FolderMissionContextService.shared.save(staleContext, to: folder)

        let reconciled = await store.reconcileOpenedFolder(folder, loadedContext: staleContext)
        #expect(reconciled.scheduledStart == rescheduledStart)
        #expect(reconciled.scheduledEnd == rescheduledEnd)
        await store.flushPendingSave()
    }

    @Test("MissionPlanStore merges pre-load quick preset edits against persisted disk presets")
    @MainActor
    func missionPlanStoreMergesPreLoadQuickPresetEdits() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PresetPreLoadMerge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeFile = tempDir.appendingPathComponent("mission_plans.json")
        let presetA = QuickMissionPreset(title: "Disk Preset A", durationMinutes: 90)
        let presetB = QuickMissionPreset(title: "Disk Preset B", durationMinutes: 120)
        let presetC = QuickMissionPreset(title: "Pre-load New Preset", durationMinutes: 60)

        // Seed disk with presetA and presetB
        let seedStore = MissionPlanStore(storageURL: storeFile)
        await seedStore.loadIfNeeded()
        for existing in seedStore.quickPresets {
            seedStore.deleteQuickPreset(id: existing.id)
        }
        seedStore.upsertQuickPreset(presetA)
        seedStore.upsertQuickPreset(presetB)
        await seedStore.flushPendingSave()

        // Mutate before loadIfNeeded() completes: edit A, delete B, add C
        let freshStore = MissionPlanStore(storageURL: storeFile)
        var editedA = presetA
        editedA.title = "Disk Preset A (Edited)"
        freshStore.upsertQuickPreset(editedA)
        freshStore.deleteQuickPreset(id: presetB.id)
        freshStore.upsertQuickPreset(presetC)
        await freshStore.loadIfNeeded()
        await freshStore.flushPendingSave()

        #expect(freshStore.quickPresets.map(\.id) == [presetA.id, presetC.id])
        #expect(freshStore.quickPresets.first?.title == "Disk Preset A (Edited)")

        // Explicit reset before load discards disk presets and keeps defaults + post-reset additions
        let resetStore = MissionPlanStore(storageURL: storeFile)
        let postResetPreset = QuickMissionPreset(title: "After Reset", durationMinutes: 45)
        resetStore.resetQuickPresetsToDefaults()
        resetStore.upsertQuickPreset(postResetPreset)
        await resetStore.loadIfNeeded()
        await resetStore.flushPendingSave()

        #expect(resetStore.quickPresets.map(\.id) == QuickMissionPreset.defaults.map(\.id) + [postResetPreset.id])
    }

    @Test("QuickMissionPreset.makeMission respects DST wall-clock endDate")
    func quickMissionPresetMakeMissionRespectsDSTWallClockEndDate() throws {
        var osloCalendar = Calendar(identifier: .gregorian)
        osloCalendar.timeZone = try #require(TimeZone(identifier: "Europe/Oslo"))

        let preset = QuickMissionPreset(
            title: "Early Shift",
            durationMinutes: 180,
            keywords: ["news"]
        )

        // Fall-back day (2026-10-25 in Europe/Oslo): 01:00 + 3h wall-clock = 04:00 (4 elapsed hours)
        let fallDay = try #require(osloCalendar.date(from: DateComponents(year: 2026, month: 10, day: 25)))
        let fallStart = MissionTrackLayouter.wallClockDate(onDayStart: fallDay, minuteOffset: 60, calendar: osloCalendar)
        let fallEnd = MissionTrackLayouter.wallClockDate(
            onDayStart: fallDay,
            minuteOffset: min(24 * 60, 60 + preset.clampedDurationMinutes),
            calendar: osloCalendar
        )
        let fallMission = preset.makeMission(startDate: fallStart, endDate: fallEnd)
        #expect(osloCalendar.component(.hour, from: fallMission.startDate) == 1)
        #expect(osloCalendar.component(.hour, from: fallMission.endDate) == 4)
        #expect(fallMission.endDate == fallEnd)

        // Spring-forward day (2026-03-29 in Europe/Oslo): 01:00 + 3h wall-clock = 04:00 (2 elapsed hours)
        let springDay = try #require(osloCalendar.date(from: DateComponents(year: 2026, month: 3, day: 29)))
        let springStart = MissionTrackLayouter.wallClockDate(onDayStart: springDay, minuteOffset: 60, calendar: osloCalendar)
        let springEnd = MissionTrackLayouter.wallClockDate(
            onDayStart: springDay,
            minuteOffset: min(24 * 60, 60 + preset.clampedDurationMinutes),
            calendar: osloCalendar
        )
        let springMission = preset.makeMission(startDate: springStart, endDate: springEnd)
        #expect(osloCalendar.component(.hour, from: springMission.startDate) == 1)
        #expect(osloCalendar.component(.hour, from: springMission.endDate) == 4)
        #expect(springMission.endDate == springEnd)
    }

    @Test("Deliver, Planning, and Analysis suppress hidden-selection commands appropriately")
    func workspaceHiddenSelectionCommandSuppression() {
        // Deliver suppresses mutation commands against the hidden Browser selection
        #expect(MainViewMode.deliver.suppressesHiddenSelectionCommand(.deleteSelected))
        #expect(MainViewMode.deliver.suppressesHiddenSelectionCommand(.setRating(.five)))
        #expect(MainViewMode.deliver.suppressesHiddenSelectionCommand(.pasteIPTCMetadata))

        // Planning suppresses hidden-folder export/upload/navigation commands
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.uploadSelected))
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.renderSelected))
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.openInExternalEditor))
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.selectNextImage))
        #expect(MainViewMode.planning.suppressesHiddenSelectionCommand(.selectPreviousImage))

        // Analysis suppresses hidden-folder export/upload commands while keeping adjacent image navigation
        #expect(MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.uploadSelected))
        #expect(MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.renderSelected))
        #expect(MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.writeAllPendingMetadata))
        #expect(!MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.selectNextImage))
        #expect(!MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.selectPreviousImage))
    }

    @Test("MissionMatchConfiguration equality detects roster, kit color, and sport updates in team snapshots")
    func missionMatchConfigurationDetectsTeamSnapshotChanges() {
        let teamID = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let teamA = Team(
            id: teamID,
            name: "Rosenborg",
            primaryColor: TeamKitColor(r: 1, g: 1, b: 1),
            sport: .football,
            roster: [RosterPlayer(number: 9, playerName: "Player One")],
            createdAt: timestamp,
            updatedAt: timestamp
        )
        var teamB = teamA
        teamB.roster.append(RosterPlayer(number: 10, playerName: "Player Two"))

        let configA = MissionMatchConfiguration(mode: .team, homeTeamID: teamID, homeTeamSnapshot: teamA)
        let configB = MissionMatchConfiguration(mode: .team, homeTeamID: teamID, homeTeamSnapshot: teamB)
        #expect(configA != configB)

        var teamC = teamA
        teamC.primaryColor = TeamKitColor(r: 0, g: 0, b: 0)
        let configC = MissionMatchConfiguration(mode: .team, homeTeamID: teamID, homeTeamSnapshot: teamC)
        #expect(configA != configC)
    }

    @Test("Holding Space while dragging out a new mission clip moves it in time and releasing resumes resizing")
    func dragCreationSpacebarRepositioning() {
        let day = utcDate(2026, 12, 22, 0, 0)
        let neighbor = PlannedMission(
            title: "Morning Briefing",
            startDate: utcDate(2026, 12, 22, 8, 0),
            endDate: utcDate(2026, 12, 22, 10, 0)
        )
        let otherClips = MissionTrackLayouter.layout(missions: [neighbor], onDay: day, calendar: fixedCalendar).clips

        // Start dragging left-to-right from 11:00 to 13:00 (2h duration).
        var (session, _) = MissionClipDragCreationSession.begin(
            day: day,
            rawAnchorMinute: 11 * 60,
            rawCurrentMinute: 13 * 60,
            otherClips: otherClips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 11 * 60)
        #expect(session.endMinute == 13 * 60)
        #expect(session.durationMinutes == 120)
        #expect(!session.isSpaceRepositioning)
        #expect(!session.hasRepositionedWithSpace)

        // Hold Space and drag left by ~50 min: clip moves flush to neighbor end (10:00) with snap guide.
        session.beginSpaceMove()
        #expect(session.isSpaceRepositioning)
        #expect(session.hasRepositionedWithSpace)
        let snapGuide = session.update(
            rawCurrentMinute: 12 * 60 + 10,
            otherClips: otherClips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 10 * 60)
        #expect(session.endMinute == 12 * 60)
        #expect(session.durationMinutes == 120)
        #expect(snapGuide == 10 * 60)

        // Release Space: anchor stays at 10:00 and continuing to drag adjusts duration.
        session.endSpaceMove()
        #expect(!session.isSpaceRepositioning)
        _ = session.update(
            rawCurrentMinute: 14 * 60,
            otherClips: otherClips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 10 * 60)
        #expect(session.endMinute == 14 * 60)
        #expect(session.durationMinutes == 240)

        // Hold Space a second time and clamp against the right timeline boundary without shrinking.
        session.beginSpaceMove()
        _ = session.update(
            rawCurrentMinute: 24 * 60,
            otherClips: otherClips,
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 20 * 60)
        #expect(session.endMinute == 24 * 60)
        #expect(session.durationMinutes == 240)

        let committed = session.resolvedCommitRange(snapMinutes: 15, minMinute: 6 * 60, maxMinute: 24 * 60)
        #expect(committed.startMinute == 20 * 60)
        #expect(committed.endMinute == 24 * 60)
    }

    @Test("Spacebar drag repositioning preserves right-to-left drag direction and ignores modified Space chords")
    func dragCreationSpacebarRightToLeftAndKeyMatcher() {
        let day = utcDate(2026, 12, 22, 0, 0)

        // Drag right-to-left from 15:00 to 13:00 (anchor is right edge 15:00).
        var (session, _) = MissionClipDragCreationSession.begin(
            day: day,
            rawAnchorMinute: 15 * 60,
            rawCurrentMinute: 13 * 60,
            otherClips: [],
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 13 * 60)
        #expect(session.endMinute == 15 * 60)

        // Hold Space and move +1h right -> 14:00–16:00 (anchor moves to 16:00).
        session.beginSpaceMove()
        _ = session.update(
            rawCurrentMinute: 14 * 60,
            otherClips: [],
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 14 * 60)
        #expect(session.endMinute == 16 * 60)

        // Release Space and drag left to 12:00 -> right edge stays anchored at 16:00.
        session.endSpaceMove()
        _ = session.update(
            rawCurrentMinute: 12 * 60,
            otherClips: [],
            snapMinutes: 15,
            minMinute: 6 * 60,
            maxMinute: 24 * 60
        )
        #expect(session.startMinute == 12 * 60)
        #expect(session.endMinute == 16 * 60)

        // Key matcher allows bare Space (and Caps Lock / Shift) but never swallows Cmd/Ctrl/Opt-Space.
        #expect(MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 49, modifiers: []))
        #expect(MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 49, modifiers: [.shift]))
        #expect(!MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 49, modifiers: [.command]))
        #expect(!MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 49, modifiers: [.control]))
        #expect(!MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 49, modifiers: [.option]))
        #expect(!MissionClipDragCreationSession.isSpaceRepositionKeyDown(keyCode: 53, modifiers: []))
    }

    @Test("Post-drag Space grace window suppresses buffered bare Space without swallowing modified chords or text typing")
    func postDragSpaceKeyDownSuppression() {
        // Buffered bare Space during grace window is suppressed.
        #expect(MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [], isRepeat: false, isSpaceKeyHeld: false, inGraceWindow: true, isEditingText: false
        ))
        // Held Space repeat after grace window is still suppressed until keyUp.
        #expect(MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [], isRepeat: true, isSpaceKeyHeld: true, inGraceWindow: false, isEditingText: false
        ))
        // Fresh bare Space after grace window passes through.
        #expect(!MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [], isRepeat: false, isSpaceKeyHeld: true, inGraceWindow: false, isEditingText: false
        ))
        // Modified Space chords (e.g. Cmd+Space / Opt+Space / Ctrl+Space) are never swallowed even during grace window.
        #expect(!MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [.command], isRepeat: false, isSpaceKeyHeld: true, inGraceWindow: true, isEditingText: false
        ))
        #expect(!MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [.option], isRepeat: false, isSpaceKeyHeld: false, inGraceWindow: true, isEditingText: false
        ))
        #expect(!MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [.control], isRepeat: false, isSpaceKeyHeld: false, inGraceWindow: true, isEditingText: false
        ))
        // Space typed after focusing a text editor is never swallowed even during grace window.
        #expect(!MissionClipDragCreationSession.shouldSuppressPostDragSpaceKeyDown(
            keyCode: 49, modifiers: [], isRepeat: false, isSpaceKeyHeld: true, inGraceWindow: true, isEditingText: true
        ))
    }
}
