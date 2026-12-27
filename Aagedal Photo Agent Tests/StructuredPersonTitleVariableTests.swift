import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Structured People Titles & List Variable Separators")
struct StructuredPersonTitleVariableTests {

    // MARK: - Parser & Serializer

    @Test("@title lines attach to their owning node and round-trip cleanly")
    func titleParseAndSerializeRoundTrip() {
        let input = """
        [Regjeringen]
        \tJonas Gahr Støre
        \t\t@statsminister
        \t\t{Store}
        \t\t#politikk
        \tJørgen Oksvold
        \t\t@innsatsleder
        """

        let roots = StructuredKeywordParser.parseString(input)
        #expect(roots.count == 1)
        let regjeringen = roots[0]
        #expect(regjeringen.isContainer)
        #expect(regjeringen.children.count == 2)

        let store = regjeringen.children[0]
        #expect(store.name == "Jonas Gahr Støre")
        #expect(store.title == "statsminister")
        #expect(store.synonyms == ["Store"])
        #expect(store.relatedKeywords == ["politikk"])

        let oksvold = regjeringen.children[1]
        #expect(oksvold.name == "Jørgen Oksvold")
        #expect(oksvold.title == "innsatsleder")

        let serialized = StructuredKeywordSerializer.serialize(roots)
        #expect(serialized == input + "\n")

        let reparsed = StructuredKeywordParser.parseString(serialized)
        #expect(reparsed[0].children[0].title == "statsminister")
        #expect(reparsed[0].children[1].title == "innsatsleder")
    }

    @Test("Orphan top-level @title lines are ignored and leading @ in names is escaped")
    func orphanAndEscapedAtSign() {
        let orphanInput = "@orphan\nJonas Gahr Støre\n"
        let orphanParsed = StructuredKeywordParser.parseString(orphanInput)
        #expect(orphanParsed.count == 1)
        #expect(orphanParsed[0].name == "Jonas Gahr Støre")
        #expect(orphanParsed[0].title == nil)

        let tree = [
            StructuredKeyword(name: "Sosiale medier", kind: .container, children: [
                StructuredKeyword(name: "@nrknyheter", kind: .keyword, title: "nyhetskonto"),
            ]),
        ]
        let serialized = StructuredKeywordSerializer.serialize(tree)
        #expect(serialized == "[Sosiale medier]\n\t\\@nrknyheter\n\t\t@nyhetskonto\n")

        let reparsed = StructuredKeywordParser.parseString(serialized)
        #expect(reparsed[0].children[0].name == "@nrknyheter")
        #expect(reparsed[0].children[0].title == "nyhetskonto")
    }

    // MARK: - StructuredKeywordService lookups

