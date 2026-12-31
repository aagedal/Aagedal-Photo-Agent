import CoreGraphics
import Foundation
import ImageIO

nonisolated enum AnalysisReportSnapshotError: Error, Equatable, LocalizedError, Sendable {
    case invalidCase
    case sourceRevisionChanged
    case solarCalculationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidCase:
            String(localized: "The analysis case is not valid and cannot be frozen for a report.")
        case .sourceRevisionChanged:
            String(localized: "The source bytes no longer match the revision used by this analysis case.")
        case .solarCalculationFailed(let detail):
            String(localized: "The saved solar-position calculation could not be reproduced: \(detail)")
        }
    }
}

/// The map content policy applied when an immutable report snapshot is created.
///
/// Apple map tiles and imagery remain live MapKit content. The report freezes geographic evidence
/// in WGS 84 and renders it over an app-generated schematic instead of persisting or redistributing
/// MapKit content. A Maps URL lets the reader reopen the captured viewport in the live service.
nonisolated enum AnalysisReportMapRendering: String, Codable, Sendable {
    case schematicWGS84
}

/// Frozen, reproducible solar-position evidence derived from the saved case input.
///
/// The location and timestamp are copied here even though the surrounding report also contains
/// map and timeline evidence. This keeps the calculation self-contained when a linked timeline
/// row is later removed and makes the exact calculator input unambiguous to downstream renderers.
nonisolated struct AnalysisReportSolarEvidence: Codable, Equatable, Sendable {
    let coordinate: AnalysisGeoCoordinate
    let locationEvidenceID: UUID
    let locationSource: AnalysisLocationEvidenceSource
    let locationSourceDetail: String
    let locationPlaceName: String?
    let overlay: AnalysisSolarOverlayState
    let linkedTimestampEvidence: AnalysisTimestampEvidence?
    let day: AnalysisSolarDay

    var linkedTimestampEvidenceIsAvailable: Bool {
        guard overlay.linkedTimestampEvidenceID != nil else { return false }
        return linkedTimestampEvidence != nil
    }

    static func capture(
        from state: AnalysisMapState,
        timestampEvidence: [AnalysisTimestampEvidence]
    ) throws -> AnalysisReportSolarEvidence? {
        guard let overlay = state.solarOverlay,
              let location = state.investigationLocation else { return nil }
        guard overlay.validate(), location.validate(),
              let instant = overlay.timestamp.resolvedInstant,
              let utcOffsetMinutes = overlay.timestamp.utcOffsetMinutes else {
            throw AnalysisReportSnapshotError.invalidCase
        }

        let day = try AnalysisSolarPositionCalculator.calculate(
            input: AnalysisSolarInput(
                instant: instant,
                coordinate: location.coordinate
            ),
            civilDayOffsetMinutes: utcOffsetMinutes
        )
        guard day.method == overlay.calculationMethod else {
            throw AnalysisReportSnapshotError.solarCalculationFailed(
                String(localized: "The calculator returned a different method version.")
            )
        }

        let linkedEvidence = overlay.linkedTimestampEvidenceID.flatMap { identifier in
            timestampEvidence.first { $0.id == identifier }
        }
        return AnalysisReportSolarEvidence(
            coordinate: location.coordinate,
            locationEvidenceID: location.id,
            locationSource: location.source,
            locationSourceDetail: location.sourceDetail,
            locationPlaceName: location.placeName,
            overlay: overlay,
            linkedTimestampEvidence: linkedEvidence,
            day: day
        )
    }
}

