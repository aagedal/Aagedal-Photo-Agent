import SwiftUI

nonisolated enum EditFilmstripLayout {
    static let thumbnailHeight: CGFloat = 72
    static let defaultWidth: CGFloat = 94
    static let minimumWidth: CGFloat = 40
    static let maximumWidth: CGFloat = 160

    static func tileWidth(for thumbnailSize: CGSize?) -> CGFloat {
        guard let size = thumbnailSize,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return defaultWidth
        }
        let ideal = thumbnailHeight * (size.width / size.height)
        return min(max(ideal.rounded(), minimumWidth), maximumWidth)
    }
}

struct EditFilmstripItemView: View {
    let image: ImageFile
    let thumbnailService: ThumbnailService
    let isSelected: Bool

    @State private var thumbnail: NSImage?
    @State private var thumbnailURL: URL?
    @State private var thumbnailWasEdited: Bool
    @State private var thumbnailOrientation: Int?

    init(image: ImageFile, thumbnailService: ThumbnailService, isSelected: Bool) {
        self.image = image
        self.thumbnailService = thumbnailService
        self.isSelected = isSelected
        let preferOriginal = image.cameraRawSettings?.isEmpty ?? true
        let seeded = thumbnailService.thumbnail(for: image.url, preferOriginal: preferOriginal)
        _thumbnail = State(initialValue: seeded)
        _thumbnailURL = State(initialValue: seeded != nil ? image.url : nil)
        _thumbnailWasEdited = State(
            initialValue: seeded != nil && !preferOriginal && thumbnailService.hasEditedThumbnail(for: image.url)
        )
        _thumbnailOrientation = State(initialValue: seeded != nil ? image.exifOrientation : nil)
    }

    /// Re-render when the image, its orientation, or its Develop settings change, like the browser grid.
    private struct ThumbnailRequest: Equatable {
        let url: URL
        let settings: CameraRawSettings?
        let exifOrientation: Int
    }

    private var tileWidth: CGFloat {
        EditFilmstripLayout.tileWidth(for: thumbnail?.size)
    }

    var body: some View {
        let width = tileWidth
        let height = EditFilmstripLayout.thumbnailHeight
        VStack(spacing: 4) {
            ZStack {
                Color(nsColor: .controlBackgroundColor)

                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: width, height: height)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(width: width, height: height)
            // Anchor badges to the aspect-fitted tile bounds so vertical and horizontal
            // thumbnails keep equal spacing and never crop badges off.
            .overlay(alignment: .topTrailing) {
                if image.hasDevelopEdits || image.hasCropEdits
                    || image.cameraRawSettings?.hdrEditMode == 1
                    || image.hasPendingMetadataChanges {
                    VStack(alignment: .trailing, spacing: 2) {
                        if image.hasDevelopEdits || image.hasPendingMetadataChanges {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(2.5)
                                .background(.orange, in: Circle())
                        }
                        if image.hasCropEdits {
                            Image(systemName: "crop")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(2.5)
                                .background(.green, in: Circle())
                        }
                        if image.cameraRawSettings?.hdrEditMode == 1 {
                            Image(systemName: "sun.max.fill")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(2.5)
                                .background(.purple, in: Circle())
                        }
                    }
                    .padding(4)
                }
            }
            .overlay(alignment: .topLeading) {
                if image.hasPendingMetadataChanges {
                    Circle()
                        .fill(.yellow)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 0.5))
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                // Rating at a glance without spending permanent vertical space beneath the
                // compact filmstrip thumbnail. Unrated images remain visually clean.
                if image.starRating != .none {
                    Text(image.starRating.displayString)
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(.yellow)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.62), in: Capsule())
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )

