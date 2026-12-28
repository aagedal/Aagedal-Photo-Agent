import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Template editor preview evaluator")
@MainActor
struct TemplatePreviewEvaluatorTests {

    @Test("Resolves variables, person titles, list separators, and provenance spans on typical preset")
    func resolvesTypicalVariablesAndSpans() {
        let sample = TemplatePreviewSamplePreset.typical.makeInput(defaultInitials: "TR")
        let template = MetadataTemplate(
            name: "Editorial",
            fields: [
                TemplateField(fieldKey: "title", templateValue: "{field:event} ({seq:3})"),
                TemplateField(
                    fieldKey: "description",
                    templateValue: "{field:city}: {persons:titleFirst}. {voiceMemoTranscript} ({filename}/{initials})"
                ),
                TemplateField(fieldKey: "keywords", templateValue: "editorial, {initials}{dateCreated:YYYYMMDD}"),
            ]
        )

        var separators = VariableListSeparatorSettings.default
        separators.personFinalSeparator = " og "

        let results = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sample,
            mode: .replace,
            resolveVariables: true,
            listSeparators: separators
        )

        #expect(results.count == 3)
        #expect(results[0].resolvedText == "Press Conference (001)")
        #expect(results[0].spans.map(\.variableToken) == ["{field:event}", "{seq:3}"])

        #expect(
            results[1].resolvedText
                == "Oslo: statsminister Jonas Gahr Støre og innsatsleder Jørgen Oksvold. The prime minister addresses reporters outside City Hall. (IMG_4023/TR)"
        )
        #expect(results[1].spans.count == 5)
        #expect(results[1].unrecognizedTokens.isEmpty)
        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("{persons:title}"))
        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("{persons:titleFirst}"))
        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("{persons:titleAfter}"))
        #expect(MetadataTemplatePlaceholderDetector.unrecognizedTokens(in: "{persons:title} {persons:titleFirst} {persons:titleAfter}").isEmpty)

        #expect(results[2].resolvedText == "editorial, TR20260315")
    }

    @Test("Applies conditional affixes in prose fields and omits them when empty on sparse preset")
    func conditionalAffixesAndOverrides() {
        let typical = TemplatePreviewSamplePreset.typical.makeInput()
        let sparse = TemplatePreviewSamplePreset.sparse.makeInput()

        let globalAffixes = [
            VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: ": "),
            VariableAffixRule(variableToken: "{persons}", prefix: "Pictured: ", suffix: "."),
        ]

        let template = MetadataTemplate(
            name: "Conditional Affixes",
            fields: [
                TemplateField(
                    fieldKey: "description",
                    templateValue: "{field:city}{persons}",
                    variableAffixes: [
                        VariableAffixRule(variableToken: "{field:city}", prefix: "[", suffix: "] ")
                    ]
                ),
                TemplateField(
                    fieldKey: "extendedDescription",
                    templateValue: "{field:city}{persons}",
                    variableAffixes: [
                        VariableAffixRule(variableToken: "{field:city}", prefix: "", suffix: "", isEnabled: false)
                    ]
                ),
            ]
        )

        let typicalResults = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: typical,
            mode: .replace,
            resolveVariables: true,
            globalAffixes: globalAffixes
        )
        #expect(typicalResults[0].resolvedText == "[Oslo] Pictured: Jonas Gahr Støre, Jørgen Oksvold.")
        #expect(typicalResults[0].usesCustomAffixes)
        #expect(typicalResults[1].resolvedText == "OsloPictured: Jonas Gahr Støre, Jørgen Oksvold.")

        let sparseResults = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sparse,
            mode: .replace,
            resolveVariables: true,
            globalAffixes: globalAffixes
        )
        #expect(sparseResults[0].resolvedText == "")
        #expect(sparseResults[0].emptyVariableTokens == ["{field:city}", "{persons}"])
    }

    @Test("Resolves non-prose fields before prose fields so cross-field references see template outputs")
    func crossFieldResolutionOrder() {
        let sparse = TemplatePreviewSamplePreset.sparse.makeInput()
        let template = MetadataTemplate(
            name: "GPS Cascade",
            fields: [
                TemplateField(fieldKey: "description", templateValue: "Shot in {field:city}, {field:country}."),
                TemplateField(fieldKey: "city", templateValue: "{gps:city}"),
                TemplateField(fieldKey: "country", templateValue: "{gps:country}"),
            ]
        )

        let results = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sparse,
            mode: .replace,
            resolveVariables: true
        )

        #expect(results[1].resolvedText == "Oslo")
        #expect(results[2].resolvedText == "Norway")
        #expect(results[0].resolvedText == "Shot in Oslo, Norway.")
    }

    @Test("Honors Replace, Fill Empty, and Append apply modes")
    func applyModes() {
        let sample = TemplatePreviewSamplePreset.typical.makeInput()
        let template = MetadataTemplate(
            name: "Mode Test",
            fields: [
                TemplateField(fieldKey: "title", templateValue: "New Headline"),
                TemplateField(fieldKey: "extendedDescription", templateValue: "Alt text for {field:city}"),
                TemplateField(fieldKey: "description", templateValue: ""),
                TemplateField(fieldKey: "keywords", templateValue: "Oslo, breaking"),
            ]
        )

        let fillEmpty = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sample,
            mode: .fillEmpty,
            resolveVariables: true
        )
        #expect(fillEmpty[0].wasSkippedByFillEmpty)
        #expect(fillEmpty[0].resolvedText == "Press conference at City Hall")
        #expect(!fillEmpty[1].wasSkippedByFillEmpty)
        #expect(fillEmpty[1].resolvedText == "Alt text for Oslo")
        #expect(fillEmpty[2].wasSkippedByFillEmpty)
        #expect(fillEmpty[2].resolvedText == "Opening remarks from the podium.")
        #expect(fillEmpty[3].wasSkippedByFillEmpty)

        let append = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sample,
            mode: .append,
            resolveVariables: true
        )
        #expect(append[0].resolvedText == "Press conference at City Hall New Headline")
        #expect(append[3].resolvedText == "politics, press conference, Oslo, breaking")

        let replace = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sample,
            mode: .replace,
            resolveVariables: true
        )
        #expect(replace[2].wasCleared)
        #expect(replace[2].resolvedText == "")
    }

    @Test("Supports raw un-resolved mode, sports number, enum formatting, and diagnostics")
    func rawModeSportsAndDiagnostics() {
        let sports = TemplatePreviewSamplePreset.sports.makeInput()
        let template = MetadataTemplate(
            name: "Sports",
            fields: [
                TemplateField(fieldKey: "description", templateValue: "#{number} / (number) — {initals}"),
                TemplateField(fieldKey: "city", templateValue: "{voiceMemoTranscript}"),
                TemplateField(fieldKey: "digitalSourceType", templateValue: DigitalSourceType.digitalCapture.rawValue),
                TemplateField(fieldKey: "urgency", templateValue: "1"),
                TemplateField(fieldKey: "imageSupplier", templateValue: #"[{"name":"Agency","identifier":"AG-1"}]"#),
            ]
        )

        let resolved = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sports,
            mode: .replace,
            resolveVariables: true
        )
        #expect(resolved[0].resolvedText == "#9 / 9 — {initals}")
        #expect(resolved[0].unrecognizedTokens == ["{initals}"])
        #expect(resolved[1].hasIncompatibleVoiceMemoToken)
        #expect(resolved[2].displayText == DigitalSourceType.digitalCapture.displayName)
        #expect(resolved[3].displayText == "1 — Most urgent")
        #expect(resolved[4].unrecognizedTokens.isEmpty)
        #expect(resolved[4].displayText == "Agency · AG-1")

        let raw = TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sports,
            mode: .replace,
            resolveVariables: false
        )
        #expect(raw[0].resolvedText == "#{number} / (number) — {initals}")
        #expect(raw[0].spans.isEmpty)
    }
}

