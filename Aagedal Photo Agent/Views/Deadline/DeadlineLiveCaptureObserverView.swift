import Foundation
import SwiftUI

/// Isolates Deadline preflight snapshot observation from `ContentView.body` so `ContentView`
/// does not observe selection/template/profile/export state or run `JSONEncoder` hashing when
/// Deadline mode is inactive.
struct DeadlineLiveCaptureObserverView: View {
    let browserViewModel: BrowserViewModel
    let metadataViewModel: MetadataViewModel
    let deadlineProfileLibrary: DeadlineProfileLibraryModel
    let deadlineRenameRecipeLibrary: BatchRenameRecipeLibraryModel
    let templateViewModel: TemplateViewModel
    let ftpViewModel: FTPViewModel
    let deadlineLiveSnapshot: DeadlinePreflightLiveSnapshotModel
    let advancedExportConfiguration: AdvancedExportConfiguration

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: liveCaptureRevision) {
                guard let request = makeLiveCaptureRequest() else {
                    await deadlineLiveSnapshot.clear()
                    return
                }
                await deadlineLiveSnapshot.refresh(request)
            }
    }

    private var liveCaptureRevision: DeadlineLiveCaptureRevision? {
        guard deadlineProfileLibrary.selectedProfile != nil else { return nil }
        let selectedURLs = browserViewModel.selectedImageIDs
        let images = browserViewModel.imageOnlySortedImages.filter {
            selectedURLs.contains($0.url)
        }
        return DeadlineLiveCaptureRevision(
            selectionSource: selectionSourceRevision(images),
            metadata: metadataRevision(images),
            profile: encodableRevision(deadlineProfileLibrary.selectedProfile),
            renameResources: encodableRevision(deadlineRenameRecipeLibrary.presets),
            templateResources: encodableRevision(
                templateViewModel.templates.map { $0.id.uuidString.lowercased() }.sorted()
            ),
            exportConfiguration: encodableRevision(
                DeadlineExportSnapshot(advancedExportConfiguration)
            ),
            developSettings: encodableRevision(images.map {
                browserViewModel.currentCameraRawSettings(for: $0.url)
            }),
            connectionInventory: hashRevision(
                ftpViewModel.connections.map { $0.id.uuidString.lowercased() }.sorted()
                    .joined(separator: "\n").utf8
            ),
            requiredLists: KeywordListsStore.shared.version,
            renameDirectory: browserViewModel.currentFolderURL?.standardizedFileURL.path,
            validationPreferences: deadlineLiveSnapshot.validationPreferences
        )
    }

    private func makeLiveCaptureRequest() -> DeadlinePreflightLiveCaptureRequest? {
        guard let deadlineProfile = deadlineProfileLibrary.selectedProfile else { return nil }
        let selectedURLs = browserViewModel.selectedImageIDs
        let images = browserViewModel.imageOnlySortedImages.filter {
            selectedURLs.contains($0.url)
        }
        let items = images.map { image in
            var resolvedMetadata = image.metadata ?? IPTCMetadata()
            resolvedMetadata.cameraRaw = browserViewModel.currentCameraRawSettings(for: image.url)
            return DeadlineLiveSourceItem(
                sourceURL: image.url,
                metadata: resolvedMetadata,
                sidecarState: image.hasPendingMetadataChanges ? .pending : .clean,
                renameContext: BatchRenameContext(originalFilename: image.url.lastPathComponent),
                byteCount: image.fileSize > 0 ? image.fileSize : nil,
                isICloudDownloadPending: image.isICloudDownloadPending,
                isSupportedFormat: image.isImageFile,
                isHDR: image.isNativeHDR,
                hasC2PA: image.hasC2PA,
                exifOrientation: image.exifOrientation
            )
        }
        let templateIdentifiers = Set(templateViewModel.templates.flatMap { template in
            [template.id.uuidString, template.id.uuidString.lowercased()]
        })
        let validationProfiles = [
            MetadataValidationProfile.currentRequirements(
                levels: MetadataRequirements.load(from: AppDefaults.store),
                minimumLengths: MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
            ),
            MetadataValidationProfile.iptcIIMCompatibility,
        ]
        let inventory = DeadlineLiveResourceInventory(
            validationProfiles: validationProfiles,
            metadataTemplateIdentifiers: templateIdentifiers,
            renamePresets: deadlineRenameRecipeLibrary.presets,
            exportConfigurations: [
                DeadlineLiveExportConfiguration(
                    identifier: DeadlineLiveResourceIdentifier.currentExportConfiguration,
                    snapshot: DeadlineExportSnapshot(advancedExportConfiguration)
                ),
            ]
        )
        let connectionIdentifiers = Set(ftpViewModel.connections.flatMap {
            [$0.id.uuidString, $0.id.uuidString.lowercased()]
        })
        return DeadlinePreflightLiveCaptureRequest(
            profile: deadlineProfile,
            items: items,
            inventory: inventory,
            requiredListCandidates: [
                DeadlineLiveRequiredListCandidate(
                    identifier: DeadlineLiveResourceIdentifier.approvedKeywords
                ),
            ],
            renameDirectoryURL: browserViewModel.currentFolderURL,
            stagingRootURL: nil,
            useDefaultApplicationStagingRoot: true,
            estimatedRequiredBytes: nil,
            connectionIdentifiers: connectionIdentifiers,
            selectionSourceRevision: selectionSourceRevision(images),
            metadataRevision: metadataRevision(images),
            profileRevision: encodableRevision(deadlineProfile),
            developSnapshots: images.map { image in
                guard let settings = browserViewModel.currentCameraRawSettings(for: image.url) else {
                    return nil
                }
                return DevelopVersionSnapshot(settings: settings)
            }
        )
    }

    private func selectionSourceRevision(_ images: [ImageFile]) -> UInt64 {
        let description = images.map {
            [
                $0.url.standardizedFileURL.path,
                String($0.fileSize),
                String($0.dateModified.timeIntervalSinceReferenceDate.bitPattern),
                String($0.isICloudDownloadPending),
                String($0.isNativeHDR),
                String($0.hasC2PA),
            ].joined(separator: "|")
        }.joined(separator: "\n")
        return hashRevision(description.utf8)
    }

    private func metadataRevision(_ images: [ImageFile]) -> UInt64 {
        let metadata = images.map { $0.metadata ?? IPTCMetadata() }
        var revision = encodableRevision(metadata)
        revision ^= UInt64(metadataViewModel.metadataLoadGeneration)
        for image in images where image.hasPendingMetadataChanges {
            revision &*= 1_099_511_628_211
            revision ^= hashRevision(image.url.standardizedFileURL.path.utf8)
        }
        return revision
    }

    private func encodableRevision<Value: Encodable>(_ value: Value) -> UInt64 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).map(hashRevision) ?? 0
    }

    private func hashRevision<Bytes: Sequence>(_ bytes: Bytes) -> UInt64 where Bytes.Element == UInt8 {
        bytes.reduce(14_695_981_039_346_656_037) { partial, byte in
            (partial ^ UInt64(byte)) &* 1_099_511_628_211
        }
    }
}
