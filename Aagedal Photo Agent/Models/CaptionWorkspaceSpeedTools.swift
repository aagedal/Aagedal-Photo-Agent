import CoreGraphics
import Foundation

nonisolated struct CaptionConfirmedPerson: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    /// Vision-normalized, in the display-oriented (sidecar-first) frame of the full photo.
    /// The number's box when `isLocatedByNumber`.
    let normalizedFaceRect: CGRect
    /// Placed by a jersey number that has no face attached (a player seen from behind).
    var isLocatedByNumber = false
}

/// Produces a spatial order from named identity groups and confirmed jersey numbers with usable,
/// normalized geometry. Unnamed clusters, unconfirmed matches and malformed rectangles are
/// intentionally absent: the caption UI must never imply certainty that was not persisted.
///
/// A number sits on the body, so its box places the player when their face has no name. A person
/// already placed by a named face is not added again.
///
/// Stored face rects are in the file-tag frame; `orientation` maps them into the displayed
/// (sidecar-first) frame *before* ordering, so "left to right" means left to right as the
/// user sees the photo, and the returned `normalizedFaceRect`s are display-oriented.
nonisolated enum CaptionConfirmedPersonOrdering {
    static func people(
        for imageURL: URL,
        in faceData: FolderFaceData?,
        orientation: FaceDisplayOrientation
    ) -> [CaptionConfirmedPerson] {
        guard let faceData else { return [] }
        let namesByGroup = Dictionary(uniqueKeysWithValues: faceData.groups.compactMap { group in
            let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? nil : (group.id, name)
        })
        let target = imageURL.standardizedFileURL

        let named: [CaptionConfirmedPerson] = faceData.faces.compactMap { face in
            guard face.imageURL.standardizedFileURL == target,
                  let groupID = face.groupID,
                  let name = namesByGroup[groupID],
                  isUsableNormalizedGeometry(face.faceRect) else { return nil }
            return CaptionConfirmedPerson(
                id: face.id,
                name: name,
                normalizedFaceRect: orientation.displayRect(forFileRect: face.faceRect)
            )
        }
        let numbered = numberedPeople(
            on: target, in: faceData, orientation: orientation,
            excluding: Set(named.map { InlineMentionService.canonicalKey($0.name) }))

        return (named + numbered).sorted { lhs, rhs in
            if lhs.normalizedFaceRect.midX != rhs.normalizedFaceRect.midX {
                return lhs.normalizedFaceRect.midX < rhs.normalizedFaceRect.midX
            }
            if lhs.normalizedFaceRect.midY != rhs.normalizedFaceRect.midY {
                return lhs.normalizedFaceRect.midY > rhs.normalizedFaceRect.midY
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func numberedPeople(
        on target: URL,
        in faceData: FolderFaceData,
        orientation: FaceDisplayOrientation,
        excluding namedKeys: Set<String>
    ) -> [CaptionConfirmedPerson] {
        let confirmed = (faceData.numberDetections ?? []).filter {
            $0.effectiveClaimState == .confirmed && $0.imageURL.standardizedFileURL == target
        }
        guard !confirmed.isEmpty else { return [] }
        let excludedGroups = Set(faceData.groups.filter(\.isExcludedFromPersonShown).map(\.id))
        let facesByID = Dictionary(
            faceData.faces.lazy.filter { $0.imageURL.standardizedFileURL == target }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        var seen = namedKeys
        // The clearest reading places a player whose number was found twice (front and shorts).
        return confirmed.sorted { $0.numberConfidence > $1.numberConfidence }.compactMap { detection in
            let name = detection.resolvedPlayerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return nil }
            let face = detection.associatedFaceID.flatMap { facesByID[$0] }
            if let groupID = face?.groupID, excludedGroups.contains(groupID) { return nil }
            let faceRect = face.map(\.faceRect).flatMap { isUsableNormalizedGeometry($0) ? $0 : nil }
            // A number box may be padded slightly past the photo's edge.
            let rect = faceRect ?? detection.boundingBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard isUsableNormalizedGeometry(rect),
                  seen.insert(InlineMentionService.canonicalKey(name)).inserted else { return nil }
            return CaptionConfirmedPerson(
                id: detection.id,
                name: name,
                normalizedFaceRect: orientation.displayRect(forFileRect: rect),
                isLocatedByNumber: faceRect == nil
            )
        }
    }

    private static func isUsableNormalizedGeometry(_ rect: CGRect) -> Bool {
        let values = [rect.minX, rect.minY, rect.width, rect.height, rect.maxX, rect.maxY]
        return values.allSatisfy(\.isFinite)
            && rect.width > 0
            && rect.height > 0
            && rect.minX >= 0
            && rect.minY >= 0
            && rect.maxX <= 1
            && rect.maxY <= 1
    }
}

/// The words around a list of names in a caption. They follow the caption language unless the
/// photographer wrote their own in Settings.
nonisolated struct CaptionNameListStyle: Equatable, Sendable {
    let directionPhrase: String
    let conjunction: String

    init(
        language: DescriptionAssistantLanguage,
        customDirectionPhrase: String? = nil,
        customConjunction: String? = nil
    ) {
        func custom(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let phrase: String = switch language {
        case .bokmal: "Fra venstre:"
        case .nynorsk: "Frå venstre:"
        case .english: "From left:"
        }
        directionPhrase = custom(customDirectionPhrase) ?? phrase
        conjunction = custom(customConjunction) ?? (language == .english ? "and" : "og")
    }

    static func current(language: DescriptionAssistantLanguage = .captionDefault()) -> Self {
        Self(
            language: language,
            customDirectionPhrase: AppDefaults.store.string(forKey: UserDefaultsKeys.captionDirectionPhrase),
            customConjunction: AppDefaults.store.string(forKey: UserDefaultsKeys.captionNameConjunction)
        )
    }
}

/// Deterministic formatting for confirmed left-to-right people used by inline `@lr` / `@all`
/// mentions and quick-insert actions in Caption Workspace and the Metadata inspector.
nonisolated enum CaptionConfirmedPersonFormatter {
    /// Returns unique names in first-seen left-to-right order (case- and diacritic-preserving
    /// display names, deduplicated by canonical key).
    static func uniqueLeftToRightNames(from people: [CaptionConfirmedPerson]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for person in people {
            let trimmed = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = InlineMentionService.canonicalKey(trimmed)
            if seen.insert(key).inserted {
                names.append(trimmed)
            }
        }
        return names
    }

    /// `"A, B og C"` / `"A, B and C"`, or `nil` without names.
    static func joined(_ names: [String], style: CaptionNameListStyle) -> String? {
        guard let last = names.last else { return nil }
        guard names.count > 1 else { return last }
        return names.dropLast().joined(separator: ", ") + " \(style.conjunction) " + last
    }

    /// Formats confirmed people as natural prose (`"A, B og C"` / `"A, B and C"`), optionally
    /// after the direction phrase (`"Fra venstre:"`) when two or more distinct people are
    /// listed. Returns `nil` when `people` has no usable names.
    static func format(
        people: [CaptionConfirmedPerson],
        style: CaptionNameListStyle = .current(),
        includeDirectionPrefix: Bool
    ) -> String? {
        let names = uniqueLeftToRightNames(from: people)
        guard let joined = joined(names, style: style) else { return nil }
        guard includeDirectionPrefix, names.count >= 2 else { return joined }
        return "\(style.directionPhrase) \(joined)"
    }
}

nonisolated struct CaptionWorkspaceFieldLayout: Equatable, Sendable {
    let priority: [MetadataFieldID]
    let secondary: [MetadataFieldID]

    static func make(
        configuration: DeadlineCaptionFieldConfiguration?,
        groupsSecondaryFields: Bool = true
    ) -> Self {
        let configuredOrder = configuration?.orderedFieldIDs ?? MetadataFieldID.editorFields
        let visible = Set(configuration?.visibleFieldIDs ?? MetadataFieldID.editorFields)
        let orderedVisible = unique(configuredOrder.filter(visible.contains))
        let missingVisible = MetadataFieldID.editorFields.filter {
            visible.contains($0) && !orderedVisible.contains($0)
        }
        let completeOrder = orderedVisible + missingVisible
        guard groupsSecondaryFields else {
            return Self(priority: completeOrder, secondary: [])
        }
        let priorityCandidates: Set<MetadataFieldID> = [
            .headline, .description, .personShown, .keywords, .event,
            .city, .sublocation, .provinceState, .country,
            .creator, .credit, .copyright,
        ]
        return Self(
            priority: completeOrder.filter(priorityCandidates.contains),
            secondary: completeOrder.filter { !priorityCandidates.contains($0) }
        )
    }

    private static func unique(_ fields: [MetadataFieldID]) -> [MetadataFieldID] {
        var seen = Set<MetadataFieldID>()
        return fields.filter { seen.insert($0).inserted }
    }
}

nonisolated enum CaptionWorkspaceValidationSummary {
    static func issues(
        for field: MetadataFieldID,
        in report: MetadataValidationReport
    ) -> [MetadataValidationIssue] {
        report.issues.filter { $0.field == field }
    }

    static func maximumCharacterCount(
        for field: MetadataFieldID,
        profile: MetadataValidationProfile
    ) -> Int? {
        profile.rules.compactMap { rule in
            if case let .maximumLength(ruleField, count) = rule.requirement,
               ruleField == field,
               count >= 0 {
                return count
            }
            return nil
        }.min()
    }

    static func characterCount(
        for field: MetadataFieldID,
        metadata: IPTCMetadata
    ) -> Int {
        field.textValue(in: metadata)?.count ?? 0
    }
}

/// The small, always-visible validation summary shown above Caption's collapsible field list.
/// Selection deliberately reuses the shared report's blocker ordering before falling back to the
/// first remaining issue, matching the workspace's existing Fix Next behavior.
nonisolated struct CaptionWorkspaceChecklistSummary: Equatable, Sendable {
    let readiness: CaptionReadiness
    let blockerCount: Int
    let warningCount: Int
    let informationCount: Int
    let nextIssue: MetadataValidationIssue?

    static func make(
        report: MetadataValidationReport,
        actionableFields: Set<MetadataFieldID>? = nil
    ) -> Self {
        let actionableIssues = actionableFields.map { fields in
            report.issues.filter { fields.contains($0.field) }
        } ?? report.issues
        return Self(
            readiness: CaptionReadinessResolver.readiness(for: report),
            blockerCount: report.blockerCount,
            warningCount: report.warningCount,
            informationCount: report.informationCount,
            nextIssue: actionableIssues.first { $0.severity == .blocker }
                ?? actionableIssues.first
        )
    }
}

nonisolated enum CaptionPreviewGeometry {
    static func fittedImageRect(imageSize: CGSize, containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else { return .zero }
        let scale = min(
            containerSize.width / imageSize.width,
            containerSize.height / imageSize.height
        )
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (containerSize.width - size.width) / 2,
            y: (containerSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Maps a face rect (Vision-normalized, bottom-left origin, in the full display-oriented
    /// image) into the frame of a preview rendered with `crop`, replicating the crop + straighten
    /// geometry `CameraRawApproximation.applyCrop` bakes into the pixels (the same math as the
    /// full-screen face overlay). A straightened face becomes the bounding box of its rotated
    /// corners. Returns nil when the face's centre falls outside the crop.
    static func croppedVisionRect(
        _ rect: CGRect,
        crop: CameraRawCrop?,
        displayOrientation: Int,
        renderedSize: CGSize
    ) -> CGRect? {
        guard let crop, crop.isEffectiveCrop,
              renderedSize.width > 0, renderedSize.height > 0 else { return rect }
        let dc = crop.transformedForDisplay(orientation: displayOrientation)
        let left = min(dc.left ?? 0, dc.right ?? 1)
        let right = max(dc.left ?? 0, dc.right ?? 1)
        let top = min(dc.top ?? 0, dc.bottom ?? 1)
        let bottom = max(dc.top ?? 0, dc.bottom ?? 1)
        let fracW = right - left
        let fracH = bottom - top
        guard fracW > 0.0001, fracH > 0.0001 else { return rect }

        // The renderer outputs fracW·Wf × fracH·Hf pixels, so the full-image size follows
        // from the rendered (cropped) size; only the aspect ratio matters.
        let cropW = renderedSize.width
        let cropH = renderedSize.height
        let wf = cropW / fracW
        let hf = cropH / fracH
        let cx = wf / 2, cy = hf / 2
        let theta = (dc.angle ?? 0) * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        let cropCenterX = (left * wf) + cropW / 2
        let cropCenterY = ((1 - bottom) * hf) + cropH / 2
        let rcx = cropCenterX - cx, rcy = cropCenterY - cy
        let cropOriginX = cx + rcx * cosT - rcy * sinT - cropW / 2
        let cropOriginY = cy + rcx * sinT + rcy * cosT - cropH / 2

        let corners = [
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.minX, y: rect.minY),
        ].map { p -> CGPoint in
            let dx = p.x * wf - cx, dy = p.y * hf - cy
            let rx = cx + dx * cosT - dy * sinT
            let ry = cy + dx * sinT + dy * cosT
            return CGPoint(x: (rx - cropOriginX) / cropW, y: (ry - cropOriginY) / cropH)
        }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max() else { return nil }
        let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard unit.contains(CGPoint(x: bounds.midX, y: bounds.midY)) else { return nil }
        let clipped = bounds.intersection(unit)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        return clipped
    }

    static func displayRect(forVisionRect rect: CGRect, in imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.minX + rect.minX * imageRect.width,
            y: imageRect.minY + (1 - rect.maxY) * imageRect.height,
            width: rect.width * imageRect.width,
            height: rect.height * imageRect.height
        )
    }
}

nonisolated enum CaptionWriteAndNextGate {
    static func shouldAdvance(
        pendingURL: URL?,
        currentURL: URL?,
        writeSucceeded: Bool,
        hasPendingChanges: Bool,
        hasUnpersistedEditorChanges: Bool
    ) -> Bool {
        guard writeSucceeded, !hasPendingChanges, !hasUnpersistedEditorChanges,
              let pendingURL,
              let currentURL else { return false }
        return pendingURL.standardizedFileURL == currentURL.standardizedFileURL
    }
}

nonisolated enum CaptionActionFocus: String, CaseIterable, Sendable {
    case previous
    case saveAndNext
    case writeAndNext
    case applyTemplate
    case copyPrevious
    case fixNext
    case more
    case close
}

nonisolated enum CaptionKeyboardSurface: Hashable, Sendable {
    case priorityField(MetadataFieldID)
    case action(CaptionActionFocus)
}

nonisolated struct CaptionKeyboardOrder: Equatable, Sendable {
    let surfaces: [CaptionKeyboardSurface]

    init(priorityFields: [MetadataFieldID]) {
        surfaces = priorityFields.map(CaptionKeyboardSurface.priorityField)
            + CaptionActionFocus.allCases.map(CaptionKeyboardSurface.action)
    }

    func adjacent(
        to current: CaptionKeyboardSurface?,
        reverse: Bool
    ) -> CaptionKeyboardSurface? {
        guard !surfaces.isEmpty else { return nil }
        guard let current, let index = surfaces.firstIndex(of: current) else {
            return reverse ? surfaces.last : surfaces.first
        }
        let offset = reverse ? -1 : 1
        let target = (index + offset + surfaces.count) % surfaces.count
        return surfaces[target]
    }
}
