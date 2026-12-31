import Foundation

// MARK: - Known People Mode

nonisolated enum KnownPeopleMode: String, CaseIterable, Codable, Sendable {
    case off = "off"
    case onDemand = "onDemand"
    case alwaysOn = "alwaysOn"

    var displayName: String {
        switch self {
        case .off: return String(localized: "Off")
        case .onDemand: return String(localized: "On Demand")
        case .alwaysOn: return String(localized: "Always On")
        }
    }

    var description: String {
        switch self {
        case .off:
            return String(localized: "Known people recognition is disabled")
        case .onDemand:
            return String(localized: "Manually check against known people database")
        case .alwaysOn:
            return String(localized: "Automatically match known people during scans")
        }
    }
}

// MARK: - Known Person

/// A known person in the face recognition database.
///
/// **Important Architecture Note:**
/// The Known People database stores ONLY face-only feature prints (Vision VNFeaturePrintObservation).
/// This ensures consistent cross-context matching regardless of what the person is wearing.
/// Even when Face+Clothing mode is used during scanning, only the face feature is stored here.
/// Clothing features are used only for within-folder clustering, not for Known People matching.
nonisolated struct KnownPerson: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var role: String?
    var notes: String?
    var embeddings: [PersonEmbedding]
    var representativeThumbnailID: UUID?
    var createdAt: Date
    var updatedAt: Date
    /// Where this person was found in Person Names last time (name + categories). Optional so
    /// records from older versions decode; see `PersonNamesLinkResolver`.
    var personNamesLink: PersonNamesLinkNote?
    /// Faces the user said are **not** this person ("Not Thale", "No" to "Is this Ola?"). They
    /// veto matches that look more like a rejected face than like the gallery, which is what
    /// keeps look-alikes (teammates with the same hair and kit) from being named as this person.
    /// Nil when there are none, so records stay readable by older versions.
    var negativeExamples: [KnownPersonNegativeExample]?

    init(
        id: UUID = UUID(),
        name: String,
        role: String? = nil,
        notes: String? = nil,
        embeddings: [PersonEmbedding] = [],
        representativeThumbnailID: UUID? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        personNamesLink: PersonNamesLinkNote? = nil,
        negativeExamples: [KnownPersonNegativeExample]? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.notes = notes
        self.embeddings = embeddings
        self.representativeThumbnailID = representativeThumbnailID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.personNamesLink = personNamesLink
        self.negativeExamples = negativeExamples
    }

    /// Display subtitle combining role and notes
    var subtitle: String? {
        let parts = [role, notes].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }
}

// MARK: - Person Embedding

/// Durable identity of the model space that produced one embedding sample.
///
/// A missing value is intentionally "unknown", including records imported from the
/// legacy Known People ZIP format. FEM2 shape and the store-wide migration stamp do
/// not prove that an imported sample came from this model and preprocessing pipeline.
nonisolated struct FaceEmbeddingProvenance: Codable, Equatable, Sendable {
    let embeddingSpaceVersion: Int
    let componentID: String
    let modelID: String
    let preprocessingRevision: String
    let vectorEncoding: String
    let dimension: Int
    let l2Normalized: Bool

    static let current = FaceEmbeddingProvenance(
        embeddingSpaceVersion: FaceRecognitionDefaults.embeddingVersion,
        componentID: "auraface-r100-coreml",
        modelID: CoreMLFaceEmbedder.modelVersion,
        preprocessingRevision: "photo-agent-eyes112-rgb-v3",
        vectorEncoding: "fem2-float32-le",
        dimension: FaceEmbeddingInterchangeCodec.dimension,
        l2Normalized: true
    )

    var isCurrentInterchangeCompatible: Bool { self == .current }
}

/// A face embedding sample stored for a known person.
///
/// **Important:** `featurePrintData` always contains a face-only Vision feature print,
/// regardless of what recognition mode was active when the face was captured.
/// This ensures the Known People database works consistently across different contexts
/// (e.g., the same person wearing different clothes in different photos).
nonisolated struct PersonEmbedding: Codable, Identifiable, Sendable {
    let id: UUID

    /// The face-only Vision VNFeaturePrintObservation data.
    /// Always face-only, never includes clothing features.
    let featurePrintData: Data

    let sourceDescription: String?
    let addedAt: Date

    /// The recognition mode that was active when this face was captured.
    /// This is metadata only - the stored `featurePrintData` is always face-only regardless.
    let recognitionMode: FaceRecognitionMode?

    /// Model/preprocessing identity captured when Photo Agent created this sample.
    /// Nil is an honest legacy/foreign state and must block trusted v2 interchange.
    let provenance: FaceEmbeddingProvenance?

    init(
        id: UUID = UUID(),
        featurePrintData: Data,
        sourceDescription: String? = nil,
        addedAt: Date = Date(),
        recognitionMode: FaceRecognitionMode? = nil,
        provenance: FaceEmbeddingProvenance? = nil
    ) {
        self.id = id
        self.featurePrintData = featurePrintData
        self.sourceDescription = sourceDescription
        self.addedAt = addedAt
        self.recognitionMode = recognitionMode
        self.provenance = provenance
    }

    init(detectedFace: DetectedFace, addedAt: Date = Date()) {
        self.init(
            featurePrintData: detectedFace.featurePrintData,
            sourceDescription: detectedFace.imageURL.lastPathComponent,
            addedAt: addedAt,
            recognitionMode: detectedFace.embeddingMode,
            provenance: detectedFace.embeddingProvenance
        )
    }
}