nonisolated struct AnalysisReportMapEvidence: Codable, Equatable, Sendable {
    static let coordinateReferenceSystem = "WGS 84 (EPSG:4326)"
    static let imageryDisclosure =
        String(localized: "Schematic map generated from case coordinates. No Apple Maps tiles or imagery are embedded.")

    let rendering: AnalysisReportMapRendering
    private(set) var viewport: AnalysisMapViewport
    let liveMapStyle: AnalysisMapStyle
    let investigationLocation: AnalysisLocationEvidence?
    let visibleAnnotations: [AnalysisMapAnnotation]
    let solarEvidence: AnalysisReportSolarEvidence?
    let liveMapReference: URL
    let coordinateSystem: String
    let disclosure: String
    let capturedAt: Date

    /// The same evidence framed for a figure of the given width/height, north-up and without
    /// stretching (see `AnalysisMapViewport.fitted(toAspect:)`).
    func fitted(toAspect aspect: CGFloat) -> AnalysisReportMapEvidence {
        var copy = self
        copy.viewport = viewport.fitted(toAspect: Double(aspect))
        return copy
    }

    /// `folderMapAnnotations` are the folder-wide map document's annotations, which the live map
    /// draws alongside the case; visible ones are frozen with the case's own annotations.
    init?(
        state: AnalysisMapState,
        folderMapAnnotations: [AnalysisMapAnnotation] = [],
        solarEvidence: AnalysisReportSolarEvidence? = nil,
        capturedAt: Date
    ) {
        guard let viewport = state.viewport, viewport.isValid else { return nil }
        self.rendering = .schematicWGS84
        self.viewport = viewport
        self.liveMapStyle = state.style
        self.investigationLocation = state.investigationLocation
        var seenAnnotationIDs = Set<UUID>()
        self.visibleAnnotations = (state.annotations + folderMapAnnotations)
            .filter { $0.isVisible && seenAnnotationIDs.insert($0.id).inserted }
        self.solarEvidence = solarEvidence
        self.liveMapReference = Self.makeLiveMapReference(
            viewport: viewport,
            style: state.style
        )
        self.coordinateSystem = Self.coordinateReferenceSystem
        self.disclosure = Self.imageryDisclosure
        self.capturedAt = capturedAt
    }

    private static func makeLiveMapReference(
        viewport: AnalysisMapViewport,
        style: AnalysisMapStyle
    ) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "ll", value: coordinatePair(
                viewport.center.latitude,
                viewport.center.longitude
            )),
            URLQueryItem(name: "spn", value: coordinatePair(
                viewport.latitudeDelta,
                viewport.longitudeDelta
            )),
            URLQueryItem(name: "t", value: mapTypeQueryValue(for: style)),
        ]
        // Every input has already passed finite/range validation, and these components are fixed.
        return components.url!
    }

    private static func coordinatePair(_ first: Double, _ second: Double) -> String {
        String(
            format: "%.8f,%.8f",
            locale: Locale(identifier: "en_US_POSIX"),
            first,
            second
        )
    }

    private static func mapTypeQueryValue(for style: AnalysisMapStyle) -> String {
        switch style {
        case .standard, .muted: "m"
        case .hybrid: "h"
        case .satellite: "k"
        case .openStreetMap: "m"
        }
    }
}

/// Analyzer execution metadata without a second, unfiltered copy of its findings.
nonisolated struct AnalysisReportAnalyzerRun: Codable, Equatable, Sendable {
    let analyzerID: String
    let analyzerVersion: Int
    let cacheKey: String
    let sourceRepresentation: AnalysisInputRepresentation
    let status: AnalysisAnalyzerRunStatus
    let startedAt: Date?
    let completedAt: Date?
    let errorMessage: String?

    init(run: AnalysisAnalyzerRun) {
        analyzerID = run.analyzerID
        analyzerVersion = run.analyzerVersion
        cacheKey = run.cacheKey
        sourceRepresentation = run.sourceRepresentation
        status = run.status
        startedAt = run.startedAt
        completedAt = run.completedAt
        errorMessage = run.errorMessage
    }
}

/// Integer pixel bounds captured for a report figure.
///
/// Coordinates use a top-left origin. Keeping the rounded bounds in the snapshot makes the crop
/// reproducible and prevents the renderer from making a different floating-point rounding choice.
nonisolated struct AnalysisReportPixelRect: Codable, Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

