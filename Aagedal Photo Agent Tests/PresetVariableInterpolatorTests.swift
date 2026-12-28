import Testing
import Foundation
@testable import Aagedal_Photo_Agent

@Suite("PresetVariableInterpolator")
struct PresetVariableInterpolatorTests {
    private let interpolator = PresetVariableInterpolator()

    @Test("{initials} is replaced with the passed value")
    func initialsReplaced() {
        let result = interpolator.resolve("{initials}", initials: "TA")
        #expect(result == "TA")
    }

    @Test("{initials} resolves to empty string when unset")
    func initialsEmptyWhenUnset() {
        let result = interpolator.resolve("{initials}")
        #expect(result == "")
    }

    @Test("Approved voice memo transcript resolves as literal text")
    func approvedVoiceMemoTranscriptIsLiteral() {
        let reviewed = "Spoken {date} and {field:description} stay literal"
        let context = VoiceMemoTranscriptVariableContext(
            reviewedText: reviewed,
            generatedAt: Date(timeIntervalSince1970: 1),
            memoByteCount: 2,
            memoSHA256: String(repeating: "a", count: 64),
            associationProfileIdentifier: "test"
        )
        let result = interpolator.resolve(
            "Prefix {voiceMemoTranscript} suffix",
            voiceMemoTranscriptContext: context
        )

        #expect(result == "Prefix \(reviewed) suffix")
    }

