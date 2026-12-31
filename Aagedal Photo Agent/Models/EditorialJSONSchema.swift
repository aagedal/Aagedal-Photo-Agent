import Foundation

/// Shared schema checks for user-authored editorial JSON documents.
///
/// These documents predate the repository's atomic JSON store and use both `version`
/// and unversioned legacy shapes. Keeping the lightweight check here lets their existing
/// storage services reject data from a newer build before decoding or overwriting it.
nonisolated enum EditorialJSONSchema {
    static func version(
        in data: Data,
        currentKey: String = "schemaVersion",
        legacyKey: String? = nil,
        unversionedLegacyVersion: Int? = nil
    ) throws -> Int {
        let value = try JSONSerialization.jsonObject(with: data)
        guard let object = value as? [String: Any] else {
            throw EditorialJSONSchemaError.invalidTopLevelJSON
        }

        if let version = object[currentKey] as? Int, version > 0 {
            return version
        }
        if object[currentKey] != nil {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        if let legacyKey, let version = object[legacyKey] as? Int, version > 0 {
            return version
        }
        if let legacyKey, object[legacyKey] != nil {
            throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
        }
        if let unversionedLegacyVersion {
            return unversionedLegacyVersion
        }
        throw EditorialJSONSchemaError.missingOrInvalidSchemaVersion
    }

    static func requireWritableVersion(
        in data: Data,
        supportedVersion: Int,
        documentName: String,
        legacyKey: String? = nil,
        unversionedLegacyVersion: Int? = nil
    ) throws {
        let found = try version(
            in: data,
            legacyKey: legacyKey,
            unversionedLegacyVersion: unversionedLegacyVersion
        )
        guard found <= supportedVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: documentName,
                found: found,
                supported: supportedVersion
            )
        }
    }
}

nonisolated enum EditorialJSONSchemaError: Error, Equatable, LocalizedError, Sendable {
    case invalidTopLevelJSON
    case missingOrInvalidSchemaVersion
    case unsupportedOlderSchema(document: String, found: Int, supported: Int)
    case newerSchemaRequiresReadOnly(document: String, found: Int, supported: Int)

    var errorDescription: String? {
        switch self {
        case .invalidTopLevelJSON:
            return String(localized: "The file is damaged or isn't a Photo Agent file.")
        case .missingOrInvalidSchemaVersion:
            return String(localized: "The file is damaged or isn't a Photo Agent file.")
        case .unsupportedOlderSchema(let rawDocument, let found, _):
            let document = Self.localizedDocumentName(rawDocument)
            return String(localized: "The \(document) was saved in an old format (\(found)) that this version of Photo Agent can't update.")
        case .newerSchemaRequiresReadOnly(let rawDocument, let found, _):
            let document = Self.localizedDocumentName(rawDocument)
            return String(localized: "The \(document) was saved by a newer version of Photo Agent (format \(found)). Update Photo Agent to change it.")
        }
    }

    /// The error's `document` stays the stable English name (errors are compared in tests and
    /// callers); translate the known names only when building the message.
    private static func localizedDocumentName(_ name: String) -> String {
        switch name {
        case "batch rename recipe": String(localized: "batch rename recipe")
        case "deadline profile": String(localized: "deadline profile")
        case "delivery plan": String(localized: "delivery plan")
        case "delivery receipt": String(localized: "delivery receipt")
        case "delivery upload checkpoint": String(localized: "delivery upload checkpoint")
        case "develop template bundle": String(localized: "develop template bundle")
        case "metadata sidecar": String(localized: "metadata sidecar")
        case "metadata template": String(localized: "metadata template")
        case "metadata validation profile": String(localized: "metadata validation profile")
        case "template bundle": String(localized: "template bundle")
        default: name
        }
    }
}