// MARK: - Negative Example

/// A face the user said is not a known person. Unlike gallery samples, its small JPEG crop is
/// stored inline: the store's file layout (and the iCloud/package snapshots built from it)
/// only allows thumbnails that belong to gallery samples.
nonisolated struct KnownPersonNegativeExample: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    /// The face's embedding, in the same encoding as `PersonEmbedding.featurePrintData`.
    let featurePrintData: Data
    /// An ~80 px JPEG of the face, for showing it in Known People.
    let thumbnailData: Data?
    let sourceDescription: String?
    let addedAt: Date
    let provenance: FaceEmbeddingProvenance?

    init(
        id: UUID = UUID(),
        featurePrintData: Data,
        thumbnailData: Data? = nil,
        sourceDescription: String? = nil,
        addedAt: Date = Date(),
        provenance: FaceEmbeddingProvenance? = nil
    ) {
        self.id = id
        self.featurePrintData = featurePrintData
        self.thumbnailData = thumbnailData
        self.sourceDescription = sourceDescription
        self.addedAt = addedAt
        self.provenance = provenance
    }

    /// Unions several lists (iCloud conflict copies, merged people): first occurrence by id
    /// wins, duplicates by embedding bytes are dropped, faces that are also in the person's
    /// gallery are dropped (a gallery sample is the stronger statement), and only the newest
    /// `limit` are kept.
    static func merged(
        _ lists: [[KnownPersonNegativeExample]],
        excludingGalleryData gallery: Set<Data> = [],
        limit: Int = FaceRecognitionDefaults.knownPeopleMaxNegativeExamples
    ) -> [KnownPersonNegativeExample] {
        var seenIDs = Set<UUID>()
        var seenData = gallery
        var result: [KnownPersonNegativeExample] = []
        for example in lists.joined() where seenIDs.insert(example.id).inserted {
            guard seenData.insert(example.featurePrintData).inserted else { continue }
            result.append(example)
        }
        guard result.count > limit else { return result }
        return Array(result.sorted { ($0.addedAt, $0.id.uuidString) > ($1.addedAt, $1.id.uuidString) }.prefix(limit))
    }
}

// MARK: - Known People Database

nonisolated struct KnownPeopleDatabase: Codable, Sendable {
    var people: [KnownPerson]
    var lastModified: Date

    init(people: [KnownPerson] = [], lastModified: Date = Date()) {
        self.people = people
        self.lastModified = lastModified
    }
}

// MARK: - Tombstone

/// Marker left behind when a person is deleted, stored alongside the per-person
/// files as `people/<uuid>.deleted`. It lets a delete propagate through iCloud:
/// a peer that still holds the person's `<uuid>.json` would otherwise re-sync it
/// and resurrect the person. While the tombstone is present (within the GC
/// window) the matching person file is suppressed and cleaned up on load.
nonisolated struct KnownPersonTombstone: Codable, Sendable {
    let id: UUID
    let deletedAt: Date

    init(id: UUID, deletedAt: Date = Date()) {
        self.id = id
        self.deletedAt = deletedAt
    }
}

// MARK: - Export Manifest

nonisolated struct KnownPeopleManifest: Codable, Sendable {
    let version: String
    let macOSVersion: String
    let createdAt: Date
    let exportedBy: String?
    let peopleCount: Int
    let embeddingCount: Int

    init(
        version: String = "1.0",
        macOSVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        createdAt: Date = Date(),
        exportedBy: String? = nil,
        peopleCount: Int,
        embeddingCount: Int
    ) {
        self.version = version
        self.macOSVersion = macOSVersion
        self.createdAt = createdAt
        self.exportedBy = exportedBy
        self.peopleCount = peopleCount
        self.embeddingCount = embeddingCount
    }
}

// MARK: - Match Result

nonisolated struct KnownPersonMatch: Sendable {
    let person: KnownPerson
    let confidence: Float
    let matchedEmbeddingID: UUID
}
