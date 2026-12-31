import Foundation
import os

nonisolated private let developTemplateStorageLog = Logger(
    subsystem: "com.aagedal.photo-agent",
    category: "DevelopTemplateStorageService"
)

/// Synchronous compatibility helpers. Production CRUD callers hold shared captured-root
/// admission through TemplateCRUDService for each complete shortcut/mutation transaction.
nonisolated struct DevelopTemplateStorageService: Sendable {
    private let directoryOverride: URL?
    private let trashAccess: TemplateTrashAccess
    /// Set on a transaction scope captured while Templates sync is on but iCloud is unreachable:
    /// the scope reads the local fallback, but must never write to it.
    private let refusesWrites: Bool

    init(directoryURL: URL? = nil, trashAccess: TemplateTrashAccess = .system, refusesWrites: Bool = false) {
        directoryOverride = directoryURL
        self.trashAccess = trashAccess
        self.refusesWrites = refusesWrites
    }

    func loadAll() throws -> [DevelopTemplate] {
        let (directory, release) = resolvedDirectory()
        defer { release() }
        let files = try CloudCoordinatedIO.contentsOfDirectory(at: directory)
            .filter { $0.pathExtension == "json" }
        let deleted = TemplateTombstone.hiddenIDs(in: directory)

        return files.compactMap { url in
            do {
                let data = try CloudCoordinatedIO.readData(at: url)
                let template = try JSONDecoder().decode(DevelopTemplate.self, from: data)
                return deleted.contains(template.id) ? nil : template
            } catch {
                developTemplateStorageLog.warning(
                    "Skipping develop template at \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                return nil
            }
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func save(_ template: DevelopTemplate) throws {
        let (directory, release) = try writableDirectory()
        defer { release() }
        let url = directory.appendingPathComponent("\(template.id.uuidString).json")
        var data = try JSONEncoder().encode(template)
        if CloudCoordinatedIO.itemExists(at: url) {
            // Preserve newer or unreadable documents, including members this
            // build cannot understand, rather than silently replacing them.
            let existingData = try CloudCoordinatedIO.readData(at: url)
            let existing = try JSONDecoder().decode(DevelopTemplate.self, from: existingData)
            guard existing.id == template.id else {
                throw TemplateJSONPreservation.PreservationError.mismatchedIdentity
            }
            data = try TemplateJSONPreservation.develop(
                replacement: data, existing: existingData,
                decodedExisting: JSONEncoder().encode(existing)
            )
        }
        try CloudCoordinatedIO.writeData(data, to: url)
        try TemplateTombstone.clear(for: template.id, in: directory)
    }

    func delete(_ template: DevelopTemplate) throws {
        let (directory, release) = try writableDirectory()
        defer { release() }
        let url = directory.appendingPathComponent("\(template.id.uuidString).json")
        try trashAccess.moveToTrash(at: url)
        // The template is already gone; a missing marker only risks a stale copy returning.
        do {
            try TemplateTombstone.write(for: template.id, in: directory)
        } catch {
            developTemplateStorageLog.error("Could not record template deletion: \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Export / Import

    @discardableResult
    func exportAll(to destination: URL) throws -> Int {
        let templates = try loadAll()
        let bundle = DevelopTemplateBundle(templates: templates)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(bundle)
        try data.write(to: destination, options: .atomic)
        return templates.count
    }

    func loadBundle(from source: URL) throws -> DevelopTemplateBundle {
        let data = try Data(contentsOf: source)
        try EditorialJSONSchema.requireWritableVersion(
            in: data,
            supportedVersion: DevelopTemplateBundle.currentSchemaVersion,
            documentName: String(localized: "develop template bundle"),
            legacyKey: "version",
            unversionedLegacyVersion: 1
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DevelopTemplateBundle.self, from: data)
    }

    func previewImport(from source: URL) throws -> DevelopTemplateImportPreview {
        let bundle = try loadBundle(from: source)
        var existingIDs = Set(try loadAll().map(\.id))
        var newCount = 0
        var overwriteCount = 0
        for template in bundle.templates {
            if existingIDs.contains(template.id) { overwriteCount += 1 } else { newCount += 1 }
            existingIDs.insert(template.id)
        }
        return DevelopTemplateImportPreview(
            source: source,
            bundle: bundle,
            newCount: newCount,
            overwriteCount: overwriteCount
        )
    }

    @discardableResult
    func importBundle(_ bundle: DevelopTemplateBundle, overwriteByID: Bool = true) throws -> TemplateImportResult {
        let existingTemplates = try loadAll()
        var existingIDs = Set(existingTemplates.map(\.id))
        var slotOwners: [Int: Set<UUID>] = [:]
        for existing in existingTemplates {
            if let slot = existing.shortcutSlot {
                slotOwners[slot, default: []].insert(existing.id)
            }
        }
        var added = 0
        var overwritten = 0
        for template in bundle.templates {
            let isOverwrite = existingIDs.contains(template.id)
            guard !isOverwrite || overwriteByID else { continue }
            var incoming = template
            if let slot = incoming.shortcutSlot,
               slotOwners[slot]?.contains(where: { $0 != incoming.id }) == true {
                incoming.shortcutSlot = nil
            }
            do {
                try save(incoming)
            } catch {
                if added + overwritten > 0 {
                    throw DevelopTemplateImportError(
                        reason: error.localizedDescription,
                        addedCount: added,
                        overwrittenCount: overwritten
                    )
                }
                throw error
            }
            for slot in Array(slotOwners.keys) {
                slotOwners[slot]?.remove(incoming.id)
                if slotOwners[slot]?.isEmpty == true {
                    slotOwners.removeValue(forKey: slot)
                }
            }
            if let slot = incoming.shortcutSlot {
                slotOwners[slot, default: []].insert(incoming.id)
            }
            if isOverwrite {
                overwritten += 1
            } else {
                added += 1
                existingIDs.insert(incoming.id)
            }
        }
        return TemplateImportResult(added: added, overwritten: overwritten)
    }

    func resolvedForTransaction() -> TemplateStorageScope<Self> {
        let (directory, release, unavailable) = resolvedDirectoryReportingAvailability()
        let canonical = SafePathComponent.resolvingExistingSymlinks(in: directory)
        return TemplateStorageScope(
            access: Self(directoryURL: canonical, trashAccess: trashAccess,
                         refusesWrites: refusesWrites || unavailable),
            directoryURL: canonical,
            release: release
        )
    }

    /// The directory for a write, refusing while Templates sync is on but iCloud is unreachable.
    private func writableDirectory() throws -> (url: URL, release: @Sendable () -> Void) {
        let (directory, release, unavailable) = resolvedDirectoryReportingAvailability()
        guard !refusesWrites, !unavailable else {
            release()
            throw ICloudStorageUnavailableError()
        }
        return (directory, release)
    }

    private func resolvedDirectoryReportingAvailability() -> (
        url: URL, release: @Sendable () -> Void, cloudUnavailable: Bool
    ) {
        if let directoryOverride {
            return (directoryOverride, {}, false)
        }
        return AppPaths.developTemplatesDirectoryResolution()
    }

    private func resolvedDirectory() -> (url: URL, release: @Sendable () -> Void) {
        if let directoryOverride {
            return (directoryOverride, {})
        }
        return AppPaths.developTemplatesDirectory()
    }
}

nonisolated struct DevelopTemplateImportError: LocalizedError, Sendable {
    let reason: String
    let addedCount: Int
    let overwrittenCount: Int

    var importedCount: Int { addedCount + overwrittenCount }

    var errorDescription: String? {
        guard importedCount > 0 else { return reason }
        return importedCount == 1
            ? String(localized: "\(reason) 1 template was already imported.")
            : String(localized: "\(reason) \(importedCount) templates were already imported.")
    }
}