            Text(image.filename)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: width)
                .help(image.filename)
        }
        .task(id: ThumbnailRequest(
            url: image.url,
            settings: image.cameraRawSettings,
            exifOrientation: image.exifOrientation
        )) {
            let url = image.url
            let orientation = image.exifOrientation
            guard let settings = image.cameraRawSettings, !settings.isEmpty else {
                if thumbnailURL == url,
                   thumbnail != nil,
                   !thumbnailWasEdited,
                   thumbnailOrientation == orientation {
                    return
                }
                if let cached = thumbnailService.thumbnail(for: url, preferOriginal: true) {
                    thumbnail = cached
                    thumbnailURL = url
                    thumbnailWasEdited = false
                    thumbnailOrientation = orientation
                    return
                }
                let original = await thumbnailService.loadThumbnail(for: url)
                guard !Task.isCancelled else { return }
                thumbnail = original
                thumbnailURL = url
                thumbnailWasEdited = false
                thumbnailOrientation = original != nil ? orientation : nil
                return
            }
            // Show the cached or original thumbnail first only when nothing for this image is on
            // screen yet; a settings change keeps the previous render until the edited one replaces it.
            if thumbnailURL != url || thumbnail == nil {
                if let cached = thumbnailService.thumbnail(for: url, preferOriginal: false) {
                    thumbnail = cached
                    thumbnailURL = url
                    thumbnailWasEdited = thumbnailService.hasEditedThumbnail(for: url)
                    thumbnailOrientation = orientation
                } else {
                    let original = await thumbnailService.loadThumbnail(for: url)
                    guard !Task.isCancelled else { return }
                    thumbnail = original
                    thumbnailURL = url
                    thumbnailWasEdited = false
                    thumbnailOrientation = original != nil ? orientation : nil
                }
            }
            let edited = await thumbnailService.renderEditedThumbnail(
                for: url, settings: settings, exifOrientation: orientation
            )
            guard !Task.isCancelled, let edited else { return }
            thumbnail = edited
            thumbnailURL = url
            thumbnailWasEdited = true
            thumbnailOrientation = orientation
        }
    }
}

/// The Develop workspace's commands for filmstrip items. A reference the workspace refreshes on
/// each evaluation, so `EditFilmstripView` holds no closures: SwiftUI then sees its inputs as
/// unchanged and skips re-evaluating the whole strip when only the preview or a slider changed.
@MainActor
final class EditFilmstripActions {
    var select: (URL, NSEvent.ModifierFlags) -> Void = { _, _ in }
    var copySettings: (ImageFile) -> Void = { _ in }
    var pasteSettings: (URL) -> Void = { _ in }
    var compare: (ImageFile) -> Void = { _ in }
    var applySettingsToSelection: (ImageFile) -> Void = { _ in }
}

/// The Develop filmstrip. Its own view so the folder-wide `ForEach` depends only on what the
/// strip shows (visible photos, selection, copied settings) and isn't rebuilt with every
/// re-evaluation of the Develop workspace, such as each slider step.
struct EditFilmstripView: View {
    let browserViewModel: BrowserViewModel
    let workspaceInput: DevelopWorkspaceInputCoordinator
    let actions: EditFilmstripActions
    let selectedImageURL: URL?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack(spacing: 8) {
                    ForEach(browserViewModel.visibleImages) { image in
                        let isSelected = browserViewModel.selectedImageIDs.contains(image.url)
                        EditFilmstripItemView(
                            image: image,
                            thumbnailService: browserViewModel.thumbnailService,
                            isSelected: isSelected
                        )
                        .id(image.url)
                        .onTapGesture {
                            actions.select(image.url, NSEvent.modifierFlags)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(image.url.lastPathComponent)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction {
                            actions.select(image.url, [])
                        }
                        .onHover { hovering in
                            if hovering {
                                if workspaceInput.hoveredFilmstripURL != image.url {
                                    workspaceInput.hoveredFilmstripURL = image.url
                                }
                            } else if workspaceInput.hoveredFilmstripURL == image.url {
                                workspaceInput.hoveredFilmstripURL = nil
                            }
                        }
                        .contextMenu {
                            Button("Copy Settings", systemImage: "doc.on.doc") {
                                actions.copySettings(image)
                            }

                            Button("Paste Settings", systemImage: "doc.on.clipboard") {
                                actions.pasteSettings(image.url)
                            }
                            .disabled(browserViewModel.copiedCameraRawSettings == nil)

                            if image.url != selectedImageURL {
                                Divider()
                                Button("Compare with Current Image", systemImage: "rectangle.split.2x1") {
                                    actions.compare(image)
                                }

                                Button("Copy Settings to Current Selection", systemImage: "paintbrush") {
                                    actions.applySettingsToSelection(image)
                                }
                                .disabled(browserViewModel.selectedImageIDs.isEmpty)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onChange(of: workspaceInput.filmstripKeyboardScrollTarget) { _, target in
                guard let target else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    // No anchor means SwiftUI moves only as far as necessary to reveal the item.
                    proxy.scrollTo(target)
                }
            }
            .onAppear {
                // Defer until the lazy stack has completed its first layout. Otherwise a
                // selection far into the folder can be highlighted while remaining outside
                // the filmstrip's initial visible range.
                DispatchQueue.main.async {
                    guard let target = selectedImageURL else { return }
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .frame(height: 120)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