    @MainActor
    @Test("StructuredKeywordService indexes titles by canonical name and synonym and searches titles")
    func serviceTitleLookupAndSearch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("structured-titles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try await KeywordListsStoreStorageOverride.$current.withValue(root) {
            let service = StructuredKeywordService(key: .structuredPersonShown, includesAncestors: false)
            try await service.saveTree([
                StructuredKeyword(name: "Politikk", kind: .container, children: [
                    StructuredKeyword(
                        name: "Jonas Gahr Støre",
                        kind: .keyword,
                        title: "statsminister",
                        synonyms: ["Store"]
                    ),
                    StructuredKeyword(
                        name: "Jørgen Oksvold",
                        kind: .keyword,
                        title: "innsatsleder"
                    ),
                    StructuredKeyword(name: "Ola Nordmann", kind: .keyword),
                ]),
            ])

            #expect(service.title(forName: "Jonas Gahr Støre") == "statsminister")
            #expect(service.title(forName: "jonas gahr støre") == "statsminister")
            #expect(service.title(forName: "store") == "statsminister")
            #expect(service.title(forName: "Ola Nordmann") == nil)
            #expect(service.containsNameOrSynonym("Jørgen Oksvold"))
            #expect(!service.containsNameOrSynonym("Unknown Person"))

            let searchHits = service.search("statsminister")
            #expect(searchHits.map(\.node.name) == ["Jonas Gahr Støre"])

            let snapshot = service.allTitlesByNormalizedName()
            #expect(snapshot[VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre")] == "statsminister")
            #expect(snapshot[VariableListSeparatorSettings.normalizedPersonKey("Store")] == "statsminister")
            #expect(snapshot[VariableListSeparatorSettings.normalizedPersonKey("Ola Nordmann")] == nil)
        }
    }

    // MARK: - Variable Interpolation & List Separators

    @Test("Person title variables format title-only, titleFirst, and titleAfter with defaults")
    func personTitleVariablesDefaultSeparators() {
        let titles: [String: String] = [
            VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
            VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
        ]
        var meta = IPTCMetadata()
        meta.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold"]

        let interpolator = PresetVariableInterpolator(personTitles: titles)
        #expect(interpolator.resolve("{persons}", existingMetadata: meta) == "Jonas Gahr Støre, Jørgen Oksvold")
        #expect(interpolator.resolve("{persons:title}", existingMetadata: meta) == "statsminister, innsatsleder")
        #expect(interpolator.resolve("{persons:titleFirst}", existingMetadata: meta) == "statsminister Jonas Gahr Støre, innsatsleder Jørgen Oksvold")
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: meta) == "Jonas Gahr Støre, statsminister; Jørgen Oksvold, innsatsleder")
    }

    @Test("Mixed titled/untitled people and no-title fallback behavior")
    func mixedAndFallbackBehavior() {
        let titles: [String: String] = [
            VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
        ]
        var mixed = IPTCMetadata()
        mixed.personShown = ["Jonas Gahr Støre", "Ola Nordmann"]

        let interpolator = PresetVariableInterpolator(personTitles: titles)
        #expect(interpolator.resolve("{persons:title}", existingMetadata: mixed) == "statsminister")
        #expect(interpolator.resolve("{persons:titleFirst}", existingMetadata: mixed) == "statsminister Jonas Gahr Støre, Ola Nordmann")
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: mixed) == "Jonas Gahr Støre, statsminister; Ola Nordmann")

        // When no one has a title:
        var untitled = IPTCMetadata()
        untitled.personShown = ["Ola Nordmann", "Kari Nordmann"]
        #expect(interpolator.resolve("{persons:title}", existingMetadata: untitled) == "")
        // Default: falls back to normal person separator (", ")
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: untitled) == "Ola Nordmann, Kari Nordmann")

        // When fallback is disabled: keeps titleAfter separator ("; ")
        let noFallback = VariableListSeparatorSettings(personTitleAfterFallbackToPersonSeparator: false)
        let strictInterpolator = PresetVariableInterpolator(personTitles: titles, listSeparators: noFallback)
        #expect(strictInterpolator.resolve("{persons:titleAfter}", existingMetadata: untitled) == "Ola Nordmann; Kari Nordmann")
    }

    @Test("Custom separators and final separator (' og ') apply to people and keywords")
    func customFinalSeparators() {
        let titles: [String: String] = [
            VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
            VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
            VariableListSeparatorSettings.normalizedPersonKey("Ola Nordmann"): "politimester",
        ]
        let separators = VariableListSeparatorSettings(
            personSeparator: ", ",
            personFinalSeparator: " og ",
            personTitleAfterSeparator: "; ",
            personTitleAfterFinalSeparator: " og ",
            personTitleAfterFallbackToPersonSeparator: true,
            keywordSeparator: " / ",
            keywordFinalSeparator: " & "
        )
        let interpolator = PresetVariableInterpolator(personTitles: titles, listSeparators: separators)

        var two = IPTCMetadata()
        two.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold"]
        two.keywords = ["politikk", "Oslo"]
        #expect(interpolator.resolve("{persons}", existingMetadata: two) == "Jonas Gahr Støre og Jørgen Oksvold")
        #expect(interpolator.resolve("{persons:titleFirst}", existingMetadata: two) == "statsminister Jonas Gahr Støre og innsatsleder Jørgen Oksvold")
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: two) == "Jonas Gahr Støre, statsminister og Jørgen Oksvold, innsatsleder")
        #expect(interpolator.resolve("{keywords}", existingMetadata: two) == "politikk & Oslo")

        var three = IPTCMetadata()
        three.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold", "Ola Nordmann"]
        three.keywords = ["politikk", "pressekonferanse", "Oslo"]
        #expect(interpolator.resolve("{persons}", existingMetadata: three) == "Jonas Gahr Støre, Jørgen Oksvold og Ola Nordmann")
        #expect(interpolator.resolve("{persons:title}", existingMetadata: three) == "statsminister, innsatsleder og politimester")
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: three) == "Jonas Gahr Støre, statsminister; Jørgen Oksvold, innsatsleder og Ola Nordmann, politimester")
        #expect(interpolator.resolve("{keywords}", existingMetadata: three) == "politikk / pressekonferanse & Oslo")
        #expect(interpolator.resolve("{field:personShown}", existingMetadata: three) == "Jonas Gahr Støre, Jørgen Oksvold og Ola Nordmann")
        #expect(interpolator.resolve("{field:keywords}", existingMetadata: three) == "politikk / pressekonferanse & Oslo")

        // Fallback when no titles match respects personFinalSeparator (" og ")
        var untitledTwo = IPTCMetadata()
        untitledTwo.personShown = ["A", "B"]
        #expect(interpolator.resolve("{persons:titleAfter}", existingMetadata: untitledTwo) == "A og B")
    }

    @Test("VariableListSeparatorSettingsStore persists custom values and clears defaults")
    func separatorSettingsStoreRoundTrip() {
        let suiteName = "VariableListSeparatorSettingsStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(VariableListSeparatorSettingsStore.load(from: defaults) == .default)

        let custom = VariableListSeparatorSettings(
            personSeparator: ", ",
            personFinalSeparator: " og ",
            personTitleAfterSeparator: "; ",
            personTitleAfterFinalSeparator: "",
            personTitleAfterFallbackToPersonSeparator: false,
            keywordSeparator: "; ",
            keywordFinalSeparator: ""
        )
        VariableListSeparatorSettingsStore.save(custom, to: defaults)
        #expect(VariableListSeparatorSettingsStore.load(from: defaults) == custom)

        VariableListSeparatorSettingsStore.save(.default, to: defaults)
        #expect(defaults.data(forKey: UserDefaultsKeys.variableListSeparators) == nil)
        #expect(VariableListSeparatorSettingsStore.load(from: defaults) == .default)
    }

    // MARK: - Provenance Spans & hasVariables

    @Test("VariableSpanResolver tracks person title tokens, detects title/separator staleness, and reprocesses in place")
    func spanResolverTracksAndReprocessesPersonTitleTokens() {
        let resolver = VariableSpanResolver()
        var meta = IPTCMetadata()
        meta.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold"]

        let initialTitles: [String: String] = [
            VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
            VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
        ]
        let affixes = [
            VariableAffixRule(variableToken: "{persons:titleAfter}", prefix: "På bildet: ", suffix: "."),
        ]

        let first = resolver.resolveTemplate(
            "Pressekonferanse. {persons:titleAfter}",
            context: VariableSpanResolutionContext(
                existingMetadata: meta,
                globalAffixes: affixes,
                applyAffixes: true,
                personTitles: initialTitles,
                listSeparators: .default
            )
        )
        #expect(first.text == "Pressekonferanse. På bildet: Jonas Gahr Støre, statsminister; Jørgen Oksvold, innsatsleder.")
        #expect(first.provenance.spans.count == 1)
        #expect(first.provenance.spans[0].variableToken == "{persons:titleAfter}")

        // Update a person's title and final separator -> span becomes stale and reprocesses cleanly.
        let updatedTitles: [String: String] = [
            VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "partileder",
            VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
        ]
        let updatedSeparators = VariableListSeparatorSettings(
            personTitleAfterSeparator: "; ",
            personTitleAfterFinalSeparator: " og "
        )
        let updatedContext = VariableSpanResolutionContext(
            existingMetadata: meta,
            globalAffixes: affixes,
            applyAffixes: true,
            personTitles: updatedTitles,
            listSeparators: updatedSeparators
        )

        let staleness = resolver.evaluateStaleness(for: first.provenance.spans[0], context: updatedContext)
        #expect(staleness == .stale(
            newRawValue: "Jonas Gahr Støre, partileder og Jørgen Oksvold, innsatsleder",
            newRenderedText: "På bildet: Jonas Gahr Støre, partileder og Jørgen Oksvold, innsatsleder."
        ))

        let reprocessed = resolver.reprocess(
            text: first.text,
            provenance: first.provenance,
            context: updatedContext
        )
        #expect(reprocessed.text == "Pressekonferanse. På bildet: Jonas Gahr Støre, partileder og Jørgen Oksvold, innsatsleder.")
        #expect(reprocessed.provenance.isValid(for: reprocessed.text))
    }

    @MainActor
    @Test("MetadataViewModel.hasVariables recognizes {persons:title}, {persons:titleFirst}, and {persons:titleAfter}")
    func metadataViewModelDetectsNewPersonTitleTokens() {
        for token in ["{persons:title}", "{persons:titleFirst}", "{persons:titleAfter}"] {
            let meta = IPTCMetadata(description: "Caption with \(token)")
            #expect(MetadataViewModel.containsVariables(meta))
        }
    }

    @Test("Multiline titles are sanitized to single lines and container titles are not serialized")
    func multilineTitleSanitizationAndContainerSafety() {
        let person = StructuredKeyword(name: "Jonas Gahr Støre", kind: .keyword, title: "statsminister\nArbeiderpartiet")
        #expect(person.title == "statsminister Arbeiderpartiet")

        let container = StructuredKeyword(name: "Regjeringen", kind: .container, title: "should not emit", children: [person])
        let serialized = StructuredKeywordSerializer.serialize([container])
        #expect(serialized == "[Regjeringen]\n\tJonas Gahr Støre\n\t\t@statsminister Arbeiderpartiet\n")

        let reparsed = StructuredKeywordParser.parseString(serialized)
        #expect(reparsed.count == 1)
        #expect(reparsed[0].children.count == 1)
        #expect(reparsed[0].children[0].title == "statsminister Arbeiderpartiet")
    }

    @MainActor
    @Test("StructuredKeywordService matches NFD and NFC names consistently across contains, title, and search")
    func serviceNFDNFCConsistency() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("structured-nfd-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try await KeywordListsStoreStorageOverride.$current.withValue(root) {
            let service = StructuredKeywordService(key: .structuredPersonShown, includesAncestors: false)
            try await service.saveTree([
                StructuredKeyword(name: "Ren\u{00E9} Hansen", kind: .keyword, title: "fotograf"),
            ])

            let nfdName = "Rene\u{0301} Hansen"
            #expect(service.containsNameOrSynonym(nfdName))
            #expect(service.canonicalName(forNameOrSynonym: nfdName) == "Ren\u{00E9} Hansen")
            #expect(service.title(forName: nfdName) == "fotograf")
            #expect(service.search("Rene\u{0301}").map(\.node.name) == ["Ren\u{00E9} Hansen"])
        }
    }

    @Test("FTPUploadView.resolveVariables keeps comma-delimited list splitting when custom prose separators are configured")
    func ftpListFieldsIgnoreCustomProseFinalSeparators() async {
        let separators = VariableListSeparatorSettings(
            personSeparator: ", ",
            personFinalSeparator: " og ",
            keywordSeparator: "; ",
            keywordFinalSeparator: " & "
        )
        let interpolator = PresetVariableInterpolator(listSeparators: separators)

        var meta = IPTCMetadata()
        meta.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold"]
        meta.description = "På bildet: {persons}"
        meta.keywords = ["{persons}"]

        let result = await FTPUploadView.resolveVariables(
            in: meta,
            filename: "IMG_0001.JPG",
            interpolator: interpolator
        )
        #expect(result.resolved.description == "På bildet: Jonas Gahr Støre og Jørgen Oksvold")
        #expect(result.resolved.keywords == ["Jonas Gahr Støre", "Jørgen Oksvold"])
    }

    @MainActor
    @Test("MetadataViewModel.reprocessSingleProvenanceSpan preserves person titles and custom list separators")
    func reprocessSingleSpanPreservesTitlesAndSeparators() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("single-span-titles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let imageURL = root.appendingPathComponent("photo.jpg")
        try Data().write(to: imageURL)

        let previousSeparators = VariableListSeparatorSettingsStore.load()
        defer { VariableListSeparatorSettingsStore.save(previousSeparators) }

        try await KeywordListsStoreStorageOverride.$current.withValue(root) {
            try await StructuredKeywordService.personShown.saveTree([
                StructuredKeyword(name: "Jonas Gahr Støre", kind: .keyword, title: "statsminister"),
                StructuredKeyword(name: "Jørgen Oksvold", kind: .keyword, title: "innsatsleder"),
            ])

            let customSeparators = VariableListSeparatorSettings(
                personTitleAfterSeparator: "; ",
                personTitleAfterFinalSeparator: " og "
            )
            VariableListSeparatorSettingsStore.save(customSeparators)

            let resolver = VariableSpanResolver()
            var meta = IPTCMetadata()
            meta.personShown = ["Jonas Gahr Støre", "Jørgen Oksvold"]
            let initial = resolver.resolveTemplate(
                "Caption: {persons:titleAfter}",
                context: VariableSpanResolutionContext(
                    existingMetadata: meta,
                    applyAffixes: true,
                    personTitles: StructuredKeywordService.personShown.allTitlesByNormalizedName(),
                    listSeparators: .default
                )
            )
            meta.description = initial.text

            let vm = MetadataViewModel(
                readService: SwiftExifReadService(),
                writeEngine: SwiftExifWriteEngine()
            )
            vm.currentFolderURL = root
            vm.selectedURLs = [imageURL]
            vm.selectedCount = 1
            vm.editingMetadata = meta
            var prov = MetadataVariableProvenance()
            prov.setFieldProvenance(initial.provenance, for: MetadataFieldID.description.rawValue)
            vm.variableProvenance = prov

            // Now update Jonas's title so the span is stale under both title and custom final separator.
            try await StructuredKeywordService.personShown.saveTree([
                StructuredKeyword(name: "Jonas Gahr Støre", kind: .keyword, title: "partileder"),
                StructuredKeyword(name: "Jørgen Oksvold", kind: .keyword, title: "innsatsleder"),
            ])

            let spanID = try #require(initial.provenance.spans.first?.id)
            await withCheckedContinuation { continuation in
                vm.reprocessSingleProvenanceSpan(
                    id: spanID,
                    in: MetadataFieldID.description.rawValue,
                    commitsImmediately: false,
                    onComplete: { continuation.resume() }
                )
            }

            #expect(
                vm.editingMetadata.description
                    == "Caption: Jonas Gahr Støre, partileder og Jørgen Oksvold, innsatsleder"
            )
        }
        await StructuredKeywordService.personShown.reload()
    }
}
