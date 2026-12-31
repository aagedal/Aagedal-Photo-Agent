import Foundation
import SwiftMediaMetadata
import os

nonisolated private let xmpLog = Logger(subsystem: "com.aagedal.photo-agent", category: "XMPSidecarService")
nonisolated private let localizedTitleClearedProperty = XMPMetadataNamespace.localizedTitleClearedProperty

/// Reads and writes Adobe-compatible `.xmp` sidecars for RAW (and any file we don't embed into).
///
/// Pure Swift: parsing goes through SwiftExif's `XMPReader` and serialization through its
/// string-based `XMPWriter` (via `XMPDataBuilder`) — there is NO Foundation NSXML / libxml2 DOM
/// here. That removes the process-global libxml2 state that used to race ImageIO/RAW decode and
/// crash with EXC_BAD_ACCESS, and makes every method thread-safe with no lock (`XMPData` is a
/// `Sendable` value type). The develop/crs/mask/tone encoders are shared with the embedded-file
/// writer via `XMPDataBuilder`, so the sidecar and embedded XMP can't drift.
struct XMPSidecarService: Sendable {

    /// A sidecar may also be edited by Bridge/Lightroom while Photo Agent is preparing a write.
    /// Serialized app writes retry from the newly observed bytes instead of installing a merge
    /// based on a stale source document.
    private nonisolated static let transactionRetryLimit = 4

    nonisolated func sidecarURL(for imageURL: URL) -> URL {
        imageURL.deletingPathExtension().appendingPathExtension("xmp")
    }

