import Foundation
import os
import SwiftMediaMetadata

/// XMP namespace URI for Adobe Camera Raw Settings.
nonisolated private let crsNamespaceURI = "http://ns.adobe.com/camera-raw-settings/1.0/"
nonisolated private let aaphotoNamespaceURI = "http://aagedal.me/ns/photo/1.0/"

private extension MakerNoteValue {
    /// The value as an `Int` when it is an integer (signed or unsigned), else nil.
    /// MakerNote scalar tags are emitted as `.int` or `.uint` depending on the field.
    nonisolated var intValue: Int? {
        switch self {
        case .int(let i):  return i
        case .uint(let u): return Int(exactly: u)
        default:           return nil
        }
    }
}

/// Recursively unwrap `XMPValue` to plain Swift / Foundation types so the
/// dict-based parsers (`parseMaskGroupBasedCorrections` etc.) can consume
/// SwiftExif's recursive structured XMP without per-cast knowledge of the enum.
nonisolated private func unwrapXMPValue(_ value: XMPValue) -> Any {
    switch value {
    case .simple(let s):              return s
    case .array(let items):           return items
    case .langAlternative(let s):     return s
    case .languageAlternative(let items):
        return items.map { ["languageTag": $0.language, "value": $0.value] }
    case .structure(let fields):      return unwrapXMPStruct(fields)
    case .structuredArray(let items): return items.map(unwrapXMPStruct)
    }
}

nonisolated private func unwrapXMPStruct(_ fields: [String: XMPValue]) -> [String: Any] {
    var out: [String: Any] = [:]
    out.reserveCapacity(fields.count)
    for (key, value) in fields {
        out[key] = unwrapXMPValue(value)
    }
    return out
}