    @Test("Voice memo transcript remains unresolved by default, and clears when replaceMissingVoiceMemoTranscriptWithEmpty is true")
    func missingVoiceMemoTranscriptContextBehavior() {
        #expect(interpolator.resolve("{voiceMemoTranscript}") == "{voiceMemoTranscript}")
        #expect(
            interpolator.resolve(
                "Oslo: {voiceMemoTranscript}",
                replaceMissingVoiceMemoTranscriptWithEmpty: true
            ) == "Oslo: "
        )
    }

    @Test("Voice memo transcript destinations reject typed and repeatable fields")
    func voiceMemoTranscriptDestinationPolicy() throws {
        #expect(VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: "description"))
        #expect(VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: "instructions"))
        #expect(!VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: "keywords"))
        #expect(!VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: "dateCreated"))
        #expect(!VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: "source"))

        var metadata = IPTCMetadata(description: "{voiceMemoTranscript}")
        #expect(try VoiceMemoTranscriptVariablePolicy.validateDestinations(in: metadata) == [.description])
        metadata.keywords = ["{voiceMemoTranscript}"]
        #expect(throws: VoiceMemoTranscriptVariableError.incompatibleDestinations([.keywords])) {
            try VoiceMemoTranscriptVariablePolicy.validateDestinations(in: metadata)
        }
    }

    @Test("Approved voice memo context propagates through recursive field references")
    func voiceMemoTranscriptResolvesThroughFieldReference() {
        var metadata = IPTCMetadata()
        metadata.event = "Memo: {voiceMemoTranscript}"
        let context = VoiceMemoTranscriptVariableContext(
            reviewedText: "Reviewed words",
            generatedAt: Date(timeIntervalSince1970: 1),
            memoByteCount: 2,
            memoSHA256: String(repeating: "a", count: 64),
            associationProfileIdentifier: "test"
        )

        #expect(interpolator.resolve(
            "{field:event}",
            existingMetadata: metadata,
            voiceMemoTranscriptContext: context
        ) == "Memo: Reviewed words")
    }

    @Test("Sports number caption token supports parenthesized and catalog spellings")
    func sportsNumberToken() {
        var metadata = IPTCMetadata()
        metadata.description = "Player (number), alternate {number}"
        let resolved = interpolator.resolvingSportsNumberVariables(in: metadata, number: "7, 9")
        #expect(resolved.description == "Player 7, 9, alternate 7, 9")

        let model = MetadataViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        model.editingMetadata.description = "Player (number)"
        #expect(model.hasVariables)
    }

    @Test("{initials} combines with a date format into a single keyword")
    func initialsWithDate() {
        let result = interpolator.resolve("{initials}{date:yyMMdd}", initials: "TA")

        let formatter = DateFormatter()
        formatter.dateFormat = "yyMMdd"
        let expected = "TA" + formatter.string(from: Date())
        #expect(result == expected)
    }

    @Test("Existing variables still resolve alongside {initials}")
    func existingVariablesUnaffected() {
        var metadata = IPTCMetadata()
        metadata.city = "Oslo"
        let result = interpolator.resolve("{initials}-{field:city}", existingMetadata: metadata, initials: "TA")
        #expect(result == "TA-Oslo")
    }

    @Test("Editorial role fields resolve by key and IPTC display alias")
    func editorialRoleFieldAliases() {
        let metadata = IPTCMetadata(
            creatorJobTitle: "Staff Photographer",
            descriptionWriter: "Night Desk",
            countryCode: "NOR"
        )

        let result = interpolator.resolve(
            "{field:creatorJobTitle}|{field:Authors Position}|{field:descriptionWriter}|{field:Caption Writer}|{field:Country Code}",
            existingMetadata: metadata
        )

        #expect(result == "Staff Photographer|Staff Photographer|Night Desk|Night Desk|NOR")
    }

    @Test("Organisation shown fields resolve by key and display label")
    func organisationShownFieldAliases() {
        let metadata = IPTCMetadata(
            organisationsShownNames: ["Example News", "Example Sport"],
            organisationsShownCodes: ["EXNEWS", "EXSPORT"]
        )

        let result = interpolator.resolve(
            "{field:organisationShownName}|{field:Organisation Shown Code}",
            existingMetadata: metadata
        )

        #expect(result == "Example News, Example Sport|EXNEWS, EXSPORT")
    }

    @Test("Ordered creators participate in field references and GPS-place discovery")
    func orderedCreatorsParticipateInVariables() async {
        let metadata = IPTCMetadata(
            creators: ["First Creator", "{gps:city}"]
        )

        #expect(interpolator.resolve(
            "{field:creator}",
            existingMetadata: metadata
        ) == "First Creator, {gps:city}")

        let resolved = await interpolator.resolvingGPSPlaceVariables(in: metadata)
        #expect(resolved.creators == ["First Creator"])
    }

    @Test("Variable discovery inspects every ordered creator")
    func variableDiscoveryInspectsEveryCreator() {
        let model = MetadataViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        model.editingMetadata.creators = ["First Creator", "{filename}"]

        #expect(model.hasVariables)
    }

    @Test("Rights fields resolve by key and display label")
    func rightsFieldAliases() {
        let metadata = IPTCMetadata(
            rightsUsageTerms: "Editorial use only",
            webStatementOfRights: "https://example.test/rights"
        )

        let result = interpolator.resolve(
            "{field:Usage Terms}|{field:Web Statement of Rights}",
            existingMetadata: metadata
        )

        #expect(result == "Editorial use only|https://example.test/rights")
    }

    @Test("Digital Image GUID resolves by key and display label")
    func digitalImageGUIDFieldAliases() {
        let metadata = IPTCMetadata(digitalImageGUID: "urn:uuid:photo-42")
        #expect(interpolator.resolve(
            "{field:digitalImageGUID}|{field:Digital Image GUID}",
            existingMetadata: metadata
        ) == "urn:uuid:photo-42|urn:uuid:photo-42")
    }

    @Test("Image Supplier Image ID resolves by key and display label")
    func imageSupplierImageIDFieldAliases() {
        let metadata = IPTCMetadata(imageSupplierImageID: "AGENCY-2026-0042")
        #expect(interpolator.resolve(
            "{field:imageSupplierImageID}|{field:Image Supplier Image ID}|{field:supplierImageID}",
            existingMetadata: metadata
        ) == "AGENCY-2026-0042|AGENCY-2026-0042|AGENCY-2026-0042")
    }

    @Test("Urgency resolves by field key")
    func urgencyFieldAlias() {
        let metadata = IPTCMetadata(urgency: 2)
        #expect(interpolator.resolve("{field:urgency}", existingMetadata: metadata) == "2")
    }

    @Test("Scene Codes resolve by key and display label")
    func sceneCodeFieldAliases() {
        let metadata = IPTCMetadata(sceneCodes: ["011200", "012400"])
        #expect(interpolator.resolve(
            "{field:scene}|{field:Scene Code}",
            existingMetadata: metadata
        ) == "011200, 012400|011200, 012400")
    }

    @Test("Metadata dates support friendly compact and dashed aliases")
    func metadataDateAliases() {
        var metadata = IPTCMetadata()
        metadata.dateCreated = "2026:07:08"
        metadata.captureDate = "2026:07:08 14:30:45"

        let result = interpolator.resolve(
            "{dateCreated:YYYYMMDD}|{dateCreated:DDMMYYYY}|{dateCreated:YYYY-MM-DD}|{dateCreated:DD-MM-YYYY}|{dateCaptured:YYYYMMDD}|{dateCaptured:DDMMYYYY}|{dateCaptured:YYYY-MM-DD}|{dateCaptured:DD-MM-YYYY}",
            existingMetadata: metadata
        )

        #expect(result == "20260708|08072026|2026-07-08|08-07-2026|20260708|08072026|2026-07-08|08-07-2026")
    }

    @Test("{field:…} expands variables inside the referenced field")
    func fieldReferenceExpandsNestedVariable() {
        var metadata = IPTCMetadata()
        metadata.event = "{date:yyyy}"
        let result = interpolator.resolve("{field:event}", existingMetadata: metadata)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        #expect(result == formatter.string(from: Date()))
    }

    @Test("{field:…} chains through nested field references")
    func fieldReferenceChains() {
        var metadata = IPTCMetadata()
        metadata.title = "{field:city}"
        metadata.city = "Bergen"
        let result = interpolator.resolve("{field:title}", existingMetadata: metadata)
        #expect(result == "Bergen")
    }

    @Test("A {field:…} reference cycle terminates instead of looping")
    func fieldReferenceCycleTerminates() {
        var metadata = IPTCMetadata()
        metadata.title = "{field:event}"
        metadata.event = "{field:title}"
        // Must terminate; the cycle is broken and an unresolvable token remains.
        let result = interpolator.resolve("{field:title}", existingMetadata: metadata)
        #expect(result.contains("{field:"))
    }

    @Test("Sibling {field:…} references both resolve (cycle guard is per-chain)")
    func siblingFieldReferencesBothResolve() {
        var metadata = IPTCMetadata()
        metadata.city = "Oslo"
        let result = interpolator.resolve("{field:city}/{field:city}", existingMetadata: metadata)
        #expect(result == "Oslo/Oslo")
    }

    @Test("GPS shortcut variables resolve map coordinates")
    func gpsShortcutVariables() {
        let metadata = IPTCMetadata(latitude: 59.9139, longitude: 10.7522)
        let result = interpolator.resolve(
            "{gps}|{latitude}|{longitude}",
            existingMetadata: metadata
        )
        #expect(result == "59.913900, 10.752200|59.913900|10.752200")
    }

    @Test("GPS field references accept GPS-prefixed aliases")
    func gpsFieldReferences() {
        let metadata = IPTCMetadata(latitude: -33.8688, longitude: 151.2093)
        let result = interpolator.resolve(
            "{field:gps}|{field:GPS Latitude}|{field:gps_longitude}",
            existingMetadata: metadata
        )
        #expect(result == "-33.868800, 151.209300|-33.868800|151.209300")
    }

    @Test("GPS variables are empty when coordinates are unavailable")
    func gpsVariablesEmptyWithoutCoordinates() {
        let result = interpolator.resolve(
            "{gps}|{latitude}|{longitude}|{field:gps}",
            existingMetadata: IPTCMetadata()
        )
        #expect(result == "|||")
    }

    @Test("GPS place variables become empty when coordinates are unavailable")
    func gpsPlaceVariablesEmptyWithoutCoordinates() async {
        var metadata = IPTCMetadata()
        metadata.city = "{gps:city}"
        metadata.country = "{gps:country}"
        let result = await interpolator.resolvingGPSPlaceVariables(in: metadata)
        #expect(result.city == "")
        #expect(result.country == "")
    }

    @Test("{seq:N} clamps an enormous width instead of formatting gigabytes or crashing")
    func sequenceWidthIsClamped() {
        let width = PresetVariableInterpolator.maximumSequenceWidth
        let expected = String(repeating: "0", count: width - 1) + "7"
        #expect(interpolator.resolve("{seq:3000000000}", sequenceIndex: 7) == expected)
        #expect(interpolator.resolve("{seq:99999999999999999999999}", sequenceIndex: 7) == expected)
        #expect(interpolator.resolve("{seq:3}", sequenceIndex: 7) == "007")
    }

    @Test("Fields that each reference the next one twice stop expanding instead of doubling forever")
    func fieldFanOutIsBounded() {
        let chain: [WritableKeyPath<IPTCMetadata, String?>] = [
            \.title, \.description, \.extendedDescription, \.creatorJobTitle, \.descriptionWriter,
            \.credit, \.copyright, \.rightsUsageTerms, \.webStatementOfRights, \.jobId,
            \.city, \.sublocation, \.provinceState, \.country,
        ]
        let names = ["title", "description", "extendedDescription", "creatorJobTitle", "descriptionWriter",
                     "credit", "copyright", "rightsUsageTerms", "webStatementOfRights", "jobId",
                     "city", "sublocation", "provinceState", "country"]
        var metadata = IPTCMetadata()
        for index in 0..<(chain.count - 1) {
            metadata[keyPath: chain[index]] = "{field:\(names[index + 1])}{field:\(names[index + 1])}"
        }
        metadata[keyPath: chain[chain.count - 1]] = String(repeating: "x", count: 200)

        // A short chain still expands fully…
        var short = IPTCMetadata()
        short.city = "{field:country}{field:country}"
        short.country = "x"
        #expect(interpolator.resolve("{field:city}", existingMetadata: short) == "xx")

        // …while 13 doublings of a 200-byte leaf (1.6 MB) stop at the output cap.
        let result = interpolator.resolve("{field:title}", existingMetadata: metadata)
        #expect(result.utf8.count <= PresetVariableInterpolator.maximumExpandedFieldBytes)
        #expect(result.contains("{field:"))
    }

    @Test("GPS place variables resolve when referenced only in sublocation, provinceState, instructions, or source")
    func gpsPlaceVariablesResolveInSecondaryFields() async {
        var metadata = IPTCMetadata()
        metadata.latitude = 59.9139
        metadata.longitude = 10.7522
        metadata.sublocation = "Downtown {gps:city}"
        metadata.provinceState = "{gps:country}"
        metadata.instructions = "Filed from {gps:city}"
        metadata.source = "Bureau {gps:country}"

        let resolved = await interpolator.resolvingGPSPlaceVariables(
            in: metadata,
            placeLookup: { _, _ in (city: "Oslo", country: "Norway") }
        )
        #expect(resolved.sublocation == "Downtown Oslo")
        #expect(resolved.provinceState == "Norway")
        #expect(resolved.instructions == "Filed from Oslo")
        #expect(resolved.source == "Bureau Norway")
    }

    @Test("Trailing-Z ISO timestamps with fractional seconds parse as UTC rather than local time")
    func trailingZTimestampsParseAsUTC() {
        var meta = IPTCMetadata()
        meta.dateCreated = "2026-07-15T12:34:56.789Z"

        let expectedFormatter = DateFormatter()
        expectedFormatter.locale = Locale(identifier: "en_US_POSIX")
        expectedFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expectedDate = iso.date(from: "2026-07-15T12:34:56.789Z")!
        let expectedLocalString = expectedFormatter.string(from: expectedDate)

        let resolved = interpolator.resolve("{dateCreated:yyyy-MM-dd HH:mm:ss}", existingMetadata: meta)
        #expect(resolved == expectedLocalString)
    }

    @Test("Self-reproducing date format literals terminate without infinite loop")
    func selfReproducingDateFormatTerminates() {
        var meta = IPTCMetadata()
        meta.dateCreated = "2026:07:15 12:34:56"
        let resolved = interpolator.resolve("{dateCreated:'{dateCreated:yyyy}'}-ok", existingMetadata: meta)
        #expect(resolved == "{dateCreated:'2026'}-ok")
    }

    @Test("{field:creators} resolves all creators and sports number replacement updates imageSuppliers")
    func creatorsFieldAliasAndSportsNumberImageSuppliers() {
        var meta = IPTCMetadata()
        meta.creators = ["Alice", "Bob"]
        meta.imageSuppliers = [EditorialImageSupplier(identifier: "SUP-{number}", name: "Agency (number)")]

        #expect(interpolator.resolve("{field:creators}", existingMetadata: meta) == "Alice, Bob")
        #expect(interpolator.resolve("{field:creator}", existingMetadata: meta) == "Alice, Bob")

        let resolved = interpolator.resolvingSportsNumberVariables(in: meta, number: "7")
        #expect(resolved.imageSuppliers == [EditorialImageSupplier(identifier: "SUP-7", name: "Agency 7")])
    }
}