@Suite("Template variable autocomplete")
@MainActor
struct TemplateVariableAutocompleteTests {

    @Test("Detects { trigger at end, mid-string, and with existing closing brace while ignoring closed/whitespace/JSON")
    func triggerDetection() {
        let openOnly = TemplateVariableAutocomplete.context(in: "Photo in {", selection: NSRange(location: 10, length: 0))
        #expect(openOnly == TemplateVariableAutocompleteContext(
            replacementRange: NSRange(location: 9, length: 1),
            query: "",
            triggerLocation: 9
        ))

        let midString = TemplateVariableAutocomplete.context(in: "Shot in {per on Sunday", selection: NSRange(location: 12, length: 0))
        #expect(midString == TemplateVariableAutocompleteContext(
            replacementRange: NSRange(location: 8, length: 4),
            query: "per",
            triggerLocation: 8
        ))

        let beforeClosingBrace = TemplateVariableAutocomplete.context(in: "By {per} today", selection: NSRange(location: 7, length: 0))
        #expect(beforeClosingBrace == TemplateVariableAutocompleteContext(
            replacementRange: NSRange(location: 3, length: 5),
            query: "per",
            triggerLocation: 3
        ))

        // Closed variable, whitespace after '{', non-empty selection, and structured JSON all suppress autocomplete.
        #expect(TemplateVariableAutocomplete.context(in: "{persons}", selection: NSRange(location: 9, length: 0)) == nil)
        #expect(TemplateVariableAutocomplete.context(in: "{ persons", selection: NSRange(location: 9, length: 0)) == nil)
        #expect(TemplateVariableAutocomplete.context(in: "{per", selection: NSRange(location: 1, length: 3)) == nil)
        #expect(TemplateVariableAutocomplete.context(in: #"[{"name":"Agency"}]"#, selection: NSRange(location: 2, length: 0)) == nil)
    }

    @Test("Ranks matching variables and filters incompatible voiceMemoTranscript by field")
    func suggestionRankingAndCompatibility() {
        let personsMatches = TemplateVariableAutocomplete.suggestions(for: "persons", fieldKey: "description")
        #expect(personsMatches.first?.variable == "{persons}")
        #expect(personsMatches.prefix(4).map(\.variable).contains("{persons:titleFirst}"))
        #expect(personsMatches.prefix(4).map(\.variable).contains("{persons:titleAfter}"))

        let titleFirstMatches = TemplateVariableAutocomplete.suggestions(for: "titleFirst", fieldKey: "description")
        #expect(titleFirstMatches.first?.variable == "{persons:titleFirst}")

        let cityMatches = TemplateVariableAutocomplete.suggestions(for: "city", fieldKey: "description")
        #expect(cityMatches.prefix(2).map(\.variable).contains("{field:city}"))
        #expect(cityMatches.prefix(2).map(\.variable).contains("{gps:city}"))

        let voiceInDescription = TemplateVariableAutocomplete.suggestions(for: "voice", fieldKey: "description")
        #expect(voiceInDescription.contains { $0.variable == "{voiceMemoTranscript}" })

        let voiceInCity = TemplateVariableAutocomplete.suggestions(for: "voice", fieldKey: "city")
        #expect(!voiceInCity.contains { $0.variable == "{voiceMemoTranscript}" })
    }

    @Test("Applies suggestion cleanly without duplicate braces and selects FORMAT placeholder")
    func applyingSuggestions() throws {
        let text = "Ålesund — {per} today"
        let caret = ("Ålesund — {per" as NSString).length
        let ctx = try #require(TemplateVariableAutocomplete.context(in: text, selection: NSRange(location: caret, length: 0)))

        let applied = TemplateVariableAutocomplete.applying("{persons:titleFirst}", to: text, context: ctx)
        #expect(applied.text == "Ålesund — {persons:titleFirst} today")
        #expect(applied.newSelection == NSRange(location: ("Ålesund — {persons:titleFirst}" as NSString).length, length: 0))

        let dateText = "Date: {dat"
        let dateCtx = try #require(TemplateVariableAutocomplete.context(in: dateText, selection: NSRange(location: (dateText as NSString).length, length: 0)))
        let dateApplied = TemplateVariableAutocomplete.applying("{date:FORMAT}", to: dateText, context: dateCtx)
        #expect(dateApplied.text == "Date: {date:FORMAT}")
        #expect((dateApplied.text as NSString).substring(with: dateApplied.newSelection) == "FORMAT")
    }

    @Test("Mid-token caret inside closed variable replaces entire token cleanly and bracketed wire templates remain active")
    func midTokenAndBracketedTemplates() throws {
        let midText = "By {persons} today"
        let midCaret = ("By {per" as NSString).length
        let midCtx = try #require(TemplateVariableAutocomplete.context(in: midText, selection: NSRange(location: midCaret, length: 0)))
        let midApplied = TemplateVariableAutocomplete.applying("{persons:titleFirst}", to: midText, context: midCtx)
        #expect(midApplied.text == "By {persons:titleFirst} today")

        let bracketed = "[OSLO] {per"
        let bracketCtx = try #require(TemplateVariableAutocomplete.context(in: bracketed, selection: NSRange(location: (bracketed as NSString).length, length: 0)))
        #expect(bracketCtx.query == "per")
        #expect(TemplateEditorView.unrecognizedVariableTokens(in: "[AP] {flename}") == ["{flename}"])
    }

    @Test("Preview expands {gps:city} in referenceBase before resolving list fields and supports {field:headline}")
    func previewExpandsPreTokensBeforeListAndHeadlineAlias() {
        var sample = TemplatePreviewSamplePreset.typical.makeInput()
        sample.hasGPS = true
        sample.gpsCity = "Tromsø"
        sample.title = "Arctic Summit"

        let template = MetadataTemplate(
            name: "Wire",
            fields: [
                TemplateField(fieldKey: "city", templateValue: "{gps:city}"),
                TemplateField(fieldKey: "keywords", templateValue: "news, {field:city}"),
                TemplateField(fieldKey: "description", templateValue: "{field:headline} in {field:city}"),
            ]
        )
        let results = TemplatePreviewEvaluator.evaluate(template: template, sample: sample)
        let byKey = Dictionary(uniqueKeysWithValues: results.map { ($0.fieldKey, $0) })
        #expect(byKey["keywords"]?.resolvedText == "news, Tromsø")
        #expect(byKey["description"]?.resolvedText == "Arctic Summit in Tromsø")

        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("{voiceMemoTranscript}"))
        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("{number}"))
        #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("Player (number)"))

        let interpolator = PresetVariableInterpolator()
        var meta = IPTCMetadata()
        meta.personShown = ["Ada"]
        #expect(interpolator.resolve("{field:city {persons}", existingMetadata: meta) == "{field:city Ada")
    }
}