/// Bridges SwiftExif's typed `ImageMetadata` to the flat tag-name dictionary
/// shape used by `iptcMetadataFromDict` and `TechnicalMetadata.init(from:)`.
///
/// The dict shape preserves the field-name aliases and fallback paths that
/// the existing `IPTCMetadata` and `TechnicalMetadata` constructors rely on,
/// so behaviour matches what the app surfaced before. Both sides agree on
/// the canonical tag names declared in `MetadataDictKey`.
extension ImageMetadata {
    /// Build a flat `[String: Any]` keyed by canonical IPTC / XMP / EXIF tag names.
    /// `fileURL`, when provided, is recorded under `SourceFile`.
    nonisolated func asMetadataDict(fileURL: URL? = nil) -> [String: Any] {
        var dict: [String: Any] = [:]
        if let fileURL { dict[MetadataDictKey.sourceFile] = fileURL.path }

        // MARK: IPTC

        if let v = iptc.headline { dict[MetadataDictKey.headline] = v }
        if let v = iptc.objectName { dict[MetadataDictKey.objectName] = v }
        if let v = iptc.caption { dict[MetadataDictKey.captionAbstract] = v }
        if !iptc.keywords.isEmpty { dict[MetadataDictKey.keywords] = iptc.keywords }
        if !iptc.bylines.isEmpty { dict[MetadataDictKey.byLine] = iptc.bylines }
        if let v = iptc.bylineTitle { dict[MetadataDictKey.byLineTitle] = v }
        if let v = iptc.writerEditor { dict[MetadataDictKey.writerEditor] = v }
        if let v = iptc.credit { dict[MetadataDictKey.credit] = v }
        if let v = iptc.copyright { dict[MetadataDictKey.copyrightNotice] = v }
        if let v = iptc.dateCreated { dict[MetadataDictKey.dateCreated] = v }
        if let v = iptc.timeCreated { dict[MetadataDictKey.timeCreated] = v }
        if let v = iptc.city { dict[MetadataDictKey.city] = v }
        if let v = iptc.sublocation { dict[MetadataDictKey.sublocation] = v }
        if let v = iptc.provinceState { dict[MetadataDictKey.provinceState] = v }
        if let v = iptc.countryName { dict[MetadataDictKey.countryPrimaryLocationName] = v }
        if let v = iptc.countryCode { dict[MetadataDictKey.countryPrimaryLocationCode] = v }
        if let v = iptc.urgency { dict[MetadataDictKey.urgency] = v }
        let iimSubjectCodes = iptc.values(for: .subjectReference)
        if !iimSubjectCodes.isEmpty { dict[MetadataDictKey.subjectCode] = iimSubjectCodes }
        if let v = iptc.specialInstructions { dict[MetadataDictKey.specialInstructions] = v }
        if let v = iptc.source { dict[MetadataDictKey.source] = v }
        if let v = iptc.value(for: .originalTransmissionReference) {
            dict[MetadataDictKey.originalTransmissionReference] = v
        }
        if let v = iptc.jobId { dict[MetadataDictKey.jobID] = v }

        // MARK: XMP

        if let xmp {
            if let values = xmp.languageAlternativeValue(
                namespace: XMPNamespace.dc,
                property: "title"
            ) {
                dict[MetadataDictKey.localizedTitle] = values.map {
                    ["languageTag": $0.language, "value": $0.value]
                }
            }
            if let v = xmp.title { dict[MetadataDictKey.title] = v }
            if let v = xmp.description { dict[MetadataDictKey.description] = v }
            if let v = xmp.extendedDescription { dict[MetadataDictKey.extDescrAccessibility] = v }
            if !xmp.subject.isEmpty { dict[MetadataDictKey.subject] = xmp.subject }
            if !xmp.creator.isEmpty { dict[MetadataDictKey.creator] = xmp.creator }
            if let v = xmp.simpleValue(namespace: XMPNamespace.photoshop, property: "AuthorsPosition") {
                dict[MetadataDictKey.creatorJobTitle] = v
            }
            if let v = xmp.simpleValue(namespace: XMPNamespace.photoshop, property: "CaptionWriter") {
                dict[MetadataDictKey.descriptionWriter] = v
            }
            if let v = xmp.rights { dict[MetadataDictKey.rights] = v }
            if let v = xmp.simpleValue(namespace: XMPNamespace.photoshop, property: "Urgency") {
                dict[MetadataDictKey.urgency] = v
            }
            let sceneCodes = xmp.arrayValue(
                namespace: XMPNamespace.iptcCore,
                property: MetadataDictKey.scene
            )
            if !sceneCodes.isEmpty {
                dict[MetadataDictKey.scene] = sceneCodes
            }
            let subjectCodes = xmp.arrayValue(
                namespace: XMPNamespace.iptcCore,
                property: MetadataDictKey.subjectCode
            )
            if !subjectCodes.isEmpty {
                dict[MetadataDictKey.subjectCode] = subjectCodes
            }
            if let values = xmp.structuredArrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.aboutCvTerm
            ) {
                dict[MetadataDictKey.aboutCvTerm] = values.map(unwrapXMPStruct)
            }
            if let values = xmp.structuredArrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.genre
            ) {
                dict[MetadataDictKey.genre] = values.map(unwrapXMPStruct)
            }
            if let v = xmp.simpleValue(
                namespace: XMPMetadataNamespace.rights,
                property: MetadataDictKey.rightsUsageTerms
            ) {
                dict[MetadataDictKey.rightsUsageTerms] = v
            }
            if let v = xmp.simpleValue(
                namespace: XMPMetadataNamespace.rights,
                property: MetadataDictKey.webStatementOfRights
            ) {
                dict[MetadataDictKey.webStatementOfRights] = v
            }
            if let v = xmp.simpleValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.digitalImageGUID
            ) {
                dict[MetadataDictKey.digitalImageGUID] = v
            }
            if let v = xmp.simpleValue(
                namespace: XMPNamespace.plus,
                property: MetadataDictKey.imageSupplierImageID
            ) ?? xmp.simpleValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.imageSupplierImageID
            ) {
                dict[MetadataDictKey.imageSupplierImageID] = v
            }
            // Canonical IPTC 2025.1/PLUS storage wins when both are present. Older Photo Agent
            // builds and third-party files may carry the structure under IPTC Extension.
            if let values = xmp.structuredArrayValue(
                namespace: XMPNamespace.plus,
                property: MetadataDictKey.imageSupplier
            ) ?? xmp.structuredArrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.imageSupplier
            ) {
                dict[MetadataDictKey.imageSupplier] = values.map(unwrapXMPStruct)
            }
            if let v = xmp.headline, dict[MetadataDictKey.headline] == nil {
                dict[MetadataDictKey.headline] = v
            }
            if let v = xmp.city, dict[MetadataDictKey.city] == nil {
                dict[MetadataDictKey.city] = v
            }
            if let v = xmp.simpleValue(namespace: XMPNamespace.iptcCore, property: "Location") {
                dict[MetadataDictKey.location] = v
            }
            if let v = xmp.state { dict[MetadataDictKey.state] = v }
            if let v = xmp.country { dict[MetadataDictKey.country] = v }
            if let v = xmp.simpleValue(namespace: XMPNamespace.iptcCore, property: "CountryCode") {
                dict[MetadataDictKey.countryCode] = v
            }
            if let v = xmp.credit, dict[MetadataDictKey.credit] == nil {
                dict[MetadataDictKey.credit] = v
            }
            if let v = xmp.jobId { dict[MetadataDictKey.transmissionReference] = v }
            if let v = xmp.rating, let rating = safeInt(v) { dict[MetadataDictKey.rating] = rating }
            if let v = xmp.label { dict[MetadataDictKey.label] = v }
            if let v = xmp.createDate { dict[MetadataDictKey.createDate] = v }
            // Photoshop DateCreated is the editorial field and wins over its lossy IIM projection.
            if let v = xmp.simpleValue(namespace: XMPNamespace.photoshop, property: "DateCreated") {
                dict[MetadataDictKey.dateCreated] = v
                dict.removeValue(forKey: MetadataDictKey.timeCreated)
            }
            if !xmp.personInImage.isEmpty {
                dict[MetadataDictKey.personInImage] = xmp.personInImage
            }
            let organisationNames = xmp.arrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.organisationInImageName
            )
            if !organisationNames.isEmpty {
                dict[MetadataDictKey.organisationInImageName] = organisationNames
            }
            let organisationCodes = xmp.arrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.organisationInImageCode
            )
            if !organisationCodes.isEmpty {
                dict[MetadataDictKey.organisationInImageCode] = organisationCodes
            }
            if let v = xmp.digitalSourceType { dict[MetadataDictKey.digitalSourceType] = v }
            if let v = xmp.event { dict[MetadataDictKey.event] = v }
            if let value = xmp.value(
                forKey: XMPNamespace.iptcCore + MetadataDictKey.creatorContactInfo
            ) {
                dict[MetadataDictKey.creatorContactInfo] = unwrapXMPValue(value)
            }
            if let values = xmp.structuredArrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.locationCreated
            ) {
                dict[MetadataDictKey.locationCreated] = values.map(unwrapXMPStruct)
            }
            if let values = xmp.structuredArrayValue(
                namespace: XMPNamespace.iptcExt,
                property: MetadataDictKey.locationShown
            ) {
                dict[MetadataDictKey.locationShown] = values.map(unwrapXMPStruct)
            }
            if let v = xmp.simpleValue(namespace: XMPNamespace.photoshop, property: "Instructions") {
                dict[MetadataDictKey.instructions] = v
            }
            if let v = xmp.source { dict[MetadataDictKey.source] = v }

            // MARK: XMP-crs (Adobe Camera Raw)

            // Simple-typed crs properties — read as strings, parser coerces to numeric.
            for property in [
                MetadataDictKey.crsVersion, MetadataDictKey.crsProcessVersion,
                MetadataDictKey.crsWhiteBalance,
                MetadataDictKey.crsTemperature, MetadataDictKey.crsTint,
                MetadataDictKey.crsIncrementalTemperature, MetadataDictKey.crsIncrementalTint,
                MetadataDictKey.crsExposure2012, MetadataDictKey.crsContrast2012,
                MetadataDictKey.crsHighlights2012, MetadataDictKey.crsShadows2012,
                MetadataDictKey.crsWhites2012, MetadataDictKey.crsBlacks2012,
                MetadataDictKey.crsSaturation, MetadataDictKey.crsVibrance,
                MetadataDictKey.crsSharpness, MetadataDictKey.crsClarity2012,
                MetadataDictKey.crsDehaze,
                MetadataDictKey.crsHasSettings, MetadataDictKey.crsAlreadyApplied,
                MetadataDictKey.crsCropTop, MetadataDictKey.crsCropLeft,
                MetadataDictKey.crsCropBottom, MetadataDictKey.crsCropRight,
                MetadataDictKey.crsCropAngle, MetadataDictKey.crsHasCrop,
                MetadataDictKey.crsHDREditMode, MetadataDictKey.crsHDRMaxValue,
                MetadataDictKey.crsSDRBrightness, MetadataDictKey.crsSDRContrast,
                MetadataDictKey.crsSDRClarity, MetadataDictKey.crsSDRHighlights,
                MetadataDictKey.crsSDRShadows, MetadataDictKey.crsSDRWhites,
                MetadataDictKey.crsSDRBlend
            ] {
                if let v = xmp.simpleValue(namespace: crsNamespaceURI, property: property) {
                    dict[property] = v
                }
            }

            // HSL per-color adjustments — 21 simple signed-int crs properties
            // (HueAdjustment*/SaturationAdjustment*/LuminanceAdjustment* per color).
            for property in acrHSLPropertyNames {
                if let v = xmp.simpleValue(namespace: crsNamespaceURI, property: property) {
                    dict[property] = v
                }
            }

            // Tone curve arrays — rdf:Seq of "x, y" strings.
            for property in [
                MetadataDictKey.crsToneCurvePV2012,
                MetadataDictKey.crsToneCurvePV2012Red,
                MetadataDictKey.crsToneCurvePV2012Green,
                MetadataDictKey.crsToneCurvePV2012Blue
            ] {
                let arr = xmp.arrayValue(namespace: crsNamespaceURI, property: property)
                if !arr.isEmpty { dict[property] = arr }
            }

            // Local mask corrections — recursive structured array. The parser
            // expects plain `[[String: Any]]` with a nested `CorrectionMasks`
            // array, so we unwrap the recursive `XMPValue` shape here.
            if let masks = xmp.structuredArrayValue(
                namespace: crsNamespaceURI,
                property: MetadataDictKey.maskGroupBasedCorrections
            ) {
                dict[MetadataDictKey.maskGroupBasedCorrections] = masks.map(unwrapXMPStruct)
            }

            // App-private global-node position (ACR can't express it).
            if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI,
                                       property: MetadataDictKey.globalLayerIndex) {
                dict[MetadataDictKey.globalLayerIndex] = v
            }

            // App-private fully-explicit layer-chain order (used once any watermark layer
            // exists — see CameraRawSettings.needsExplicitLayerOrderPersistence).
            let layerOrderTokens = xmp.arrayValue(namespace: aaphotoNamespaceURI,
                                                   property: MetadataDictKey.layerOrderExplicit)
            if !layerOrderTokens.isEmpty {
                dict[MetadataDictKey.layerOrderExplicit] = layerOrderTokens
            }

            // App-private watermark layer library-reference array.
            if let watermarks = xmp.structuredArrayValue(
                namespace: aaphotoNamespaceURI,
                property: MetadataDictKey.watermarkLayers
            ) {
                dict[MetadataDictKey.watermarkLayers] = watermarks.map(unwrapXMPStruct)
            }

            // App-private global Anonymizer redaction settings.
            for property in AnonymizerXMP.propertyNames {
                if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI, property: property) {
                    dict[property] = v
                }
            }
            if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI,
                                       property: MetadataDictKey.embeddedRedactionsReviewed) {
                dict[MetadataDictKey.embeddedRedactionsReviewed] = v
            }
            if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI,
                                       property: MetadataDictKey.globalDensity) {
                dict[MetadataDictKey.globalDensity] = v
            }
            if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI,
                                       property: MetadataDictKey.highlightReconstruction) {
                dict[MetadataDictKey.highlightReconstruction] = v
            }
            if let v = xmp.simpleValue(namespace: aaphotoNamespaceURI,
                                       property: MetadataDictKey.rawDecodeProfile) {
                dict[MetadataDictKey.rawDecodeProfile] = v
            }
            for property in [
                MetadataDictKey.filmGrain,
                MetadataDictKey.filmGrainCoarseness,
                MetadataDictKey.filmHalation,
                MetadataDictKey.filmBloom,
                MetadataDictKey.filmVignette,
                MetadataDictKey.filmEdgeBlur
            ] {
                if let value = xmp.simpleValue(namespace: aaphotoNamespaceURI, property: property) {
                    dict[property] = value
                }
            }
        }

        // MARK: EXIF

        if let exif {
            if let v = exif.dateTimeOriginal { dict[MetadataDictKey.dateTimeOriginal] = v }
            if let v = exif.gpsLatitude { dict[MetadataDictKey.gpsLatitude] = v }
            if let v = exif.gpsLongitude { dict[MetadataDictKey.gpsLongitude] = v }
            if let v = exif.orientation { dict[MetadataDictKey.orientation] = Int(v) }
            if let v = exif.make { dict["Make"] = v }
            if let v = exif.model { dict["Model"] = v }
            if let v = exif.lensModel { dict["LensModel"] = v }
            if let v = exif.software { dict["Software"] = v }
            if let v = exif.copyright, dict[MetadataDictKey.copyrightNotice] == nil {
                dict[MetadataDictKey.copyrightNotice] = v
            }
            if let v = exif.artist,
               dict[MetadataDictKey.creator] == nil,
               dict[MetadataDictKey.byLine] == nil {
                let artists = IPTCMetadata.creators(fromEditorValue: v)
                if !artists.isEmpty {
                    dict[MetadataDictKey.byLine] = artists
                }
            }
            if let r = exif.focalLength {
                dict["FocalLength"] = Double(r.numerator) / Double(max(r.denominator, 1))
            }
            if let r = exif.fNumber {
                dict["FNumber"] = Double(r.numerator) / Double(max(r.denominator, 1))
            }
            if let r = exif.exposureTime {
                dict["ExposureTime"] = Double(r.numerator) / Double(max(r.denominator, 1))
            }
            if let v = exif.isoSpeed { dict["ISO"] = Int(v) }
            if let v = exif.pixelXDimension { dict[MetadataDictKey.imageWidth] = Int(v) }
            if let v = exif.pixelYDimension { dict[MetadataDictKey.imageHeight] = Int(v) }

            // Raw IFD reads for fields not exposed via typed getters.
            // 0xA431 BodySerialNumber (ASCII), 0xA403 WhiteBalance (SHORT 0/1).
            let endian = exif.byteOrder
            if let serial = exif.exifIFD?.entry(for: 0xA431)?.stringValue() {
                let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { dict["SerialNumber"] = trimmed }
            }
            if let wb = exif.exifIFD?.entry(for: 0xA403)?.uint16Value(endian: endian) {
                dict["WhiteBalance"] = Int(wb)
            }

            // Composite tags computed by SwiftExif from EXIF.
            let composite = CompositeTagCalculator.calculate(from: exif)
            if let lensID = composite["LensID"] { dict["LensID"] = lensID }

            // MARK: MakerNote technical extras
            //
            // Shutter count, camera temperature, and (on CR3) the lens model live only
            // in the manufacturer MakerNote — they have no standard EXIF tag and ImageIO
            // never surfaces them. Pull the few we display into the flat dict.
            if let makerNote = exif.makerNote {
                if let shutterCount = makerNote.tags["ShutterCount"]?.intValue {
                    dict["ShutterCount"] = shutterCount
                }
                if let temperature = makerNote.tags["CameraTemperature"]?.intValue {
                    dict["CameraTemperature"] = temperature
                }
                // Canon CR3 carries the lens model in the MakerNote (0x0095) rather than
                // the standard EXIF LensModel tag — fill it only when EXIF didn't.
                if dict["LensModel"] == nil,
                   case let .string(lens)? = makerNote.tags["LensModel"] {
                    dict["LensModel"] = lens
                }
            }
        }

        // MARK: ICC profile

        if let profile = iccProfile, let desc = profile.profileDescription {
            dict["ProfileDescription"] = desc
        }

        // MARK: File modification date (FS-level fallback used by TechnicalMetadata)

        if let fileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            dict["FileModifyDate"] = SwiftExifFileModifyDateFormatter.format(modDate)
        }

        return dict
    }
}

private nonisolated enum SwiftExifFileModifyDateFormatter {
    private static let formatter: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ssZ"
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    static func format(_ date: Date) -> String {
        formatter.withLock { $0.string(from: date) }
    }
}
