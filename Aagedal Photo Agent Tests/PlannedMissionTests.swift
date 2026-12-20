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
}
