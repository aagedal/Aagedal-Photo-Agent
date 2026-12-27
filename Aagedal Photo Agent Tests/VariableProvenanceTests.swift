import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Variable Provenance & Conditional Affixes")
struct VariableProvenanceTests {
    private let resolver = VariableSpanResolver()

    @Test("Conditional prefixes and suffixes are omitted when empty and expand atomically on re-process")
    func conditionalAffixesEmptyToNonEmptyAndBack() {
        let rules = [
            VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: ", "),
            VariableAffixRule(variableToken: "{field:country}", prefix: "", suffix: ". "),
            VariableAffixRule(variableToken: "{persons}", prefix: "Personer i Bildet: ", suffix: ""),
        ]

        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.country = "Norway"
        meta.personShown = []

        let template = "{field:city}{field:country}Press conference.\n{persons}"
        let first = resolver.resolveTemplate(
            template,
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                globalAffixes: rules,
                applyAffixes: true,
                templateName: "News Standard"
            )
        )

        #expect(first.text == "Oslo, Norway. Press conference.\n")
        #expect(first.provenance.spans.count == 3)
        #expect(first.provenance.spans[0].renderedText == "Oslo, ")
        #expect(first.provenance.spans[1].renderedText == "Norway. ")
        #expect(first.provenance.spans[2].isEmptyAnchor)
        #expect(first.provenance.spans[2].variableToken == "{persons}")
        #expect(first.provenance.spans[2].location == (first.text as NSString).length)
        #expect(first.provenance.isValid(for: first.text))

        // Add people later -> {persons} should become stale, then expand with its conditional prefix.
        meta.personShown = ["Ada Nilsen", "Jonas Dahl"]
        let contextWithPeople = VariableSpanResolutionContext(
            existingMetadata: meta,
            globalAffixes: rules,
            applyAffixes: true
        )
        let staleness = resolver.evaluateStaleness(for: first.provenance.spans[2], context: contextWithPeople)
        #expect(staleness == .stale(
            newRawValue: "Ada Nilsen, Jonas Dahl",
            newRenderedText: "Personer i Bildet: Ada Nilsen, Jonas Dahl"
        ))

        let second = resolver.reprocess(
            text: first.text,
            provenance: first.provenance,
            context: contextWithPeople
        )
        #expect(second.text == "Oslo, Norway. Press conference.\nPersoner i Bildet: Ada Nilsen, Jonas Dahl")
        #expect(second.provenance.spans.count == 3)
        #expect(second.provenance.spans[2].renderedText == "Personer i Bildet: Ada Nilsen, Jonas Dahl")
        #expect(second.provenance.isValid(for: second.text))

        // Removing people collapses the entire span including "Personer i Bildet: " back to an empty anchor.
        meta.personShown = []
        let third = resolver.reprocess(
            text: second.text,
            provenance: second.provenance,
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                globalAffixes: rules,
                applyAffixes: true
            )
        )
        #expect(third.text == "Oslo, Norway. Press conference.\n")
        #expect(third.provenance.spans[2].isEmptyAnchor)
    }

    @Test("Per-field template overrides take precedence and can suppress global affix rules")
    func perFieldOverridesAndSuppression() {
        let globalRules = [
            VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: ", "),
            VariableAffixRule(variableToken: "{persons}", prefix: "Personer i Bildet: ", suffix: ""),
        ]
        let overrides = [
            VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: "", isEnabled: false),
            VariableAffixRule(variableToken: "{persons}", prefix: "Pictured: ", suffix: "."),
        ]

        var meta = IPTCMetadata()
        meta.city = "Bergen"
        meta.personShown = ["Lina Berg"]

        let result = resolver.resolveTemplate(
            "Live from {field:city}. {persons}",
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                globalAffixes: globalRules,
                fieldAffixOverrides: overrides,
                applyAffixes: true
            )
        )

        #expect(result.text == "Live from Bergen. Pictured: Lina Berg.")
        #expect(result.provenance.spans[0].hasCustomAffixes == true)
        #expect(result.provenance.spans[0].suffix == "")
        #expect(result.provenance.spans[1].hasCustomAffixes == true)
        #expect(result.provenance.spans[1].prefix == "Pictured: ")
    }

    @Test("Conditional affixes only apply to Description and Extended Description, not Headline or City")
    func affixesScopedToProseFieldsOnly() async throws {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.personShown = ["Ada Nilsen"]
        meta.title = "Breaking in {field:city}"
        meta.description = "{field:city}{persons}"
        meta.extendedDescription = "{persons}"

        let options = VariableMetadataOptions(
            ordinaryMode: .historyOnly,
            credentialMode: .historyOnly,
            rawMode: .historyOnly,
            credentialRawMode: .historyOnly,
            initials: "TA",
            addJobIDToKeywords: false,
            approvedKeywords: [:],
            strictKeywords: false,
            globalAffixes: [
                VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: ", "),
                VariableAffixRule(variableToken: "{persons}", prefix: "Personer i Bildet: ", suffix: ""),
            ]
        )

        let input = VariableMetadataResolutionInput(
            metadata: meta,
            imageURL: URL(fileURLWithPath: "/tmp/IMG_0001.jpg"),
            filename: "IMG_0001.jpg",
            sequenceIndex: 1,
            options: options
        )
        let output = try await VariableMetadataResolver.resolveWithProvenance(input)

        // Headline must NOT receive the ", " suffix from global rules.
        #expect(output.metadata.title == "Breaking in Oslo")
        // Description & Extended Description DO receive conditional affixes and tracked provenance.
        #expect(output.metadata.description == "Oslo, Personer i Bildet: Ada Nilsen")
        #expect(output.metadata.extendedDescription == "Personer i Bildet: Ada Nilsen")
        #expect(output.provenance?.fieldProvenance(for: "description")?.spans.count == 2)
        #expect(output.provenance?.fieldProvenance(for: "extendedDescription")?.spans.count == 1)
    }

    @Test("Edits outside shift spans, edits inside detach spans, and deleting drops spans")
    func editTrackingShiftsDetachesAndDrops() {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.personShown = ["Ada Nilsen"]

        let resolved = resolver.resolveTemplate(
            "{field:city} — {persons}",
            context: VariableSpanResolutionContext(existingMetadata: meta)
        )
        #expect(resolved.text == "Oslo — Ada Nilsen")
        var text = resolved.text
        var prov = resolved.provenance

        // 1. Insert strictly before the first span -> both spans shift right cleanly.
        let prefix = "Breaking: "
        let afterPrefix = prefix + text
        prov.applyEdit(in: text, range: NSRange(location: 0, length: 0), replacement: prefix, newText: afterPrefix)
        text = afterPrefix
        #expect(prov.spans.count == 2)
        #expect(prov.spans[0].location == (prefix as NSString).length)
        #expect(prov.isValid(for: text))

        // 2. Edit strictly inside the first span ("Oslo" -> "Oslo City") -> first span detaches, second shifts.
        let osloRange = (text as NSString).range(of: "Oslo")
        let insideEditRange = NSRange(location: osloRange.location + 2, length: 0)
        let afterInside = (text as NSString).replacingCharacters(in: insideEditRange, with: "X")
        prov.applyEdit(in: text, range: insideEditRange, replacement: "X", newText: afterInside)
        text = afterInside
        #expect(prov.spans.count == 1)
        #expect(prov.spans[0].variableToken == "{persons}")
        #expect(prov.isValid(for: text))

        // Re-processing must NOT overwrite the detached manual edit, while still updating {persons}!
        meta.city = "Trondheim"
        meta.personShown = ["Jonas Dahl"]
        let reprocessed = resolver.reprocess(
            text: text,
            provenance: prov,
            context: VariableSpanResolutionContext(existingMetadata: meta)
        )
        #expect(reprocessed.text == "Breaking: OsXlo — Jonas Dahl")
        #expect(reprocessed.provenance.spans.count == 1)

        // 3. Delete the remaining span -> binding is dropped.
        var prov3 = reprocessed.provenance
        let spanRange = prov3.spans[0].range
        let afterDelete = (reprocessed.text as NSString).replacingCharacters(in: spanRange, with: "")
        prov3.applyEdit(in: reprocessed.text, range: spanRange, replacement: "", newText: afterDelete)
        #expect(prov3.spans.isEmpty)
        #expect(prov3.lastResolvedText == afterDelete)
    }

    @Test("External edit reconciliation respects external text and archives previous anchors in history")
    func externalEditRespectedAndArchived() {
        var meta = IPTCMetadata()
        meta.personShown = ["Ada Nilsen"]
        let resolved = resolver.resolveTemplate(
            "Caption: {persons}",
            context: VariableSpanResolutionContext(existingMetadata: meta)
        )
        let provenance = MetadataVariableProvenance(fields: ["description": resolved.provenance])

        // Simulate Photo Mechanic rewriting description externally.
        var externalMeta = meta
        externalMeta.description = "Edited externally in Photo Mechanic."

        let (reconciled, modifiedFields) = provenance.reconciling(with: externalMeta)
        #expect(modifiedFields == ["description"])
        #expect(reconciled.fieldProvenance(for: "description") == nil)
        #expect(reconciled.historySnapshots.count == 1)
        #expect(reconciled.historySnapshots[0].previousText == "Caption: Ada Nilsen")
        #expect(reconciled.historySnapshots[0].previousProvenance.spans.count == 1)
        #expect(reconciled.historySnapshots[0].previousProvenance.spans[0].variableToken == "{persons}")
    }

    @Test("GPS place staleness detects coordinate changes without network calls, and point-in-time tokens stay fresh")
    func stalenessForGPSAndPointInTimeTokens() {
        var meta = IPTCMetadata()
        meta.latitude = 59.9139
        meta.longitude = 10.7522

        let initial = resolver.resolveTemplate(
            "{date:yyyy-MM-dd} {gps:city}",
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                gpsPlace: (city: "Oslo", country: "Norway"),
                now: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        #expect(initial.text == "2023-11-14 Oslo")
        #expect(initial.provenance.spans.count == 2)

        // Same coordinates, later date -> both stay fresh.
        let laterSameCoords = VariableSpanResolutionContext(
            existingMetadata: meta,
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        #expect(resolver.evaluateStaleness(for: initial.provenance.spans[0], context: laterSameCoords) == .fresh)
        #expect(resolver.evaluateStaleness(for: initial.provenance.spans[1], context: laterSameCoords) == .fresh)

        // Different coordinates -> {gps:city} flips to staleNeedsAsyncLookup while {date} stays fresh.
        meta.latitude = 60.3913
        meta.longitude = 5.3221
        let movedContext = VariableSpanResolutionContext(existingMetadata: meta)
        #expect(resolver.evaluateStaleness(for: initial.provenance.spans[0], context: movedContext) == .fresh)
        #expect(resolver.evaluateStaleness(for: initial.provenance.spans[1], context: movedContext) == .staleNeedsAsyncLookup)
    }

    @Test("Single-span update splices only the targeted span and shifts subsequent spans cleanly")
    func singleSpanUpdatePreservesOtherSpans() {
        var meta = IPTCMetadata()
        meta.city = "Oslo"
        meta.personShown = ["Ada"]

        let first = resolver.resolveTemplate(
            "{field:city}: {persons}",
            context: VariableSpanResolutionContext(existingMetadata: meta)
        )
        #expect(first.text == "Oslo: Ada")

        meta.city = "Bergen"
        meta.personShown = ["Jonas"]
        let updated = resolver.reprocessSingleSpan(
            id: first.provenance.spans[0].id,
            in: first.text,
            provenance: first.provenance,
            context: VariableSpanResolutionContext(existingMetadata: meta)
        )
        #expect(updated?.text == "Bergen: Ada")
        #expect(updated?.provenance.spans.count == 2)
        #expect(updated?.provenance.spans[1].renderedText == "Ada")
        #expect(updated?.provenance.isValid(for: updated?.text ?? "") == true)
    }

    @Test("MetadataSidecar persists variable provenance cleanly in .meta.json without breaking schema v1")
    func sidecarProvenanceRoundTripAndEmptyAnchorSave() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VariableProvenanceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("IMG_0042.JPG")
        try Data("stub".utf8).write(to: imageURL)

        let resolved = resolver.resolveTemplate(
            "{persons}",
            context: VariableSpanResolutionContext(
                existingMetadata: IPTCMetadata(),
                globalAffixes: [VariableAffixRule(variableToken: "{persons}", prefix: "Personer i Bildet: ")]
            )
        )
        #expect(resolved.text == "")
        #expect(resolved.provenance.spans.count == 1)
        #expect(resolved.provenance.spans[0].isEmptyAnchor)

        let provenance = MetadataVariableProvenance(fields: ["description": resolved.provenance])
        let service = MetadataSidecarService()
        let saved = try await service.saveVariableProvenanceSerialized(
            provenance,
            fallbackMetadata: IPTCMetadata(),
            for: imageURL,
            in: tempDir
        )
        #expect(saved?.pendingChanges == false)
        #expect(saved?.schemaVersion == 1)

        let reloaded = service.loadSidecar(for: imageURL, in: tempDir)
        #expect(reloaded?.variableProvenance == provenance)
        #expect(reloaded?.variableProvenance?.fieldProvenance(for: "description")?.spans.first?.prefix == "Personer i Bildet: ")
    }

    @Test("XMP trailing-whitespace trimming preserves tracked spans and clamps trailing empty anchors")
    func xmpTrailingWhitespaceTrimmingPreservesSpans() {
        var meta = IPTCMetadata()
        meta.captureDate = "2026:11:10 12:00:00"
        let resolved = resolver.resolveTemplate(
            "{dateCaptured:YYYY-MM-DD} {field:country}, {field:city}: {voiceMemoTranscript}",
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                replaceMissingVoiceMemoTranscriptWithEmpty: true
            )
        )
        #expect(resolved.text == "2026-11-10 , : ")
        #expect(resolved.provenance.spans.count == 4)
        #expect(resolved.provenance.spans[3].location == 15)

        // XMP sidecars trim the trailing space after ": ".
        var xmpMeta = meta
        xmpMeta.description = "2026-11-10 , :"
        let provenance = MetadataVariableProvenance(fields: ["description": resolved.provenance])
        let (reconciled, externallyModified) = provenance.reconciling(with: xmpMeta)

        #expect(externallyModified.isEmpty)
        let aligned = reconciled.fieldProvenance(for: "description")
        #expect(aligned?.spans.count == 4)
        #expect(aligned?.lastResolvedText == "2026-11-10 , :")
        #expect(aligned?.spans[0].renderedText == "2026-11-10")
        #expect(aligned?.spans[3].location == 14)
        #expect(aligned?.isValid(for: "2026-11-10 , :") == true)
    }

    @Test("GPS change cascades from tracked City/Country spans into Description {field:country}/{field:city} on re-process")
    func gpsChangeCascadesThroughTrackedLocationFieldsIntoDescription() {
        var meta = IPTCMetadata()
        meta.captureDate = "2026:12:24 12:00:00"
        meta.latitude = 62.7375
        meta.longitude = 7.1591

        // Step 1: Initial template resolution with GPS at Malme, Norge.
        let initialContext = VariableSpanResolutionContext(
            existingMetadata: meta,
            gpsPlace: (city: "Malme", country: "Norge"),
            applyAffixes: false
        )
        let city1 = resolver.resolveTemplate("{gps:city}", context: initialContext)
        let country1 = resolver.resolveTemplate("{gps:country}", context: initialContext)
        meta.city = city1.text
        meta.country = country1.text

        let desc1 = resolver.resolveTemplate(
            "{dateCaptured:YYYY-MM-DD} {field:country}, {field:city}",
            context: VariableSpanResolutionContext(existingMetadata: meta, applyAffixes: true)
        )
        meta.description = desc1.text
        #expect(meta.city == "Malme")
        #expect(meta.country == "Norge")
        #expect(meta.description == "2026-12-24 Norge, Malme")

        // Step 2: Change GPS to Oslo, Norway -> City and Country spans become stale.
        meta.latitude = 59.9139
        meta.longitude = 10.7522
        let movedContext = VariableSpanResolutionContext(existingMetadata: meta, applyAffixes: false)
        #expect(resolver.evaluateStaleness(for: city1.provenance.spans[0], context: movedContext) == .staleNeedsAsyncLookup)
        #expect(resolver.evaluateStaleness(for: country1.provenance.spans[0], context: movedContext) == .staleNeedsAsyncLookup)

        // Step 3: Re-process City & Country first, then Description -> cascades cleanly!
        let reprocessLocationContext = VariableSpanResolutionContext(
            existingMetadata: meta,
            gpsPlace: (city: "Oslo", country: "Norway"),
            applyAffixes: false
        )
        let city2 = resolver.reprocess(text: meta.city ?? "", provenance: city1.provenance, context: reprocessLocationContext)
        let country2 = resolver.reprocess(text: meta.country ?? "", provenance: country1.provenance, context: reprocessLocationContext)
        meta.city = city2.text
        meta.country = country2.text

        let desc2 = resolver.reprocess(
            text: meta.description ?? "",
            provenance: desc1.provenance,
            context: VariableSpanResolutionContext(existingMetadata: meta, applyAffixes: true)
        )
        #expect(city2.text == "Oslo")
        #expect(country2.text == "Norway")
        #expect(desc2.text == "2026-12-24 Norway, Oslo")
    }

    @Test("New UI templates default to processInstantly == true")
    @MainActor
    func newTemplateDefaultsToProcessInstantly() {
        let vm = TemplateViewModel()
        vm.startEditing(nil)
        #expect(vm.editingTemplate.processInstantly == true)
    }
}