    nonisolated func sidecarExists(for imageURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: sidecarURL(for: imageURL).path)
    }

    /// Reads the sidecar file's bytes if it exists. Pure file I/O — safe to call off the main actor
    /// (and intended to be, since `Data(contentsOf:)` can stall on iCloud-not-downloaded files).
    nonisolated func sidecarDataIfExists(for imageURL: URL) -> Data? {
        let url = sidecarURL(for: imageURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Nonisolated, lightweight read of just the display orientation from the `.xmp` sidecar —
    /// `tiff:Orientation` (Adobe's authoritative tag), falling back to `exif:Orientation`. For
    /// off-main thumbnail generation, which needs only the orientation. Returns nil when there's no
    /// sidecar or it carries no orientation.
    ///
    /// The grid thumbnail, the full-screen prefetch and the folder's eager orientation pass all
    /// ask for the same file, so the parsed value is memoized per sidecar and revalidated with a
    /// single `stat` (inode, size, nanosecond mtime): any rewrite — ours are atomic replaces,
    /// Bridge/Lightroom's change size or mtime — re-reads the file.
    nonisolated func sidecarOrientation(for imageURL: URL) -> Int? {
        let url = sidecarURL(for: imageURL)
        guard let stamp = SidecarOrientationMemo.Stamp(path: url.path) else {
            SidecarOrientationMemo.shared.remove(url.path)
            return nil
        }
        if let cached = SidecarOrientationMemo.shared.value(for: url.path, stamp: stamp) {
            return cached
        }
        guard let data = try? Data(contentsOf: url),
              let xmp = try? XMPReader.readFromXML(data) else { return nil }
        let raw = xmp.tiffOrientation ?? xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
        let orientation = raw.flatMap { Int($0) }
        // Store only if the file did not change while it was read; a mismatched stamp would
        // otherwise pin the older value until the next write.
        if SidecarOrientationMemo.Stamp(path: url.path) == stamp {
            SidecarOrientationMemo.shared.store(orientation, for: url.path, stamp: stamp)
        }
        return orientation
    }

    /// Pretty-prints the sidecar's XML for the metadata inspector by round-tripping it through the
    /// pure-Swift reader/writer (stable formatting). Falls back to the raw UTF-8 bytes if it won't
    /// parse. Returns nil when there's no sidecar.
    nonisolated func prettyPrintedSidecarXML(for imageURL: URL) -> String? {
        guard let data = sidecarDataIfExists(for: imageURL) else { return nil }
        if let xmp = try? XMPReader.readFromXML(data) {
            return XMPWriter.generateXML(xmp)
        }
        return String(data: data, encoding: .utf8) ?? String(localized: "Unable to read XMP sidecar")
    }

    nonisolated func loadSidecar(for imageURL: URL) -> IPTCMetadata? {
        guard let data = sidecarDataIfExists(for: imageURL) else { return nil }
        return loadSidecar(fromData: data, imageAspect: { ImagePixelAspect.aspect(at: imageURL) })
    }

    /// The sidecar's develop (`crs`) settings as they apply to `imageURL` for display, render,
    /// export and Develop load: nil for a non-RAW file whose stem `.xmp` belongs to a same-stem
    /// RAW sibling (see `PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling`). Writers
    /// doing read-modify-write must keep using `loadSidecar(for:)` so the RAW's block survives.
    nonisolated func loadDevelopSettings(for imageURL: URL) -> CameraRawSettings? {
        PhotoSidecarOwnership.stemSidecarCameraRaw(loadSidecar(for: imageURL)?.cameraRaw, for: imageURL)
    }

    /// Parses already-read XMP bytes into IPTCMetadata. `imageAspect` supplies the image's
    /// sensor-frame width/height ratio for the ACR angled-crop conversion; it is only invoked when
    /// the sidecar carries an angled crop (the conversion is the identity at angle 0).
    nonisolated func loadSidecar(fromData data: Data, imageAspect: () -> Double? = { nil }) -> IPTCMetadata? {
        XMPMetadataReader.read(data, imageAspect: imageAspect)
    }

    /// Removes all IPTC/descriptive metadata from the sidecar while preserving Camera Raw edit
    /// settings. Deletes the sidecar entirely if no edit settings remain.
    func stripIPTCFromSidecar(for imageURL: URL) {
        let url = sidecarURL(for: imageURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        guard let metadata = loadSidecar(for: imageURL) else {
            // Do not delete an existing sidecar that failed to parse: it may contain Develop
            // edits or third-party XMP namespaces from another tool.
            xmpLog.warning("Preserving unreadable XMP sidecar for \(imageURL.lastPathComponent, privacy: .private(mask: .hash)) during IPTC strip")
            return
        }

        if let cameraRaw = metadata.cameraRaw, !cameraRaw.isEmpty {
            let editOnly = IPTCMetadata(
                localizedTitles: [],
                cameraRaw: cameraRaw,
                exifOrientation: metadata.exifOrientation
            )
            do {
                // Removing descriptive metadata is not a pending Title-clear edit. Suppress the
                // tombstone so the remaining develop-only sidecar stays non-descriptive.
                try saveSidecar(
                    metadata: editOnly,
                    for: imageURL,
                    writesLocalizedTitleClearTombstone: false
                )
            } catch {
                xmpLog.error("Failed to save stripped XMP sidecar for \(imageURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        } else {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                xmpLog.warning("Failed to remove empty XMP sidecar for \(imageURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Serialized destructive counterpart used by Metadata's remove-IPTC workflow. It keeps the
    /// complete read/strip/install (or delete) decision inside the same URL boundary as caption,
    /// face, and Develop mutations and retries if an external editor changes the source revision.
    @MetadataSidecarFilesystemActor
    func stripIPTCFromSidecarSerialized(
        for imageURL: URL,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws {
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let url = self.sidecarURL(for: imageURL)
            for attempt in 0..<Self.transactionRetryLimit {
                guard let sourceData = try Self.currentData(at: url) else { return }
                var xmp = try XMPReader.readFromXML(sourceData)
                let metadata = XMPMetadataReader.parseMetadata(from: xmp, imageAspect: { nil })
                let stagedData: Data?

                if let cameraRaw = metadata.cameraRaw, !cameraRaw.isEmpty {
                    let editOnly = IPTCMetadata(
                        localizedTitles: [],
                        cameraRaw: cameraRaw,
                        exifOrientation: metadata.exifOrientation
                    )
                    XMPDataBuilder.applyDescriptive(editOnly, into: &xmp)
                    xmp.removeValue(
                        namespace: XMPDataBuilder.aaphotoNamespace,
                        property: localizedTitleClearedProperty
                    )
                    xmp.creatorTool = SwiftExifWriteEngine.creatorTool
                    let xml = XMPWriter.generateXML(xmp)
                    guard let encoded = xml.data(using: .utf8) else {
                        throw CocoaError(.fileWriteInapplicableStringEncoding)
                    }
                    _ = try XMPReader.readFromXML(encoded)
                    stagedData = encoded
                } else {
                    stagedData = nil
                }

                beforeRevisionCheck(attempt)
                await Task.yield()
                guard try Self.currentData(at: url) == sourceData else { continue }

                if let stagedData {
                    try Self.installSidecarBytes(stagedData, at: url)
                    let installedData = try Data(contentsOf: url)
                    guard installedData == stagedData else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    _ = try XMPReader.readFromXML(installedData)
                } else {
                    try FileManager.default.removeItem(at: url)
                    guard !FileManager.default.fileExists(atPath: url.path) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                return
            }
            throw DescriptiveMetadataWriteError.staleXMPSidecar(url)
        }
    }

    nonisolated func saveSidecar(metadata: IPTCMetadata, for imageURL: URL) throws {
        try saveSidecar(
            metadata: metadata,
            for: imageURL,
            writesLocalizedTitleClearTombstone: true
        )
    }

    /// `appliesCameraRaw: false` keeps the stored crs block byte-for-byte (a descriptive write);
    /// only a write that sets or clears develop settings needs the RAW-pair ownership decision.
    nonisolated private func saveSidecar(
        metadata: IPTCMetadata,
        for imageURL: URL,
        writesLocalizedTitleClearTombstone: Bool,
        appliesCameraRaw: Bool = true
    ) throws {
        let url = sidecarURL(for: imageURL)
        // Merge into the existing sidecar so unknown third-party XMP (namespaces / properties we
        // don't model) is preserved by design — XMPData round-trips every property it parsed.
        // Fail closed if an existing sidecar cannot be read or parsed rather than overwriting it
        // with an empty XMP document.
        var xmp: XMPData
        if FileManager.default.fileExists(atPath: url.path) {
            xmp = try XMPSidecar.read(from: url)
        } else {
            xmp = XMPData()
        }
        XMPDataBuilder.applyDescriptive(metadata, into: &xmp)
        if let localizedTitles = metadata.localizedTitles {
            if localizedTitles.isEmpty, writesLocalizedTitleClearTombstone {
                xmp.setValue(
                    .simple("True"),
                    namespace: XMPDataBuilder.aaphotoNamespace,
                    property: localizedTitleClearedProperty
                )
            } else {
                xmp.removeValue(
                    namespace: XMPDataBuilder.aaphotoNamespace,
                    property: localizedTitleClearedProperty
                )
            }
        }
        // nil cameraRaw clears the crs block (matches the prior "nil = clear" contract) —
        // except for the JPEG of a RAW+JPEG pair, whose stem sidecar crs belongs to the RAW.
        if appliesCameraRaw, ownsDevelopBlock(for: imageURL) {
            XMPDataBuilder.applyCameraRaw(
                metadata.cameraRaw,
                imageAspect: imageAspectIfCropAngled(for: imageURL, crop: metadata.cameraRaw?.crop),
                into: &xmp
            )
        }
        xmp.creatorTool = SwiftExifWriteEngine.creatorTool
        try writeXMP(xmp, to: url)
    }

    /// Writes a descriptive-metadata record to the `.xmp` sidecar WITHOUT disturbing any develop
    /// (`crs`) block already on disk. `saveSidecar` treats a nil `cameraRaw` as "clear", which is
    /// wrong for descriptive writes (rating/label/orientation/keywords) whose metadata never carries
    /// `cameraRaw`; those callers must use this so a caption change doesn't wipe the user's edits.
    nonisolated func saveSidecarPreservingDevelopSettings(metadata: IPTCMetadata, for imageURL: URL) throws {
        // No develop settings in the record: leave the stored crs block exactly as it is.
        try saveSidecar(metadata: metadata, for: imageURL, writesLocalizedTitleClearTombstone: true,
                        appliesCameraRaw: metadata.cameraRaw != nil)
    }

    /// Complete serialized descriptive transaction. The existing XMP is read and mutated only
    /// after this photo's URL boundary has been acquired, so Develop/face/caption writes cannot
    /// interleave their read/merge/install phases. A content comparison immediately before the
    /// atomic install catches out-of-process edits and restarts the merge.
    /// `onlyIfExisting` checks existence inside that same transaction, including retries, and
    /// returns false without creating a sidecar when none exists. True means a record was installed.
    /// Embedded read-back mirrors may retain missing orientation from the current source revision;
    /// explicit embedded orientation still wins. Camera Raw properties always remain untouched.
    @discardableResult
    @MetadataSidecarFilesystemActor
    func saveSidecarPreservingDevelopSettingsSerialized(
        metadata: IPTCMetadata,
        for imageURL: URL,
        mergeWithExisting: Bool = false,
        imageSuppliersOverride: [EditorialImageSupplier]? = nil,
        onlyIfExisting: Bool = false,
        preserveExistingOrientationIfMissing: Bool = false,
        expectedSnapshot: XMPSidecarWriteSnapshot? = nil,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> Bool {
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            try await self.updateXMPTransaction(
                for: imageURL,
                expectedSnapshot: expectedSnapshot,
                onlyIfExisting: onlyIfExisting,
                beforeRevisionCheck: beforeRevisionCheck
            ) { xmp in
                var record: IPTCMetadata
                if mergeWithExisting {
                    let existing = XMPMetadataReader.parseMetadata(from: xmp, imageAspect: { nil })
                    record = existing.merged(preferring: metadata)
                } else {
                    record = metadata
                }
                // Explicit batch clear/replace intent must survive the nonempty-value merge.
                if let imageSuppliersOverride {
                    record.imageSuppliers = imageSuppliersOverride
                }
                if preserveExistingOrientationIfMissing, record.exifOrientation == nil {
                    let raw = xmp.tiffOrientation
                        ?? xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
                    record.exifOrientation = raw.flatMap(Int.init)
                }
                XMPDataBuilder.applyDescriptive(record, into: &xmp)
                if let localizedTitles = record.localizedTitles {
                    if localizedTitles.isEmpty {
                        xmp.setValue(
                            .simple("True"),
                            namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty
                        )
                    } else {
                        xmp.removeValue(
                            namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty
                        )
                    }
                }
                xmp.creatorTool = SwiftExifWriteEngine.creatorTool
            }
        }
    }

    /// Exact editorial restore used only while the caller owns this photo's MetadataIOCoordinator
    /// lock. Do not acquire that lock again here. Validate the pre-restore XMP revision and retain
    /// its opaque Develop data and both orientation carriers, including explicit absence.
    @MetadataSidecarFilesystemActor
    func restoreDescriptiveMetadataInHeldTransaction(
        _ metadata: IPTCMetadata,
        for imageURL: URL,
        expectedSnapshot: XMPSidecarWriteSnapshot,
        onInstalled: @Sendable (XMPSidecarWriteSnapshot) -> Void = { _ in }
    ) async throws {
        _ = try await updateXMPTransaction(for: imageURL, expectedSnapshot: expectedSnapshot,
            onInstalled: onInstalled) { xmp in
            let tiffOrientation = xmp.simpleValue(namespace: XMPNamespace.tiff, property: "Orientation")
            let exifOrientation = xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
            XMPDataBuilder.applyDescriptive(metadata, into: &xmp)
            if let localizedTitles = metadata.localizedTitles {
                if localizedTitles.isEmpty {
                    xmp.setValue(.simple("True"), namespace: XMPDataBuilder.aaphotoNamespace,
                                 property: localizedTitleClearedProperty)
                } else {
                    xmp.removeValue(namespace: XMPDataBuilder.aaphotoNamespace,
                                    property: localizedTitleClearedProperty)
                }
            } else {
                xmp.removeValue(namespace: XMPNamespace.dc, property: "title")
                xmp.removeValue(namespace: XMPDataBuilder.aaphotoNamespace,
                                property: localizedTitleClearedProperty)
            }
            for (namespace, value) in [(XMPNamespace.tiff, tiffOrientation), (XMPNamespace.exif, exifOrientation)] {
                if let value {
                    xmp.setValue(.simple(value), namespace: namespace, property: "Orientation")
                } else {
                    xmp.removeValue(namespace: namespace, property: "Orientation")
                }
            }
            xmp.creatorTool = SwiftExifWriteEngine.creatorTool
        }
    }

    /// Completes an explicit metadata write while the caller owns the photo lock. Editorial
    /// fields form an exact record; technical fields change only with explicit captured intent.
    /// An embedded-only write may create a Develop-only sidecar without introducing an IPTC record.
    @MetadataSidecarFilesystemActor
    func writeMetadataInHeldTransaction(
        _ metadata: IPTCMetadata,
        for imageURL: URL,
        expectedSnapshot: XMPSidecarWriteSnapshot,
        onlyIfExisting: Bool,
        replaceDevelopSettings: Bool,
        replaceOrientation: Bool,
        onInstalled: @escaping @Sendable (XMPSidecarWriteSnapshot) -> Void = { _ in },
        validateCommitAuthority: @escaping @Sendable () throws -> Void = {}
    ) async throws -> Bool {
        let technicalOnly = onlyIfExisting && expectedSnapshot.data == nil
        // A RAW+JPEG pair's stem sidecar crs belongs to the RAW: the JPEG's develop settings
        // live in its embedded XMP (the caller refuses sidecar-only targets upfront).
        let writesDevelop = replaceDevelopSettings && ownsDevelopBlock(for: imageURL)
        let createsTechnicalSidecar = writesDevelop && metadata.cameraRaw?.isEmpty == false
        return try await updateXMPTransaction(for: imageURL, expectedSnapshot: expectedSnapshot,
            onlyIfExisting: onlyIfExisting && !createsTechnicalSidecar, onInstalled: onInstalled,
            validateCommitAuthority: validateCommitAuthority) { xmp in
            let tiffOrientation = xmp.simpleValue(namespace: XMPNamespace.tiff, property: "Orientation")
            let exifOrientation = xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
            if !technicalOnly {
                XMPDataBuilder.applyDescriptive(metadata, into: &xmp)
                if let titles = metadata.localizedTitles {
                    if titles.isEmpty {
                        xmp.setValue(.simple("True"), namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty)
                    } else {
                        xmp.removeValue(namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty)
                    }
                }
            }
            if writesDevelop {
                XMPDataBuilder.applyCameraRaw(metadata.cameraRaw,
                    imageAspect: self.imageAspectIfCropAngled(for: imageURL, crop: metadata.cameraRaw?.crop), into: &xmp)
            }
            for (namespace, previous) in [(XMPNamespace.tiff, tiffOrientation), (XMPNamespace.exif, exifOrientation)] {
                let value = replaceOrientation ? metadata.exifOrientation.map(String.init) : previous
                if let value {
                    xmp.setValue(.simple(value), namespace: namespace, property: "Orientation")
                } else {
                    xmp.removeValue(namespace: namespace, property: "Orientation")
                }
            }
            xmp.creatorTool = SwiftExifWriteEngine.creatorTool
        }
    }

    nonisolated func fieldMutationData(for imageURL: URL) throws -> Data? {
        let url = sidecarURL(for: imageURL)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadCorruptFile) }
            return try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return nil }
    }

    /// Caller owns the photo lock. Mutate a single physical field; never mirror a pending draft.
    @MetadataSidecarFilesystemActor
    func mutateFieldInHeldTransaction(_ mutation: MetadataPhysicalFieldMutation, for imageURL: URL,
        expectedSnapshot: XMPSidecarWriteSnapshot, embeddedBaseline: IPTCMetadata,
        onInstalled: @escaping @Sendable (XMPSidecarWriteSnapshot) -> Void
    ) async throws -> Bool {
        guard try fieldMutationData(for: imageURL) == expectedSnapshot.data else { throw MetadataFieldMutationConflict() }
        return try await updateXMPTransaction(for: imageURL, expectedSnapshot: expectedSnapshot,
            onInstalled: onInstalled) { xmp in
            if mutation.isPersonMutation,
               !XMPMetadataReader.parseMetadata(from: xmp, imageAspect: { nil }).hasDescriptiveContent {
                // PersonInImage makes this an authoritative descriptive XMP record. Seed from
                // actual embedded facts, never unrelated pending JSON, before adding that field.
                let orientation = xmp.tiffOrientation
                let exifOrientation = xmp.simpleValue(namespace: XMPNamespace.exif, property: "Orientation")
                let current = XMPMetadataReader.parseMetadata(from: xmp, imageAspect: { nil })
                // Existing rating, label, GPS and technical overlays remain authoritative when
                // adding the first descriptive field to an otherwise technical-only sidecar.
                let seed = embeddedBaseline.merged(preferring: current)
                XMPDataBuilder.applyDescriptive(seed, into: &xmp)
                if expectedSnapshot.data != nil {
                    for (namespace, value) in [(XMPNamespace.tiff, orientation), (XMPNamespace.exif, exifOrientation)] {
                        if let value { xmp.setValue(.simple(value), namespace: namespace, property: "Orientation") }
                        else { xmp.removeValue(namespace: namespace, property: "Orientation") }
                    }
                }
            }
            switch mutation {
            case .rating(let value): xmp.rating = Double(MetadataPhysicalFieldMutation.normalizedRating(value) ?? 0)
            case .label(let value): xmp.label = MetadataPhysicalFieldMutation.normalizedLabel(value) ?? ""
            case .orientation(_, let target):
                xmp.tiffOrientation = String(target)
                xmp.setValue(.simple(String(target)), namespace: XMPNamespace.exif, property: "Orientation")
            case .addPersons, .replacePersons:
                let updated = mutation.persons(applyingTo: xmp.personInImage)
                if updated.isEmpty {
                    xmp.removeValue(namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                } else {
                    xmp.setValue(.array(updated), namespace: XMPNamespace.iptcExt, property: "PersonInImage")
                }
            }
            xmp.creatorTool = SwiftExifWriteEngine.creatorTool
        }
    }

    /// Reads the batch baseline inside the per-photo transaction and replays the captured
    /// mutation after an external revision change. A queued edit cannot replace newer fields
    /// or Develop settings with the UI's stale batch record.
    @MetadataSidecarFilesystemActor
    /// `preservesDevelopSettings` leaves the sidecar's Camera Raw block exactly as stored (a
    /// descriptive-only edit must not round-trip crop, curves and masks through the model).
    func updateSidecarSerialized(
        for imageURL: URL,
        fallback: IPTCMetadata,
        preservesDevelopSettings: Bool = false,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in },
        mutation: @escaping @Sendable (inout IPTCMetadata) -> Void
    ) async throws -> IPTCMetadata {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let url = self.sidecarURL(for: imageURL)
            for attempt in 0..<Self.transactionRetryLimit {
                let sourceData = try Self.currentData(at: url)
                var xmp = try sourceData.map { try XMPReader.readFromXML($0) } ?? XMPData()
                var metadata = sourceData == nil ? fallback : XMPMetadataReader.parseMetadata(
                    from: xmp, imageAspect: { ImagePixelAspect.aspect(at: imageURL) }
                )
                mutation(&metadata)
                XMPDataBuilder.applyDescriptive(metadata, into: &xmp)
                if let titles = metadata.localizedTitles {
                    if titles.isEmpty {
                        xmp.setValue(.simple("True"), namespace: XMPDataBuilder.aaphotoNamespace,
                                     property: localizedTitleClearedProperty)
                    } else {
                        xmp.removeValue(namespace: XMPDataBuilder.aaphotoNamespace,
                                        property: localizedTitleClearedProperty)
                    }
                }
                if !preservesDevelopSettings, self.ownsDevelopBlock(for: imageURL) {
                    XMPDataBuilder.applyCameraRaw(
                        metadata.cameraRaw,
                        imageAspect: self.imageAspectIfCropAngled(for: imageURL, crop: metadata.cameraRaw?.crop),
                        into: &xmp
                    )
                }
                xmp.creatorTool = SwiftExifWriteEngine.creatorTool
                let staged = Data(XMPWriter.generateXML(xmp).utf8)
                _ = try XMPReader.readFromXML(staged)
                beforeRevisionCheck(attempt)
                await Task.yield()
                guard try Self.currentData(at: url) == sourceData else { continue }
                try Self.installSidecarBytes(staged, at: url)
                let installed = try Data(contentsOf: url)
                guard installed == staged else { throw CocoaError(.fileWriteUnknown) }
                return XMPMetadataReader.parseMetadata(
                    from: try XMPReader.readFromXML(installed),
                    imageAspect: { ImagePixelAspect.aspect(at: imageURL) }
                )
            }
            throw DescriptiveMetadataWriteError.staleXMPSidecar(url)
        }
    }

    /// Complete serialized full-record transaction for workflows that intentionally own both the
    /// descriptive and Develop portions of the sidecar.
    @MetadataSidecarFilesystemActor
    func saveSidecarSerialized(
        metadata: IPTCMetadata,
        for imageURL: URL
    ) async throws {
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            _ = try await self.updateXMPTransaction(for: imageURL) { xmp in
                XMPDataBuilder.applyDescriptive(metadata, into: &xmp)
                if let localizedTitles = metadata.localizedTitles {
                    if localizedTitles.isEmpty {
                        xmp.setValue(
                            .simple("True"),
                            namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty
                        )
                    } else {
                        xmp.removeValue(
                            namespace: XMPDataBuilder.aaphotoNamespace,
                            property: localizedTitleClearedProperty
                        )
                    }
                }
                // Unchanged develop settings keep the stored block verbatim (no RAW-pair ownership
                // decision, so descriptive saves don't relist the folder).
                let stored = XMPMetadataReader.parseMetadata(from: xmp,
                    imageAspect: { ImagePixelAspect.aspect(at: imageURL) }).cameraRaw
                if metadata.cameraRaw != stored, self.ownsDevelopBlock(for: imageURL) {
                    XMPDataBuilder.applyCameraRaw(
                        metadata.cameraRaw,
                        imageAspect: self.imageAspectIfCropAngled(
                            for: imageURL,
                            crop: metadata.cameraRaw?.crop
                        ),
                        into: &xmp
                    )
                }
                xmp.creatorTool = SwiftExifWriteEngine.creatorTool
            }
        }
    }

    /// Complete serialized Develop transaction. Descriptive and third-party namespaces are
    /// retained from the source revision used for this attempt.
    @MetadataSidecarFilesystemActor
    func saveCameraRawOnlySerialized(
        _ settings: CameraRawSettings?,
        orientation: Int?,
        for imageURL: URL
    ) async throws {
        _ = try await saveCameraRawOnlySerializedReturningSnapshot(
            settings,
            orientation: orientation,
            for: imageURL
        )
    }

    /// Complete serialized Develop transaction returning the committed sidecar snapshot when written.
    @MetadataSidecarFilesystemActor
    func saveCameraRawOnlySerializedReturningSnapshot(
        _ settings: CameraRawSettings?,
        orientation: Int?,
        for imageURL: URL
    ) async throws -> XMPSidecarWriteSnapshot? {
        if let rawURL = PhotoSidecarOwnership.developOwningRawSibling(of: imageURL, requiringFreshListing: true) {
            // Clearing the JPEG's develop must not erase the RAW's; writing it would overwrite it.
            guard let settings, !settings.isEmpty else { return nil }
            throw StemSidecarDevelopOwnedByRawError(imageURL: imageURL, rawURL: rawURL)
        }
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let isReset = (settings == nil || settings?.isEmpty == true)
            let capturedSnapshot = OSAllocatedUnfairLock<XMPSidecarWriteSnapshot?>(initialState: nil)
            _ = try await self.updateXMPTransaction(
                for: imageURL,
                onlyIfExisting: isReset,
                onInstalled: { snapshot in
                    capturedSnapshot.withLock { $0 = snapshot }
                }
            ) { xmp in
                if let settings, !settings.isEmpty {
                    XMPDataBuilder.applyCameraRaw(
                        settings,
                        imageAspect: self.imageAspectIfCropAngled(for: imageURL, crop: settings.crop),
                        into: &xmp
                    )
                    if let orientation {
                        let value = String(orientation)
                        xmp.setValue(.simple(value), namespace: XMPNamespace.tiff, property: "Orientation")
                        xmp.setValue(.simple(value), namespace: XMPNamespace.exif, property: "Orientation")
                    }
                    xmp.creatorTool = SwiftExifWriteEngine.creatorTool
                } else {
                    XMPDataBuilder.removeCRSBlock(&xmp)
                }
            }
            return capturedSnapshot.withLock { $0 }
        }
    }

    /// Read-modify-write of the crs block from the revision being replaced. Callers must hold the
    /// URL lock (see `pasteCameraRawSerialized`).
    @MetadataSidecarFilesystemActor
    func updateCameraRawTransaction(
        for imageURL: URL,
        mutation: @escaping @Sendable (CameraRawSettings?) -> CameraRawSettings
    ) async throws {
        if let rawURL = PhotoSidecarOwnership.developOwningRawSibling(of: imageURL, requiringFreshListing: true) {
            throw StemSidecarDevelopOwnedByRawError(imageURL: imageURL, rawURL: rawURL)
        }
        _ = try await updateXMPTransaction(for: imageURL) { xmp in
            let existing = XMPMetadataReader.parseMetadata(
                from: xmp, imageAspect: { ImagePixelAspect.aspect(at: imageURL) }
            ).cameraRaw
            let updated = mutation(existing)
            XMPDataBuilder.applyCameraRaw(
                updated,
                imageAspect: self.imageAspectIfCropAngled(for: imageURL, crop: updated.crop),
                into: &xmp
            )
            xmp.creatorTool = SwiftExifWriteEngine.creatorTool
        }
    }

    /// Atomic read-modify-write of the Camera Raw block under the per-photo URL lock.
    /// Verifies `imageURL` still exists before writing, merges against the latest sidecar
    /// (or `fallbackExisting` when no sidecar exists yet), and returns the merged settings,
    /// installed sidecar snapshot, and parsed XMP metadata so callers can keep live editor
    /// baselines synchronized without causing stale-sidecar conflicts.
    ///
    /// - Important: `fallbackExisting` executes while holding `MetadataIOCoordinator.shared.withLock`
    ///   for `imageURL`. Callers must not re-enter `MetadataIOCoordinator` for the same URL
    ///   (e.g., use `SwiftExifReadService.readFullMetadataHoldingLock(url:)`).
    @MetadataSidecarFilesystemActor
    func updateCameraRawAtomicallySerialized(
        for imageURL: URL,
        fallbackExisting: @escaping @Sendable () async throws -> CameraRawSettings?,
        mutation: @escaping @Sendable (CameraRawSettings?) -> CameraRawSettings?
    ) async throws -> (
        merged: CameraRawSettings?,
        hadExistingWithoutSidecar: Bool,
        wroteSidecar: Bool,
        snapshot: XMPSidecarWriteSnapshot?,
        parsedXMP: IPTCMetadata?
    ) {
        if let rawURL = PhotoSidecarOwnership.developOwningRawSibling(of: imageURL, requiringFreshListing: true) {
            throw StemSidecarDevelopOwnedByRawError(imageURL: imageURL, rawURL: rawURL)
        }
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            guard FileManager.default.fileExists(atPath: imageURL.path) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let existingSidecarData = try self.fieldMutationData(for: imageURL)
            let sidecarExisted = existingSidecarData != nil
            let seededEmbedded: CameraRawSettings?
            if sidecarExisted {
                seededEmbedded = nil
            } else {
                seededEmbedded = try await fallbackExisting()
            }

            if !sidecarExisted {
                let candidateMerged = mutation(seededEmbedded)
                guard let candidateMerged, !candidateMerged.isEmpty else {
                    return (
                        merged: nil,
                        hadExistingWithoutSidecar: seededEmbedded?.isEmpty == false,
                        wroteSidecar: false,
                        snapshot: nil,
                        parsedXMP: nil
                    )
                }
            }

            let capturedState = OSAllocatedUnfairLock<(merged: CameraRawSettings?, snapshot: XMPSidecarWriteSnapshot?)>(
                initialState: (nil, nil)
            )
            let wrote = try await self.updateXMPTransaction(
                for: imageURL,
                onlyIfExisting: false,
                onInstalled: { snapshot in
                    capturedState.withLock { $0.snapshot = snapshot }
                }
            ) { xmp in
                let latestSidecar = XMPMetadataReader.parseMetadata(
                    from: xmp,
                    imageAspect: { ImagePixelAspect.aspect(at: imageURL) }
                ).cameraRaw
                let baseExisting = (latestSidecar?.isEmpty == false) ? latestSidecar : seededEmbedded
                let updated = mutation(baseExisting)
                capturedState.withLock { $0.merged = updated }
                if let updated, !updated.isEmpty {
                    XMPDataBuilder.applyCameraRaw(
                        updated,
                        imageAspect: self.imageAspectIfCropAngled(for: imageURL, crop: updated.crop),
                        into: &xmp
                    )
                    xmp.creatorTool = SwiftExifWriteEngine.creatorTool
                } else {
                    XMPDataBuilder.removeCRSBlock(&xmp)
                    xmp.creatorTool = SwiftExifWriteEngine.creatorTool
                }
            }

            let (finalMerged, installedSnapshot) = capturedState.withLock { ($0.merged, $0.snapshot) }

            let parsedXMP: IPTCMetadata?
            if let data = installedSnapshot?.data, let parsed = try? XMPReader.readFromXML(data) {
                parsedXMP = XMPMetadataReader.parseMetadata(
                    from: parsed,
                    imageAspect: { ImagePixelAspect.aspect(at: imageURL) }
                )
            } else {
                parsedXMP = nil
            }
            return (
                merged: finalMerged,
                hadExistingWithoutSidecar: false,
                wroteSidecar: wrote,
                snapshot: installedSnapshot,
                parsedXMP: parsedXMP
            )
        }
    }

    func saveCameraRawOnly(_ settings: CameraRawSettings?, orientation: Int?, for imageURL: URL) throws {
        if let rawURL = PhotoSidecarOwnership.developOwningRawSibling(of: imageURL, requiringFreshListing: true) {
            guard let settings, !settings.isEmpty else { return }
            throw StemSidecarDevelopOwnedByRawError(imageURL: imageURL, rawURL: rawURL)
        }
        let url = sidecarURL(for: imageURL)
        if let settings, !settings.isEmpty {
            var xmp: XMPData
            if FileManager.default.fileExists(atPath: url.path) {
                xmp = try XMPSidecar.read(from: url)
            } else {
                xmp = XMPData()
            }
            XMPDataBuilder.applyCameraRaw(
                settings,
                imageAspect: imageAspectIfCropAngled(for: imageURL, crop: settings.crop),
                into: &xmp
            )
            if let orientation {
                let value = String(orientation)
                xmp.setValue(.simple(value), namespace: XMPNamespace.tiff, property: "Orientation")
                xmp.setValue(.simple(value), namespace: XMPNamespace.exif, property: "Orientation")
            }
            xmp.creatorTool = SwiftExifWriteEngine.creatorTool
            try writeXMP(xmp, to: url)
        } else if FileManager.default.fileExists(atPath: url.path) {
            var xmp = try XMPSidecar.read(from: url)
            XMPDataBuilder.removeCRSBlock(&xmp)
            try writeXMP(xmp, to: url)
        }
    }

    // MARK: - Write

    /// False for the non-RAW half of a RAW+JPEG pair: the shared stem sidecar's Camera Raw block
    /// belongs to the RAW and is left exactly as stored by every write made for the JPEG.
    nonisolated private func ownsDevelopBlock(for imageURL: URL) -> Bool {
        !PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: imageURL, requiringFreshListing: true)
    }

    nonisolated private func writeXMP(_ xmp: XMPData, to url: URL) throws {
        let xml = XMPWriter.generateXML(xmp)
        guard let data = xml.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        // `.atomic` keeps the sidecar crash-safe (XMPSidecar.write is a plain non-atomic write).
        try Self.installSidecarBytes(data, at: url)
    }

    /// `data` with its Camera Raw (crs) and app-private develop block removed (masks, Anonymizer,
    /// watermarks, film, layer order); descriptive metadata and other namespaces are kept. Nil
    /// when the bytes carry no develop settings, or don't parse (such a sidecar can't hand
    /// develop settings to anything either).
    nonisolated static func removingDevelopBlock(from data: Data) -> Data? {
        guard let xmp = try? XMPReader.readFromXML(data),
              XMPMetadataReader.parseMetadata(from: xmp, imageAspect: { nil }).cameraRaw != nil
        else { return nil }
        var stripped = xmp
        XMPDataBuilder.removeCRSBlock(&stripped)
        guard let output = XMPWriter.generateXML(stripped).data(using: .utf8),
              (try? XMPReader.readFromXML(output)) != nil else { return nil }
        return output
    }

    /// Atomic sidecar install that tells the RAW-sibling index this folder change was our own
    /// (a sidecar write never creates a RAW), so a batch of sidecar saves doesn't relist the
    /// folder after every write.
    nonisolated static func installSidecarBytes(_ data: Data, at url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let before = PhotoRawStemIndex.folderModification(folder)
        try data.write(to: url, options: .atomic)
        PhotoRawStemIndex.shared.noteOwnWrite(in: folder, previousModification: before)
    }

    /// Read/merge/revision-check/stage/install/read-back loop used by every new asynchronous XMP
    /// entry point. `Task.yield()` is intentional: it gives file presenters and external editors a
    /// chance to publish a pending replacement before the content-token check.
    @discardableResult
    @MetadataSidecarFilesystemActor
    private func updateXMPTransaction(
        for imageURL: URL,
        expectedSnapshot: XMPSidecarWriteSnapshot? = nil,
        onlyIfExisting: Bool = false,
        beforeRevisionCheck: @Sendable (Int) -> Void = { _ in },
        onInstalled: @Sendable (XMPSidecarWriteSnapshot) -> Void = { _ in },
        validateCommitAuthority: @Sendable () throws -> Void = {},
        mutation: @Sendable (inout XMPData) -> Void
    ) async throws -> Bool {
        let url = sidecarURL(for: imageURL)
        for attempt in 0..<Self.transactionRetryLimit {
            let sourceData = try Self.currentData(at: url)
            if let expectedSnapshot, sourceData != expectedSnapshot.data {
                throw DescriptiveMetadataWriteError.staleXMPSidecar(url)
            }
            // Re-evaluate on every retry: an external deletion must not recreate the sidecar.
            guard !onlyIfExisting || sourceData != nil else { return false }
            var xmp: XMPData
            if let sourceData {
                xmp = try XMPReader.readFromXML(sourceData)
            } else {
                xmp = XMPData()
            }
            mutation(&xmp)

            let xml = XMPWriter.generateXML(xmp)
            guard let stagedData = xml.data(using: .utf8) else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            // Validate the staged schema before it can replace the recoverable source bytes.
            _ = try XMPReader.readFromXML(stagedData)

            beforeRevisionCheck(attempt)
            await Task.yield()
            guard try Self.currentData(at: url) == sourceData else { continue }

            // No suspension separates this caller check from physical publication.
            try validateCommitAuthority()
            try Self.installSidecarBytes(stagedData, at: url)
            onInstalled(XMPSidecarWriteSnapshot(data: stagedData))
            let installedData = try Data(contentsOf: url)
            guard installedData == stagedData else {
                throw CocoaError(.fileWriteUnknown)
            }
            _ = try XMPReader.readFromXML(installedData)
            return true
        }
        throw DescriptiveMetadataWriteError.staleXMPSidecar(url)
    }

    private nonisolated static func currentData(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Sensor-frame aspect for the ACR crop-convention conversion — read from the image header only
    /// when the crop is angled (the conversion is the identity at angle 0, so straight crops skip
    /// the file I/O).
    nonisolated private func imageAspectIfCropAngled(for imageURL: URL, crop: CameraRawCrop?) -> Double? {
        guard let crop, abs(crop.angle ?? 0) > 0.0001 else { return nil }
        return ImagePixelAspect.aspect(at: imageURL)
    }
}

/// Parsed `.xmp` orientations keyed by sidecar path, each tagged with the file identity it was
/// read from (see `XMPSidecarService.sidecarOrientation`). Bounded: a folder larger than the
/// cap simply starts over, which costs one re-parse per file.
nonisolated final class SidecarOrientationMemo: Sendable {
    struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private struct Entry: Sendable {
        let stamp: Stamp
        let orientation: Int?
    }

    static let shared = SidecarOrientationMemo()
    private static let capacity = 20_000

    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    /// The memoized orientation (`.some(nil)` = the sidecar has none), or nil when unknown or stale.
    func value(for path: String, stamp: Stamp) -> Int?? {
        entries.withLock { entries in
            guard let entry = entries[path], entry.stamp == stamp else { return nil }
            return .some(entry.orientation)
        }
    }

    func store(_ orientation: Int?, for path: String, stamp: Stamp) {
        entries.withLock { entries in
            if entries.count >= Self.capacity, entries[path] == nil { entries.removeAll(keepingCapacity: true) }
            entries[path] = Entry(stamp: stamp, orientation: orientation)
        }
    }

    func remove(_ path: String) {
        _ = entries.withLock { $0.removeValue(forKey: path) }
    }
}