/// One investigator-selected crop of the original, upright source representation.
///
/// The crop is extracted at one decoded source pixel per crop pixel. Report layout may visually
/// scale the embedded raster to fit the paper, but the extraction itself never interpolates.
nonisolated struct AnalysisReportEvidenceCrop: Codable, Equatable, Sendable {
    static let scaleLabel = String(localized: "1:1 source-pixel extraction")
    static let interpolationLabel = String(localized: "No interpolation")

    let displayPixelRect: AnalysisReportPixelRect
    let sourcePixelRect: AnalysisReportPixelRect
    let displayedSourceWidth: Int
    let displayedSourceHeight: Int
    let scaleLabel: String
    let interpolationLabel: String

    init?(originalDisplayNormalizedRect: CGRect, source: SourceImageRevision) {
        guard let sourceWidth = source.pixelWidth,
              let sourceHeight = source.pixelHeight,
              let transform = try? DisplayImageTransform(
                  sourcePixelWidth: sourceWidth,
                  sourcePixelHeight: sourceHeight,
                  exifOrientation: source.exifOrientation
              ) else {
            return nil
        }

        let displayedSize = transform.fullDisplayedPixelSize
        guard let displayedBounds = Self.pixelRect(
            for: originalDisplayNormalizedRect,
            imageWidth: Int(displayedSize.width),
            imageHeight: Int(displayedSize.height)
        ) else {
            return nil
        }
        let normalizedDisplayedBounds = CGRect(
            x: displayedBounds.minX / displayedSize.width,
            y: displayedBounds.minY / displayedSize.height,
            width: displayedBounds.width / displayedSize.width,
            height: displayedBounds.height / displayedSize.height
        )
        let sourceBounds = transform.sourcePixelRect(
            fromDisplayNormalized: normalizedDisplayedBounds
        ).standardized
        guard let sourcePixelBounds = Self.outwardPixelRect(
            sourceBounds,
            pixelWidth: sourceWidth,
            pixelHeight: sourceHeight
        ) else {
            return nil
        }

        displayPixelRect = AnalysisReportPixelRect(
            x: Int(displayedBounds.minX),
            y: Int(displayedBounds.minY),
            width: Int(displayedBounds.width),
            height: Int(displayedBounds.height)
        )
        sourcePixelRect = sourcePixelBounds
        displayedSourceWidth = Int(displayedSize.width)
        displayedSourceHeight = Int(displayedSize.height)
        scaleLabel = Self.scaleLabel
        interpolationLabel = Self.interpolationLabel
    }

    var normalizedDisplayRect: CGRect {
        CGRect(
            x: CGFloat(displayPixelRect.x) / CGFloat(displayedSourceWidth),
            y: CGFloat(displayPixelRect.y) / CGFloat(displayedSourceHeight),
            width: CGFloat(displayPixelRect.width) / CGFloat(displayedSourceWidth),
            height: CGFloat(displayPixelRect.height) / CGFloat(displayedSourceHeight)
        )
    }

    /// Converts a normalized display rect (`0...1`) into integer pixel bounds, allowing any
    /// region with at least 1×1 clipped pixel extent (unlike interactive scope drags, which
    /// enforce a minimum normalized dimension to ignore accidental clicks).
    static func pixelRect(
        for normalizedRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        guard imageWidth > 0, imageHeight > 0 else { return nil }

        let rect = normalizedRect.standardized.intersection(
            CGRect(x: 0, y: 0, width: 1, height: 1)
        )
        guard !rect.isNull, rect.width > 0, rect.height > 0 else {
            return nil
        }

        let width = CGFloat(imageWidth)
        let height = CGFloat(imageHeight)
        let minX = max(0, min(width - 1, lowerPixelBoundary(rect.minX * width)))
        let minY = max(0, min(height - 1, lowerPixelBoundary(rect.minY * height)))
        let maxX = max(minX + 1, min(width, upperPixelBoundary(rect.maxX * width)))
        let maxY = max(minY + 1, min(height, upperPixelBoundary(rect.maxY * height)))
        guard maxX - minX >= 1, maxY - minY >= 1 else { return nil }
        return CGRect(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
    }

    private static func lowerPixelBoundary(_ value: CGFloat) -> CGFloat {
        let nearest = value.rounded()
        return abs(value - nearest) < 0.000_001 ? nearest : floor(value)
    }

    private static func upperPixelBoundary(_ value: CGFloat) -> CGFloat {
        let nearest = value.rounded()
        return abs(value - nearest) < 0.000_001 ? nearest : ceil(value)
    }

    private static func outwardPixelRect(
        _ rect: CGRect,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> AnalysisReportPixelRect? {
        let bounds = rect.intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
        let minX = max(0, Int(floor(bounds.minX)))
        let minY = max(0, Int(floor(bounds.minY)))
        let maxX = min(pixelWidth, Int(ceil(bounds.maxX)))
        let maxY = min(pixelHeight, Int(ceil(bounds.maxY)))
        guard maxX > minX, maxY > minY else { return nil }
        return AnalysisReportPixelRect(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
    }
}

/// One zoomed true-pixel crop extracted for a visible region annotation (`rectangle`, `ellipse`, or `polygon`).
nonisolated struct AnalysisReportAnnotationCrop: Codable, Equatable, Sendable, Identifiable {
    let annotationID: UUID
    let annotationKind: AnalysisAnnotationKind
    let title: String
    let note: String?
    let crop: AnalysisReportEvidenceCrop

    var id: UUID { annotationID }
}

/// A deep value snapshot used as the sole input to report rendering.
///
/// Report generators must not retain an `AnalysisCase` or workspace model. Creating this value
/// validates a freshly captured source revision, copies all report inputs, filters user-excluded
/// findings, and establishes deterministic ordering. Edits made after creation cannot mix with an
/// export already in progress.
nonisolated struct AnalysisReportSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 5

    let schemaVersion: Int
    let id: UUID
    let createdAt: Date
    let appVersion: String
    let appBuild: String
    let caseID: UUID
    let caseTitle: String
    let caseUpdatedAt: Date
    let source: SourceImageRevision
    let representation: AnalysisSourceRepresentation
    let analyzerRuns: [AnalysisReportAnalyzerRun]
    let sourceFacts: AnalysisSourceFacts?
    let rawMetadata: [AnalysisRawMetadataEntry]
    let includedFindings: [AnalysisFinding]
    let evidenceCrop: AnalysisReportEvidenceCrop?
    let annotationCrops: [AnalysisReportAnnotationCrop]
    let photoAnnotations: [AnalysisAnnotation]
    let timestampEvidence: [AnalysisTimestampEvidence]
    let observations: [AnalysisObservation]
    let mapEvidence: AnalysisReportMapEvidence?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case createdAt
        case appVersion
        case appBuild
        case caseID
        case caseTitle
        case caseUpdatedAt
        case source
        case representation
        case analyzerRuns
        case sourceFacts
        case rawMetadata
        case includedFindings
        case evidenceCrop
        case annotationCrops
        case photoAnnotations
        case timestampEvidence
        case observations
        case mapEvidence
    }

    init(
        schemaVersion: Int,
        id: UUID,
        createdAt: Date,
        appVersion: String,
        appBuild: String,
        caseID: UUID,
        caseTitle: String,
        caseUpdatedAt: Date,
        source: SourceImageRevision,
        representation: AnalysisSourceRepresentation,
        analyzerRuns: [AnalysisReportAnalyzerRun],
        sourceFacts: AnalysisSourceFacts?,
        rawMetadata: [AnalysisRawMetadataEntry],
        includedFindings: [AnalysisFinding],
        evidenceCrop: AnalysisReportEvidenceCrop?,
        annotationCrops: [AnalysisReportAnnotationCrop] = [],
        photoAnnotations: [AnalysisAnnotation],
        timestampEvidence: [AnalysisTimestampEvidence],
        observations: [AnalysisObservation],
        mapEvidence: AnalysisReportMapEvidence?
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.caseID = caseID
        self.caseTitle = caseTitle
        self.caseUpdatedAt = caseUpdatedAt
        self.source = source
        self.representation = representation
        self.analyzerRuns = analyzerRuns
        self.sourceFacts = sourceFacts
        self.rawMetadata = rawMetadata
        self.includedFindings = includedFindings
        self.evidenceCrop = evidenceCrop
        self.annotationCrops = annotationCrops
        self.photoAnnotations = photoAnnotations
        self.timestampEvidence = timestampEvidence
        self.observations = observations
        self.mapEvidence = mapEvidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        appVersion = try container.decode(String.self, forKey: .appVersion)
        appBuild = try container.decode(String.self, forKey: .appBuild)
        caseID = try container.decode(UUID.self, forKey: .caseID)
        caseTitle = try container.decode(String.self, forKey: .caseTitle)
        caseUpdatedAt = try container.decode(Date.self, forKey: .caseUpdatedAt)
        source = try container.decode(SourceImageRevision.self, forKey: .source)
        representation = try container.decode(AnalysisSourceRepresentation.self, forKey: .representation)
        analyzerRuns = try container.decode([AnalysisReportAnalyzerRun].self, forKey: .analyzerRuns)
        sourceFacts = try container.decodeIfPresent(AnalysisSourceFacts.self, forKey: .sourceFacts)
        rawMetadata = try container.decode([AnalysisRawMetadataEntry].self, forKey: .rawMetadata)
        includedFindings = try container.decode([AnalysisFinding].self, forKey: .includedFindings)
        evidenceCrop = try container.decodeIfPresent(AnalysisReportEvidenceCrop.self, forKey: .evidenceCrop)
        annotationCrops = try container.decodeIfPresent([AnalysisReportAnnotationCrop].self, forKey: .annotationCrops) ?? []
        photoAnnotations = try container.decode([AnalysisAnnotation].self, forKey: .photoAnnotations)
        timestampEvidence = try container.decode([AnalysisTimestampEvidence].self, forKey: .timestampEvidence)
        observations = try container.decode([AnalysisObservation].self, forKey: .observations)
        mapEvidence = try container.decodeIfPresent(AnalysisReportMapEvidence.self, forKey: .mapEvidence)
    }

    var counterEvidence: [AnalysisCounterEvidence] {
        AnalysisCounterEvidence.summaries(for: photoAnnotations)
    }

    /// Re-hashes the current source bytes immediately before freezing report inputs.
    static func capture(
        from analysisCase: AnalysisCase,
        sourceURL: URL,
        appVersion: String,
        appBuild: String,
        originalDisplayEvidenceCrop: CGRect? = nil,
        folderMapAnnotations: [AnalysisMapAnnotation] = [],
        id: UUID = UUID(),
        now: Date = Date()
    ) async throws -> AnalysisReportSnapshot {
        let caseSourceFacts = analysisCase.analyzerRuns
            .sorted {
                if $0.analyzerID != $1.analyzerID { return $0.analyzerID < $1.analyzerID }
                return $0.analyzerVersion < $1.analyzerVersion
            }
            .lazy
            .compactMap { $0.output?.sourceFacts }
            .first
        var pixelWidth = analysisCase.source.pixelWidth ?? caseSourceFacts?.pixelWidth
        var pixelHeight = analysisCase.source.pixelHeight ?? caseSourceFacts?.pixelHeight
        var exifOrientation = analysisCase.source.exifOrientation ?? caseSourceFacts?.orientation
        if pixelWidth == nil || pixelHeight == nil {
            let header = await Task.detached(priority: .userInitiated) {
                Self.readImageHeaderDimensions(at: sourceURL)
            }.value
            pixelWidth = pixelWidth ?? header?.width
            pixelHeight = pixelHeight ?? header?.height
            exifOrientation = exifOrientation ?? header?.orientation
        }
        let revision = try await SourceImageRevision.capture(
            at: sourceURL,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            exifOrientation: exifOrientation
        )
        return try create(
            from: analysisCase,
            validatedSource: revision,
            appVersion: appVersion,
            appBuild: appBuild,
            originalDisplayEvidenceCrop: originalDisplayEvidenceCrop,
            folderMapAnnotations: folderMapAnnotations,
            id: id,
            now: now
        )
    }

    private static func readImageHeaderDimensions(
        at url: URL
    ) -> (width: Int, height: Int, orientation: Int?)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        let orientation = props[kCGImagePropertyOrientation] as? Int
        return (width, height, orientation)
    }

    private static func create(
        from analysisCase: AnalysisCase,
        validatedSource: SourceImageRevision,
        appVersion: String,
        appBuild: String,
        originalDisplayEvidenceCrop: CGRect? = nil,
        folderMapAnnotations: [AnalysisMapAnnotation] = [],
        id: UUID = UUID(),
        now: Date = Date()
    ) throws -> AnalysisReportSnapshot {
        do {
            try analysisCase.validateForPersistence()
        } catch {
            throw AnalysisReportSnapshotError.invalidCase
        }
        guard analysisCase.source.relationship(to: validatedSource) == .exactRevision else {
            throw AnalysisReportSnapshotError.sourceRevisionChanged
        }

        let orderedRuns = analysisCase.analyzerRuns.sorted {
            if $0.analyzerID != $1.analyzerID { return $0.analyzerID < $1.analyzerID }
            return $0.analyzerVersion < $1.analyzerVersion
        }
        let findings = orderedRuns
            .flatMap { $0.output?.findings ?? [] }
            .filter(\.includeInReport)
            .sorted {
                if $0.category.rawValue != $1.category.rawValue {
                    return $0.category.rawValue < $1.category.rawValue
                }
                if $0.analyzerID != $1.analyzerID { return $0.analyzerID < $1.analyzerID }
                return $0.id < $1.id
            }
        let sourceFacts = orderedRuns.lazy.compactMap { $0.output?.sourceFacts }.first
        let rawMetadata = orderedRuns
            .flatMap { $0.output?.rawMetadata ?? [] }
            .sorted {
                if $0.origin.rawValue != $1.origin.rawValue {
                    return $0.origin.rawValue < $1.origin.rawValue
                }
                if $0.namespace != $1.namespace { return $0.namespace < $1.namespace }
                if $0.key != $1.key { return $0.key < $1.key }
                if $0.id != $1.id { return $0.id < $1.id }
                return $0.value < $1.value
            }
        let resolvedTimestampEvidence = AnalysisTimelineResolver.sorted(
            (sourceFacts.map {
                AnalysisTimelineResolver.sourceEvidence(
                    from: $0,
                    rawMetadata: rawMetadata,
                    now: now
                )
            } ?? []) + analysisCase.timestampEvidence
        )

        let solarEvidence: AnalysisReportSolarEvidence?
        do {
            solarEvidence = try AnalysisReportSolarEvidence.capture(
                from: analysisCase.mapState,
                timestampEvidence: resolvedTimestampEvidence
            )
        } catch let error as AnalysisReportSnapshotError {
            throw error
        } catch {
            throw AnalysisReportSnapshotError.solarCalculationFailed(error.localizedDescription)
        }

        let cropSource: SourceImageRevision
        if validatedSource.pixelWidth != nil, validatedSource.pixelHeight != nil {
            cropSource = validatedSource
        } else if let width = sourceFacts?.pixelWidth,
                  let height = sourceFacts?.pixelHeight,
                  width > 0, height > 0 {
            cropSource = SourceImageRevision(
                canonicalURL: validatedSource.canonicalURL,
                fileResourceIdentifier: validatedSource.fileResourceIdentifier,
                filenameAtCreation: validatedSource.filenameAtCreation,
                byteCount: validatedSource.byteCount,
                contentModificationDate: validatedSource.contentModificationDate,
                pixelWidth: width,
                pixelHeight: height,
                exifOrientation: validatedSource.exifOrientation ?? sourceFacts?.orientation,
                sha256: validatedSource.sha256,
                hashCompletedAt: validatedSource.hashCompletedAt
            )
        } else {
            cropSource = validatedSource
        }

        return AnalysisReportSnapshot(
            schemaVersion: currentSchemaVersion,
            id: id,
            createdAt: now,
            appVersion: appVersion,
            appBuild: appBuild,
            caseID: analysisCase.id,
            caseTitle: analysisCase.title,
            caseUpdatedAt: analysisCase.updatedAt,
            source: validatedSource,
            representation: analysisCase.displayPreference,
            analyzerRuns: orderedRuns.map(AnalysisReportAnalyzerRun.init),
            sourceFacts: sourceFacts,
            rawMetadata: rawMetadata,
            includedFindings: findings,
            evidenceCrop: originalDisplayEvidenceCrop.flatMap {
                AnalysisReportEvidenceCrop(
                    originalDisplayNormalizedRect: $0,
                    source: cropSource
                )
            },
            annotationCrops: analysisCase.annotations.enumerated().compactMap { index, annotation in
                guard annotation.isVisible,
                      let normalizedRect = annotation.regionNormalizedRect,
                      let crop = AnalysisReportEvidenceCrop(
                          originalDisplayNormalizedRect: normalizedRect,
                          source: cropSource
                      ) else {
                    return nil
                }
                let trimmedNote = annotation.note?.trimmingCharacters(in: .whitespacesAndNewlines)
                return AnalysisReportAnnotationCrop(
                    annotationID: annotation.id,
                    annotationKind: annotation.kind,
                    title: annotation.reportTitle(layerIndex: index),
                    note: trimmedNote?.isEmpty == false ? trimmedNote : nil,
                    crop: crop
                )
            },
            // Annotation order is user-authored layer order and must not be normalized away.
            photoAnnotations: analysisCase.annotations,
            timestampEvidence: resolvedTimestampEvidence,
            observations: analysisCase.observations.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            },
            mapEvidence: AnalysisReportMapEvidence(
                state: analysisCase.mapState,
                folderMapAnnotations: folderMapAnnotations,
                solarEvidence: solarEvidence,
                capturedAt: now
            )
        )
    }
}
