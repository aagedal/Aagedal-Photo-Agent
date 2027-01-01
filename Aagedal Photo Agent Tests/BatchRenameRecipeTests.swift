import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Batch rename recipe engine")
struct BatchRenameRecipeTests {
    private let renderer = BatchRenameRecipeRenderer()

    @Test("Original-filename metadata is opt-in and legacy recipes remain off")
    func originalFilenameMetadataMigration() throws {
        let optedIn = BatchRenameRecipe(
            name: "Preserve",
            components: [.literal("renamed.jpg")],
            originalFilenameMetadata: .preserveInXMP
        )
        let roundTrip = try JSONDecoder().decode(
            BatchRenameRecipe.self,
            from: JSONEncoder().encode(optedIn)
        )
        #expect(roundTrip.originalFilenameMetadata == .preserveInXMP)

        var legacyObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(optedIn)) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "originalFilenameMetadata")
        let legacy = try JSONDecoder().decode(
            BatchRenameRecipe.self,
            from: JSONSerialization.data(withJSONObject: legacyObject)
        )
        #expect(legacy.originalFilenameMetadata == .doNotWrite)
    }

    @Test("Components resolve original name parts and configured sequence")
    func componentsAndSequence() {
        let recipe = BatchRenameRecipe(
            name: "Contact sheet",
            components: [
                .token(.originalStem),
                .literal("-"),
                .token(.sequence(BatchRenameSequence(start: 10, step: 5, padding: 4))),
                .literal("."),
                .token(.originalExtension),
            ],
            sanitization: .disabled
        )

        let result = renderer.evaluate(
            recipe,
            context: BatchRenameContext(originalFilename: "press.day.NEF", sequenceIndex: 2)
        )

        #expect(result.disposition == .rename)
        #expect(result.proposedFilename == "press.day-0020.NEF")
        #expect(result.missingValues.isEmpty)
    }

    @Test("Negative sequences retain their sign outside zero padding")
    func negativeSequencePadding() {
        let recipe = BatchRenameRecipe(
            name: "Countdown",
            components: [.token(.sequence(BatchRenameSequence(start: 1, step: -2, padding: 3)))],
            sanitization: .disabled
        )

        let result = renderer.evaluate(
            recipe,
            context: BatchRenameContext(originalFilename: "a.jpg", sequenceIndex: 2)
        )

        #expect(result.proposedFilename == "-003")
    }

    @Test("Date tokens use POSIX formatting, explicit timezone, aliases, and capture fallback")
    func deterministicDatesAndFallback() {
        let instant = Date(timeIntervalSince1970: 0)
        let recipe = BatchRenameRecipe(
            name: "Dates",
            components: [
                .token(.date(BatchRenameDateToken(
                    source: .capture(fallback: .fileModification),
                    format: "YYYYMMDD-HHmm"
                ))),
            ],
            sanitization: .disabled,
            timeZoneIdentifier: "Europe/Oslo"
        )

        let result = renderer.evaluate(
            recipe,
            context: BatchRenameContext(
                originalFilename: "a.jpg",
                fileModificationDate: instant
            )
        )

        #expect(result.proposedFilename == "19700101-0100")
    }

    @Test("Metadata, job title, and import title are independent typed tokens")
    func metadataAndWorkflowTitles() {
        let recipe = BatchRenameRecipe(
            name: "Desk",
            components: [
                .token(.metadata(.creator)), .literal("_"),
                .token(.metadata(.jobID)), .literal("_"),
                .token(.metadata(.cameraModel)), .literal("_"),
                .token(.metadata(.rating)), .literal("_"),
                .token(.metadata(.colorLabel)), .literal("_"),
                .token(.jobTitle), .literal("_"), .token(.importTitle),
            ],
            sanitization: .disabled
        )
        let context = BatchRenameContext(
            originalFilename: "a.nef",
            metadata: [
                .creator: "A. Reporter",
                .jobID: "JOB-7",
                .cameraModel: "Z 9",
                .rating: "5",
                .colorLabel: "Red",
            ],
            jobTitle: "Finals",
            importTitle: "Card A"
        )

        let result = renderer.evaluate(recipe, context: context)

        #expect(result.proposedFilename == "A. Reporter_JOB-7_Z 9_5_Red_Finals_Card A")
    }

    @Test("Every missing-value policy has an explicit preview outcome")
    func missingValuePolicies() {
        let components: [BatchRenameComponent] = [
            .token(.originalStem), .literal("-"), .token(.metadata(.event)),
        ]
        let context = BatchRenameContext(originalFilename: "original.jpg")

        let empty = renderer.evaluate(
            BatchRenameRecipe(
                name: "Empty",
                components: components,
                sanitization: .disabled,
                missingValuePolicy: .empty
            ),
            context: context
        )
        #expect(empty.disposition == .rename)
        #expect(empty.proposedFilename == "original-")
        #expect(empty.missingValues == [
            BatchRenameMissingValue(componentIndex: 2, token: .metadata(.event)),
        ])

        let fallback = renderer.evaluate(
            BatchRenameRecipe(
                name: "Fallback",
                components: components,
                sanitization: .disabled,
                missingValuePolicy: .fallback("unknown")
            ),
            context: context
        )
        #expect(fallback.disposition == .rename)
        #expect(fallback.proposedFilename == "original-unknown")

        let preserved = renderer.evaluate(
            BatchRenameRecipe(
                name: "Preserve",
                components: components,
                missingValuePolicy: .preserveOriginal
            ),
            context: context
        )
        #expect(preserved.disposition == .preserveOriginal)
        #expect(preserved.proposedFilename == "original.jpg")

        let skipped = renderer.evaluate(
            BatchRenameRecipe(
                name: "Skip",
                components: components,
                missingValuePolicy: .skip
            ),
            context: context
        )
        #expect(skipped.disposition == .skip)
        #expect(skipped.proposedFilename == nil)

        let blocked = renderer.evaluate(
            BatchRenameRecipe(
                name: "Block",
                components: components,
                missingValuePolicy: .block
            ),
            context: context
        )
        #expect(blocked.disposition == .block)
        #expect(blocked.proposedFilename == nil)
        #expect(blocked.problems.isEmpty)
    }

    @Test("Literal and regular-expression substitutions run in declared order")
    func orderedSubstitutions() {
        let recipe = BatchRenameRecipe(
            name: "Ordered replacements",
            components: [.literal("IMG-12-IMG")],
            substitutions: [
                .literal(find: "IMG", replacement: "photo", caseSensitive: true),
                .regularExpression(
                    pattern: #"photo-(\d+)-photo"#,
                    replacement: "frame-$1",
                    caseInsensitive: false,
                    anchorsMatchLines: false
                ),
                .literal(find: "frame", replacement: "asset", caseSensitive: true),
            ],
            sanitization: .disabled
        )

        let result = renderer.evaluate(recipe, context: BatchRenameContext(originalFilename: "a.jpg"))

        #expect(result.proposedFilename == "asset-12")
    }

    @Test("Invalid regular expressions block evaluation with their stage index")
    func invalidRegularExpression() {
        let recipe = BatchRenameRecipe(
            name: "Invalid",
            components: [.literal("photo")],
            substitutions: [
                .literal(find: "x", replacement: "y"),
                .regularExpression(pattern: "(", replacement: ""),
            ]
        )

        let result = renderer.evaluate(recipe, context: BatchRenameContext(originalFilename: "a.jpg"))

        #expect(result.disposition == .block)
        #expect(result.proposedFilename == nil)
        #expect(result.problems == [.invalidRegularExpression(stageIndex: 1, pattern: "(")])
    }

    /// Recipes can be imported and the preview renders every file on the main actor, so a
    /// catastrophic pattern must block that file within the time budget, not hang the sheet.
    @Test("Catastrophic regular expressions block with a timeout instead of hanging")
    func catastrophicRegularExpressionIsBounded() {
        let recipe = BatchRenameRecipe(
            name: "Shared",
            components: [.literal(String(repeating: "a", count: 40))],
            substitutions: [.regularExpression(pattern: "(a+)+b", replacement: "x")]
        )
        let started = ContinuousClock.now
        let result = renderer.evaluate(recipe, context: BatchRenameContext(originalFilename: "a.jpg"))
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(result.disposition == .block)
        #expect(result.proposedFilename == nil)
        #expect(result.problems == [.regularExpressionTimedOut(stageIndex: 0, pattern: "(a+)+b")])
    }

    @Test("Case, whitespace, sanitation, and Unicode normalization have a fixed pipeline")
    func textTransformPipeline() {
        let decomposed = "Cafe\u{301}  /  FINAL\tFile?.JPG"
        let recipe = BatchRenameRecipe(
            name: "Web",
            components: [.literal(decomposed)],
            caseConversion: .lowercase,
            whitespace: .replace(with: "-", collapseRuns: true),
            sanitization: .filesystemSafe(replacement: "_"),
            unicodeNormalization: .canonicalComposed
        )

        let result = renderer.evaluate(recipe, context: BatchRenameContext(originalFilename: "a.jpg"))

        #expect(result.proposedFilename == "café-_-final-file_.jpg")
        #expect(result.proposedFilename?.unicodeScalars.contains("\u{301}") == false)
    }

    @Test("Sanitation handles hidden names, unsafe replacements, controls, and empty results")
    func filesystemSanitizationEdgeCases() {
        let hiddenAllowed = BatchRenameRecipe(
            name: "Hidden",
            components: [.literal(".press")],
            sanitization: .filesystemSafe(allowHiddenFiles: true)
        )
        #expect(renderer.evaluate(
            hiddenAllowed,
            context: BatchRenameContext(originalFilename: "a.jpg")
        ).proposedFilename == ".press")

        let safe = BatchRenameRecipe(
            name: "Safe",
            components: [.literal(" /\u{0}: ")],
            sanitization: .filesystemSafe(replacement: "/", emptyFilenameFallback: "fallback/name")
        )
        #expect(renderer.evaluate(
            safe,
            context: BatchRenameContext(originalFilename: "a.jpg")
        ).proposedFilename == "_")
    }

    @Test("Case conversion is locale-independent")
    func localeIndependentCaseConversion() {
        let recipe = BatchRenameRecipe(
            name: "Invariant case",
            components: [.literal("iı")],
            caseConversion: .uppercase,
            sanitization: .disabled
        )

        let result = renderer.evaluate(recipe, context: BatchRenameContext(originalFilename: "a.jpg"))

        #expect(result.proposedFilename == "II")
    }

    @Test("Recipes round-trip through Codable and reject unknown schema versions")
    func codableVersioning() throws {
        let recipe = BatchRenameRecipe(
            name: "Archive",
            components: [
                .token(.date(BatchRenameDateToken(source: .capture(fallback: .fileCreation)))),
                .literal("-"),
                .token(.metadata(.countryCode)),
            ],
            substitutions: [.literal(find: "NO", replacement: "NOR", caseSensitive: false)],
            caseConversion: .titleCase,
            whitespace: .replace(with: "_", collapseRuns: false),
            sanitization: .filesystemSafe(replacement: "-", allowHiddenFiles: true),
            missingValuePolicy: .fallback("missing"),
            unicodeNormalization: .compatibilityComposed,
            timeZoneIdentifier: "Europe/Oslo"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let data = try encoder.encode(recipe)
        let decoded = try JSONDecoder().decode(BatchRenameRecipe.self, from: data)

        #expect(decoded == recipe)

        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["schemaVersion"] = 999
        let futureData = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(BatchRenameRecipe.self, from: futureData)
        }
    }

    @Test("Overflowing or extreme sequences render as a missing token instead of trapping")
    func extremeSequencesDoNotTrap() {
        let cases: [(BatchRenameSequence, Int)] = [
            (BatchRenameSequence(start: .max, step: 1), 1),
            (BatchRenameSequence(start: 1, step: .max), 2),
            (BatchRenameSequence(start: .min, step: 0, padding: 3), 0),
            (BatchRenameSequence(start: 1, step: 1, padding: 1_000_000_000_000), 0),
        ]
        for (sequence, index) in cases {
            let recipe = BatchRenameRecipe(
                name: "Extreme",
                components: [.token(.sequence(sequence))],
                sanitization: .disabled
            )
            let result = renderer.evaluate(
                recipe,
                context: BatchRenameContext(originalFilename: "a.jpg", sequenceIndex: index)
            )
            #expect((result.proposedFilename?.count ?? 0) <= 32)
        }
        #expect(BatchRenameSequence(start: .min, step: 0, padding: 3).isWithinBounds == false)
        #expect(BatchRenameSequence(start: 1, step: 1, padding: 17).isWithinBounds == false)
        #expect(BatchRenameSequence(start: -1_000_000_000, step: 5, padding: 16).isWithinBounds)
    }

    @Test("Imported presets with out-of-range sequences are rejected")
    func outOfRangeSequenceRejected() {
        let recipe = BatchRenameRecipe(
            name: "Imported",
            components: [.token(.sequence(BatchRenameSequence(start: .max, step: 1)))],
            sanitization: .disabled
        )
        let io = BatchRenameRecipePresetIO()
        #expect(throws: BatchRenameRecipeValidationError.sequenceOutOfRange(componentIndex: 0)) {
            try io.validate(recipe, enforcingSequenceBounds: true)
        }
        #expect(throws: BatchRenameRecipeValidationError.sequenceOutOfRange(componentIndex: 0)) {
            try io.encode(BatchRenameRecipePreset(id: UUID(), recipe: recipe))
        }
        // Stored presets and sheet saves are not bounds-checked: a preset saved before the
        // bounds existed must not make the whole preset store fail to load.
        #expect(throws: Never.self) { try io.validate(recipe) }
    }

    @Test("Sanitization rejects dot and double-dot emptyFilenameFallback values")
    func sanitizationRejectsDotEmptyFilenameFallback() {
        for badFallback in [".", "..", "...", " . "] {
            let recipe = BatchRenameRecipe(
                name: "DotFallback",
                components: [.literal("...")],
                sanitization: BatchRenameSanitization(
                    enabled: true,
                    replacement: "",
                    collapseReplacementRuns: true,
                    allowHiddenFiles: false,
                    emptyFilenameFallback: badFallback
                )
            )
            let result = renderer.evaluate(
                recipe,
                context: BatchRenameContext(originalFilename: "IMG_0001.JPG", sequenceIndex: 0)
            )
            #expect(result.proposedFilename == "untitled")
        }
    }
}
