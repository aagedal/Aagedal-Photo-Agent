import AppKit
import CoreImage
import Combine
import os
import SwiftUI
import UniformTypeIdentifiers

nonisolated private let editLog = Logger(
    subsystem: "com.aagedal.photo-agent", category: "EditWorkspace"
)

private struct DevelopVersionDialogsModifier: ViewModifier {
    @Bindable var dialogs: DevelopVersionDialogsCoordinator
    let promotionMessage: String
    let performNameAction: () -> Void
    let deleteVersion: (UUID) -> Void
    let promoteVersion: (UUID) -> Void

    private var nameActionPresented: Binding<Bool> {
        Binding(
            get: { dialogs.isNameActionPresented },
            set: { dialogs.isNameActionPresented = $0 }
        )
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { dialogs.isDeletePresented },
            set: { dialogs.isDeletePresented = $0 }
        )
    }

    private var promotionPresented: Binding<Bool> {
        Binding(
            get: { dialogs.isPromotionPresented },
            set: { dialogs.isPromotionPresented = $0 }
        )
    }

    func body(content: Content) -> some View {
        content
            .alert(
                dialogs.nameAction?.title ?? String(localized: "Develop Version"),
                isPresented: nameActionPresented
            ) {
                TextField("Version name", text: $dialogs.nameDraft)
                Button(dialogs.nameAction?.actionLabel ?? String(localized: "Save")) {
                    performNameAction()
                }
                .disabled(dialogs.nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete this named version?",
                isPresented: deletePresented,
                titleVisibility: .visible
            ) {
                Button("Delete Version", role: .destructive) {
                    guard let id = dialogs.consumeDelete() else { return }
                    deleteVersion(id)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The version will be removed. The main edit isn't changed.")
            }
            .confirmationDialog(
                "Make this version the main edit?",
                isPresented: promotionPresented,
                titleVisibility: .visible
            ) {
                Button("Make Main Edit") {
                    guard let id = dialogs.consumePromotion() else { return }
                    promoteVersion(id)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(promotionMessage)
            }
    }
}

/// Shared semantics for the Global and per-mask anonymizer switches. Keeping the default here
/// prevents the two control panels from drifting apart while leaving imported strengths intact.
nonisolated enum AnonymizerToggleBehavior {
    static func isEnabled(_ settings: AnonymizerSettings?) -> Bool {
        settings?.isEmpty == false
    }

    /// Turning on creates a Redact anonymizer at the plugin's defaults with a fresh seed.
    static func setEnabled(_ enabled: Bool, settings: inout AnonymizerSettings?) {
        guard enabled else {
            settings = nil
            return
        }
        if settings?.isEmpty != false {
            settings = .redactDefaults()
        }
    }
}

/// Reads and writes one anonymizer inside the develop settings — the Global layer's or a
/// mask's — so the Redact controls are shared by both panels.
struct AnonymizerSettingsAccess {
    let get: (CameraRawSettings?) -> AnonymizerSettings?
    let set: (inout CameraRawSettings, AnonymizerSettings?) -> Void

    static let global = AnonymizerSettingsAccess(
        get: { $0?.anonymizer },
        set: { $0.anonymizer = $1 }
    )

    static func mask(_ index: Int) -> AnonymizerSettingsAccess {
        AnonymizerSettingsAccess(
            get: { settings in
                guard let masks = settings?.localAdjustments, index < masks.count else { return nil }
                return masks[index].anonymizer
            },
            set: { settings, value in
                guard let masks = settings.localAdjustments, index < masks.count else { return }
                settings.localAdjustments?[index].anonymizer = value
            }
        )
    }

    /// Applies `change` to the resolved Redact parameters of an enabled anonymizer.
    func updateParameters(in settings: inout CameraRawSettings, _ change: (inout RedactParameters) -> Void) {
        guard var anonymizer = get(settings), !anonymizer.isEmpty else { return }
        anonymizer.updateParameters(change)
        set(&settings, anonymizer)
    }
}

/// Resets only adjustments owned by the Global node. Image framing, local masks, watermarks,
/// layer order, HDR display mode, and per-image preservation metadata deliberately survive.
nonisolated enum GlobalLayerResetBehavior {
    static func reset(_ settings: inout CameraRawSettings, isRaw: Bool) {
        settings.whiteBalance = isRaw ? "As Shot" : nil
        settings.temperature = nil
        settings.tint = nil
        settings.incrementalTemperature = nil
        settings.incrementalTint = nil
        settings.exposure2012 = nil
        settings.contrast2012 = nil
        settings.highlights2012 = nil
        settings.shadows2012 = nil
        settings.whites2012 = nil
        settings.blacks2012 = nil
        settings.saturation = nil
        settings.vibrance = nil
        settings.globalDensity = nil
        settings.sharpness = nil
        settings.clarity2012 = nil
        settings.dehaze = nil
        settings.highlightReconstruction = nil
        settings.hdrMaxValue = nil
        settings.sdrBrightness = nil
        settings.sdrContrast = nil
        settings.sdrClarity = nil
        settings.sdrHighlights = nil
        settings.sdrShadows = nil
        settings.sdrWhites = nil
        settings.sdrBlend = nil
        settings.toneCurve = nil
        settings.hslAdjustments = nil
        settings.anonymizer = nil
        settings.filmEmulation = nil
    }
}

/// "Reset develop adjustments (keep crop)": everything "Reset All Edits" clears except framing.
/// The Global node is reset with the shared Global semantics, and every local layer (masks,
/// watermarks, preserved ACR masks) goes with it. HDR output mode is display state rather than
/// an adjustment and survives, like the Global reset.
nonisolated enum DevelopAdjustmentsResetBehavior {
    static func reset(_ settings: inout CameraRawSettings, isRaw: Bool) {
        GlobalLayerResetBehavior.reset(&settings, isRaw: isRaw)
        settings.localAdjustments = nil
        settings.watermarkLayers = nil
        settings.unparsedMaskCorrections = nil
        settings.layerOrder = nil
    }

    /// True when `reset` would change something. "As Shot" and an absent white balance are
    /// the same default, so a RAW whose only difference is that marker counts as already reset.
    static func hasResettableAdjustments(_ settings: CameraRawSettings?, isRaw: Bool) -> Bool {
        guard var current = settings else { return false }
        var reset = current
        Self.reset(&reset, isRaw: isRaw)
        if current.whiteBalance == "As Shot" { current.whiteBalance = nil }
        if reset.whiteBalance == "As Shot" { reset.whiteBalance = nil }
        return reset != current
    }
}

/// The edit-buffer normalization every Develop mutation shares: recompute `hasSettings` and
/// decide whether the Camera Raw container stays alive.
nonisolated enum DevelopSettingsMutation {
    static func applying(
        _ update: (inout CameraRawSettings) -> Void,
        to settings: CameraRawSettings?
    ) -> CameraRawSettings? {
        var cameraRaw = settings ?? CameraRawSettings()
        update(&cameraRaw)
        cameraRaw.hasSettings = hasEdits(cameraRaw) ? true : nil
        // Keep the settings alive while the crop tool is active (crop.hasCrop) even if
        // the crop is still a full-frame no-op — the overlay reads `crop.hasCrop` — but
        // an identity crop must NOT set hasSettings above, or it lights the edit badge.
        // HDR mode is display state rather than an adjustment, so it deliberately does not
        // contribute to `hasSettings`. It must still keep the Camera Raw container alive:
        // otherwise resetting the last adjustment (for example by double-clicking an exposure
        // slider) drops `hdrEditMode` with the container and silently switches the image to SDR.
        // Preserve both explicit values: `0` also prevents native/RAW auto-enable from turning
        // HDR back on after the user has deliberately disabled it.
        let shouldKeepSettings = hasEdits(cameraRaw)
            || cameraRaw.crop?.hasCrop == true
            || cameraRaw.hdrEditMode != nil
        return shouldKeepSettings ? cameraRaw : nil
    }

    static func hasEdits(_ cameraRaw: CameraRawSettings) -> Bool {
        (cameraRaw.whiteBalance != nil && cameraRaw.whiteBalance != "As Shot")
            || cameraRaw.temperature != nil
            || cameraRaw.tint != nil
            || cameraRaw.incrementalTemperature != nil
            || cameraRaw.incrementalTint != nil
            || cameraRaw.exposure2012 != nil
            || cameraRaw.contrast2012 != nil
            || cameraRaw.highlights2012 != nil
            || cameraRaw.shadows2012 != nil
            || cameraRaw.whites2012 != nil
            || cameraRaw.blacks2012 != nil
            || cameraRaw.saturation != nil
            || cameraRaw.vibrance != nil
            || cameraRaw.globalDensity != nil
            || cameraRaw.sharpness != nil
            || cameraRaw.clarity2012 != nil
            || cameraRaw.dehaze != nil
            || cameraRaw.highlightReconstruction != nil
            || cameraRaw.rawDecodeProfile != nil
            || cameraRaw.toneCurve != nil
            || (cameraRaw.crop?.isEffectiveCrop == true)
            || !(cameraRaw.localAdjustments?.isEmpty ?? true)
            || !(cameraRaw.watermarkLayers?.isEmpty ?? true)
            || !(cameraRaw.hslAdjustments?.isEmpty ?? true)
            || (cameraRaw.anonymizer?.isEmpty == false)
            || (cameraRaw.filmEmulation?.isEmpty == false)
            // Unknown ACR corrections are image-bound and must survive a
            // template application even when the template resets every edit
            // this app can model.
            || !(cameraRaw.unparsedMaskCorrections?.isEmpty ?? true)
    }
}

/// A Develop navigation requested while a version transition was flushing.
private enum PendingDevelopNavigation {
    case select(URL, modifiers: NSEvent.ModifierFlags)
    case adjacent(forward: Bool)
    case comparisonFocus(ImageFile)
    case exit
}

/// Crop handles need breathing room around the image while the crop tool is open. Once the
/// crop is confirmed, the result should use the entire preview pane like any other image.
nonisolated enum EditCropPreviewFraming {
    /// Leaves room for both the crop handles and the bottom crop toolbar.
    static let cropToolHandlePadding: CGFloat = 64

    static func handlePadding(isCropToolActive: Bool) -> CGFloat {
        isCropToolActive ? cropToolHandlePadding : 0
    }
}

struct EditWorkspaceView: View {
    @Environment(\.openSettingsDestination) private var openSettingsDestination
    @Environment(AppCommandRouter.self) private var commandRouter
    @Bindable var metadataViewModel: MetadataViewModel
    @Bindable var browserViewModel: BrowserViewModel
    let settingsViewModel: SettingsViewModel
    let scopeViewModel: ScopeViewModel
    let cleanFeedController: CleanFeedController
    /// Reusable live Metal preview coordinator owned by the window so Browser ↔ Develop
    /// transitions keep the compiled pipelines, warmed CIContexts, and speculative cache.
    let metalSession: DevelopMetalPreviewSessionCoordinator
    /// A ContentView-level overlay (template palettes) sits above the workspace and owns
    /// keyboard input while shown; the workspace key monitor must not act on the photo behind.
    var isOverlayPresented: Bool = false
    let onExit: () -> Void
    var onPendingStatusChanged: (() -> Void)?

    /// Owns slider-interaction lifecycle, commit intent, and throttled CPU-scope publication.
    /// Pixel rendering, notifications, and durable writes remain injected at this view boundary.
    @State private var interactiveRender = DevelopInteractiveRenderCoordinator()
    /// Owns deterministic preview dispatch and gamut policy. Concrete pixel work and publication
    /// remain injected into their existing lifecycle coordinators below.
    private let renderPolicy = DevelopRenderPolicyCoordinator()
    @State private var previewRender = DevelopPreviewRenderCoordinator()
    /// Owns the Develop workspace's Clean Feed mirror, crop-freeze policy, and publication.
    @State private var cleanFeedPublication = DevelopCleanFeedPublicationCoordinator()
    @State private var developComparison = DevelopComparisonRenderCoordinator()
    @State private var developVersionSession = DevelopVersionSessionCoordinator()
    @State private var developVersionDialogs = DevelopVersionDialogsCoordinator()
    /// Owns source URL/orientation, loading progress, and the tasks for preview decode/render,
    /// adjacent-RAW precaching, and lazy full-resolution zoom upgrades. One image-session boundary
    /// prevents previous-image work from publishing stale pixels or retaining decode graphs.
    @State private var previewSession = DevelopPreviewSessionCoordinator()
    /// Owns the single-export task, durable-result publication, cancellation, and warning/error
    /// presentation for this workspace lifetime. Render policy remains injected below.
    @State private var exportSession = DevelopExportSessionCoordinator()
    /// Owns crop-tool presentation, image-scoped pointer state, preview zoom, aspect selection,
    /// and the value-mutation seam used before the view commits XMP or a named Develop version.
    @State private var cropSession = DevelopCropSessionCoordinator()
    /// Owns local AppKit monitor registration and transient hover/Space-hand navigation state.
    /// Event interpretation remains at the view boundary.
    @State private var workspaceInput = DevelopWorkspaceInputCoordinator()
    @State private var filmstripActions = EditFilmstripActions()
    @State private var aiMaskModels = AIMaskModelManager.shared
    /// Remembers whether the mask inspector's Luminance Range section is expanded.
    @AppStorage(UserDefaultsKeys.luminanceRangeExpanded, store: AppDefaults.store) private var luminanceRangeExpanded = true
    @State private var keyboardWindow = DevelopKeyboardWindowReference()
    /// Owns workspace-wide named-version flush registration and replaceable transient notices.
    @State private var workspaceSession = DevelopWorkspaceSessionCoordinator()
    /// Owns press-and-hold before/Develop/current-layer comparisons and projects them onto
    /// render-only settings copies so transient keyboard state never mutates editable metadata.
    @State private var transientPreview = DevelopTransientPreviewCoordinator()
    /// Owns sticky render-only section eye toggles for this workspace lifetime. Unlike held-key
    /// comparisons, these deliberately survive image navigation.
    @State private var sectionMutes = DevelopSectionMuteCoordinator()
    /// Owns image-scoped undo plus the workspace-wide inventory of edited previews that must be
    /// refreshed on exit. Durable XMP/version writes remain at this view boundary.
    @State private var persistenceSession = DevelopPersistenceSessionCoordinator()
    @State private var primaryEditorOwnerID = UUID()
    @State private var primaryTransitionRequestID = UUID()
    @State private var primaryRecoveryReloadPending = false
    @State private var primaryTransitionNotice: String?
    @State private var isRetryingPrimaryDevelop = false
    /// The selected photo's backup of an earlier failed save that is no longer queued (see
    /// `MetadataViewModel.restorablePrimaryDevelopBackup`), re-checked as each load completes.
    @State private var restorableDevelopBackup: URL?
    /// The backup records a different photo than the one now at its path (set with the above).
    @State private var restorableDevelopBackupRecordsAnotherPhoto = false
    /// Photo whose metadata load last completed; a load for a different photo starts a fresh
    /// Develop undo history so no entry can restore another photo's (or a placeholder) state.
    @State private var undoHistoryImageURL: URL?
    /// The settings Develop itself last published for `undoHistoryImageURL`. A same-photo load
    /// that replaces them from outside ends the history (see `DevelopUndoHistoryPolicy`).
    @State private var undoHistorySettings: CameraRawSettings?
    /// Last seen `MetadataViewModel.developSettingsReplacementGeneration` (Reset All Edits).
    @State private var undoHistoryReplacementGeneration = 0
    /// RAW whose Phase 2 decode failed (format unsupported by this macOS): Develop is editing
    /// its embedded preview. Keyed by URL so it can't leak to another photo.
    @State private var unsupportedRAWPreviewURL: URL?
    /// Latest navigation requested while a version transition was still flushing. Coalesced:
    /// only the most recent request is applied once the transition ends.
    @State private var pendingDevelopNavigation: PendingDevelopNavigation?
    @State private var watermarkStore = WatermarkStore.shared
    /// Native pixel size of the last image whose 100% zoom was computed (header read cache).
    @State private var nativePixelSizeCache: (url: URL, size: CGSize?)?
    /// SHA-256 watermark diagnostics for the version selector, reused across body evaluations.
    @State private var versionDiagnosticsMemo = DevelopVersionDiagnosticsMemo()
    /// Last visible index navigated to in Develop so adjacent precache prioritizes the user's
    /// actual travel direction (`next` when stepping forward, `prev` when stepping backward).
    @State private var lastNavigatedVisibleIndex: Int?
    /// Tracks the active screen-resolution RAW texture so it can be parked back into
    /// `speculativeTextureCacheState` on navigation (making back-navigation instant).
    @State private var lastScreenResRAWSource: (
        url: URL,
        orientation: Int,
        maxPixelSize: CGFloat,
        neutralTemperature: Float,
        neutralTint: Float,
        decodeProfile: RAWDecodeProfile
    )?
    /// The effective RAW decode profile used to decode (or currently decoding) the active RAW
    /// source texture. Compared against `effectiveCurrentRAWDecodeProfile` so per-image overrides,
    /// undo/redo, lazy sidecar loads, and global Settings changes reload the source in place.
    @State private var activeRAWDecodeProfileForSource: RAWDecodeProfile?
    /// Owns image-scoped layer selection plus rename/reorder/delete policy. The coordinator
    /// returns persistence intent; this view remains the XMP/named-version write boundary.
    @State private var layerSession = DevelopLayerSessionCoordinator()
    /// Owns transient mask/watermark handle and slider geometry for the current image.
    @State private var layerGeometryInteraction = DevelopLayerGeometryInteractionCoordinator()
    @State private var isEditPanGestureActive = false
    /// Shown when "Add Watermark" is tapped but the Watermark library (Settings ▸ Watermarks)
    /// has no PNGs imported yet.
    @State private var showWatermarkLibraryEmptyAlert = false
    /// Pending confirmation before permanently removing a Develop save-failure backup.
    @State private var pendingBackupToDelete: (backup: URL, imageURL: URL)?
    /// Owns image-scoped LUT importer presentation, security-scope lifetime, async request
    /// cancellation, error publication, and the parsed persistence intent returned to this view.
    @State private var colorLUTImport = DevelopColorLUTImportCoordinator()
    /// Owns the paired live/committed zoom and pan values used by scroll, magnify, keyboard,
    /// and drag input. Preview geometry and Metal publication remain at this view boundary.
    @State private var previewNavigation = DevelopPreviewNavigationCoordinator()
    @State private var previewPaneFrame: CGRect = .zero
    @State private var isHoveringHDR = false
    /// Owns image-scoped as-shot neutral data and the white-balance eyedropper lifecycle.
    /// Sampling and Metal publication remain at this view boundary.
    @State private var whiteBalanceSession = DevelopWhiteBalanceSessionCoordinator()
    @State private var isRunningAutoDraft = false
    @State private var autoDraftUseFaceDetection = true
    @State private var autoDraftRequestID: UUID?
    @State private var autoDraftTask: Task<Void, Never>?

    // Image-scoped brush and matte-hover gesture state. Brush preferences survive navigation;
    // active pointer interactions do not.
    @State private var maskInteraction = DevelopMaskInteractionCoordinator()
    // AI subject/object selection owns one click over the preview. No layer is added until Vision
    // returns a real foreground instance, so cancelling or clicking the letterbox leaves no junk.
    @State private var aiMaskSelection = AIMaskSelectionCoordinator()
    @State private var layerStripScrollPosition = ScrollPosition(edge: .leading)
    @State private var layerStripScrollMetrics = LayerStripScrollMetrics()
    /// Multi-image Global-layer editing state: live anchor copy shown in the inspector/Metal
    /// preview plus the incremental field-level patch accumulated during the current gesture.
    @State private var multiSelectAnchorSettings: CameraRawSettings?
    @State private var pendingMultiSelectPatch = DevelopMultiSelectGlobalPatch()
    @State private var pendingMultiSelectActionName: String?
    @State private var multiSelectAnchorLoadTask: Task<Void, Never>?
    @State private var watermarkLoadTask: Task<Void, Never>?
    @State private var multiSelectPersistenceTask: Task<Void, Never>?
    @State private var multiSelectPersistenceGeneration: UInt64 = 0
    @State private var wasMultiImageDevelopEdit = false
    /// Suppresses `closeDevelopComparison()` during an in-comparison pane focus switch so
    /// clicking another photo inside Compare keeps Compare open while retargeting the inspector.
    @State private var isSwitchingComparisonFocus = false
    /// True while `sourceCIImage` / `metalPipeline.sourceTexture` only holds a Phase-1 embedded
    /// RAW preview or browser thumbnail placeholder; suppresses publishing that temporary
    /// non-RAW look into Develop Comparison so switching panes never shifts rendering mode.
    @State private var isPreviewSourcePlaceholder = false
    @FocusState private var isWorkspaceFocused: Bool
    @ObservedObject private var scaling = ImageScalingController.shared

    private static let previewBackground = Color(red: 0.15, green: 0.15, blue: 0.15)

    // RAW: absolute Kelvin slider. The 2000 K floor matches CITemperatureAndTint's neutral
    // limit — it silently returns an identity (no-op) transform below 2000 K. Adobe Camera RAW
    // goes down to 1500 K; we can't represent that, so colder imported values are clamped at
    // render time and flagged via hasUnrepresentableWhiteBalance.
    // Non-RAW: relative WB slider; the coordinator owns its representable range.
    private var previewWorkingMaxPixelSize: CGFloat {
        let screenSize = NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080)
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let maxScreenPixel = max(screenSize.width, screenSize.height) * screenScale
        return min(max(maxScreenPixel, 1600), 3200)
    }

    private var selectedImage: ImageFile? {
        if let anchor = browserViewModel.lastClickedImageURL,
           browserViewModel.selectedImageIDs.contains(anchor),
           let anchored = browserViewModel.image(at: anchor) {
            return anchored
        }
        if let selected = browserViewModel.selectedImages.first {
            return selected
        }
        return browserViewModel.visibleImages.first
    }

    private var selectedImageURL: URL? {
        selectedImage?.url
    }

    // Transitional read aliases keep render call sites compact while `metalSession` remains the
    // sole owner of both live Metal preview objects.
    private var metalPipeline: MetalLivePreviewPipeline? {
        metalSession.pipeline
    }

    private var metalCoordinator: MetalPreviewView.Coordinator {
        metalSession.viewCoordinator
    }

    // Transitional aliases keep the layer UI compact while `DevelopLayerSessionCoordinator`
    // remains the sole owner of selection and strip interaction state.
    private var selectedLayer: LayerRef {
        get { layerSession.selectedLayer }
        nonmutating set { layerSession.selectedLayer = newValue }
    }

    private var draggingLayer: LayerRef? {
        get { layerSession.draggingLayer }
        nonmutating set { layerSession.draggingLayer = newValue }
    }

    private var dropTargetLayer: LayerRef? {
        get { layerSession.dropTargetLayer }
        nonmutating set { layerSession.dropTargetLayer = newValue }
    }

    private var hoveredLayer: LayerRef? {
        get { layerSession.hoveredLayer }
        nonmutating set { layerSession.hoveredLayer = newValue }
    }

    private var hoveredAddLayerKind: LayerKind? {
        get { layerSession.hoveredAddLayerKind }
        nonmutating set { layerSession.hoveredAddLayerKind = newValue }
    }

    private var showsMaskOutlines: Bool {
        get { layerSession.showsMaskOutlines }
        nonmutating set { layerSession.showsMaskOutlines = newValue }
    }

    private var layerRenamePresented: Binding<Bool> {
        Binding(
            get: { layerSession.isShowingRename },
            set: { if !$0 { layerSession.cancelRename() } }
        )
    }

    private var layerNameDraftBinding: Binding<String> {
        Binding(
            get: { layerSession.nameDraft },
            set: { layerSession.nameDraft = $0 }
        )
    }

    // Transitional aliases keep the decode/render implementation compact while
    // `DevelopPreviewSessionCoordinator` remains the sole owner of image-scoped progress,
    // source identity, and cancellable preview work.
    private var isLoadingPreview: Bool {
        get { previewSession.isLoadingPreview }
        nonmutating set { previewSession.isLoadingPreview = newValue }
    }

    private var isDecodingFullResolution: Bool {
        get { previewSession.isDecodingFullResolution }
        nonmutating set { previewSession.isDecodingFullResolution = newValue }
    }

    private var isEditFullResLoaded: Bool {
        get { previewSession.isEditFullResLoaded }
        nonmutating set { previewSession.isEditFullResLoaded = newValue }
    }

    private var sourceImage: NSImage? { previewSession.sourceImage }

    private var sourceCIImage: CIImage? { previewSession.sourceCIImage }

    private var previewTask: Task<Void, Never>? {
        get { previewSession.sourceLoadTask }
        nonmutating set { previewSession.replaceSourceLoadTask(with: newValue) }
    }

    private var adjacentRAWPrecacheTask: Task<Void, Never>? {
        get { previewSession.adjacentPrecacheTask }
        nonmutating set { previewSession.replaceAdjacentPrecacheTask(with: newValue) }
    }

    private var editFullResTask: Task<Void, Never>? {
        get { previewSession.fullResolutionUpgradeTask }
        nonmutating set { previewSession.replaceFullResolutionUpgradeTask(with: newValue) }
    }

    private var canEditSingleImage: Bool {
        metadataViewModel.selectedCount == 1 && !metadataViewModel.isBatchEdit
    }

    private var editableSelectedImages: [ImageFile] {
        browserViewModel.selectedImages.filter { SupportedImageFormats.isViewableImage(url: $0.url) }
    }

    private var isMultiImageDevelopEdit: Bool {
        editableSelectedImages.count > 1 && selectedImage != nil
    }

    private var canEditGlobalLayer: Bool {
        canEditSingleImage || isMultiImageDevelopEdit
    }

    /// Global-layer settings bound by the inspector controls: the anchor photo's live buffer
    /// during multi-select, or `metadataViewModel.editingMetadata.cameraRaw` for a single photo.
    private var activeCameraRaw: CameraRawSettings? {
        isMultiImageDevelopEdit
            ? multiSelectAnchorSettings
            : metadataViewModel.editingMetadata.cameraRaw
    }

    private var multiSelectSelectionKey: String {
        guard isMultiImageDevelopEdit else { return "" }
        let anchorPath = selectedImageURL?.path ?? ""
        let paths = editableSelectedImages.map(\.url.path).sorted().joined(separator: "\n")
        return "\(anchorPath)|\(paths)"
    }

    /// The edit buffer belongs to the selected photo only once its metadata load has finished.
    /// Before that it is still the previous photo's (selection debounce) or an empty placeholder
    /// the load will overwrite, so Develop mutations are ignored and the inspector is disabled.
    private var isSelectedImageMetadataReady: Bool {
        !metadataViewModel.isLoading && metadataViewModel.selectedURLs.first == selectedImageURL
    }

    /// Single-image Develop mutations (shortcuts, menu commands) are accepted only when the
    /// selected photo's saved settings are loaded.
    private var canMutateSingleImageDevelop: Bool {
        canEditSingleImage && isSelectedImageMetadataReady
    }

    /// Settings the preview shows. While the edit buffer is not yet the selected photo's, the
    /// browser's already-loaded settings for that photo stand in, so navigation doesn't flash
    /// the unedited (or the previous photo's) rendering.
    private var displayedCameraRaw: CameraRawSettings? {
        if isMultiImageDevelopEdit {
            return multiSelectAnchorSettings ?? selectedImage?.cameraRawSettings
        }
        return isSelectedImageMetadataReady
            ? metadataViewModel.editingMetadata.cameraRaw
            : selectedImage?.cameraRawSettings
    }

    // Transitional aliases keep presentation and event interpretation compact while the
    // coordinator owns the complete input-session lifetime.
    private var isCursorOverPreview: Bool {
        get { workspaceInput.isCursorOverPreview }
        nonmutating set { workspaceInput.isCursorOverPreview = newValue }
    }

    private var hoveredFilmstripURL: URL? {
        get { workspaceInput.hoveredFilmstripURL }
        nonmutating set { workspaceInput.hoveredFilmstripURL = newValue }
    }

    private var isSpaceHandToolActive: Bool {
        get { workspaceInput.isSpaceHandToolActive }
        nonmutating set { workspaceInput.isSpaceHandToolActive = newValue }
    }
    @State private var isHoveringCropPreviewToolbar = false

    private var filmstripKeyboardScrollTarget: URL? {
        get { workspaceInput.filmstripKeyboardScrollTarget }
        nonmutating set { workspaceInput.filmstripKeyboardScrollTarget = newValue }
    }

    /// The SwiftUI fallback always receives the retained source. Interactive adjustments are
    /// published by the Metal pipeline; `previewRender` only materializes the CPU scope source.
    private var displayCIImage: CIImage? {
        sourceCIImage
    }

    /// Image dimensions for layout calculations (stable across edits since filters
    /// don't change image size — crop is handled by the overlay, not the filter chain).
    /// Prefers `metalPipeline?.sourceTextureSize` ahead of `sourceImage?.size` so a
    /// promoted precached RAW texture never borrows a cropped browser thumbnail's aspect ratio.
    private var currentImageSize: CGSize? {
        sourceCIImage?.extent.size ?? metalPipeline?.sourceTextureSize ?? sourceImage?.size
    }

    private var isHDREnabled: Bool {
        displayedCameraRaw?.hdrEditMode == 1
    }

    // Read aliases keep presentation code compact while the coordinator owns comparison mode,
    // render output, error state, cancellation, and stale-result rejection.
    private var developComparisonTarget: ImageFile? { developComparison.imageTarget }
    private var developVersionComparisonTarget: DevelopVersionComparisonTarget? {
        developComparison.versionTarget
    }
    private var developComparisonLiveSource: ComparisonRenderedSource? {
        developComparison.liveSource
    }
    private var developVersionComparisonRightSource: ComparisonRenderedSource? {
        developComparison.versionTargetSource
    }
    private var developComparisonError: String? { developComparison.errorMessage }

    // Transitional view aliases keep presentation code readable while the coordinator remains
    // the sole owner of named-version session state and asynchronous persistence.
    private var developVersionCatalog: DevelopVersionCatalog? {
        get { developVersionSession.catalog }
        nonmutating set { developVersionSession.catalog = newValue }
    }

    private var developVersionRevision: SourceImageRevision? {
        get { developVersionSession.revision }
        nonmutating set { developVersionSession.revision = newValue }
    }

    private var developVersionStorage: DevelopVersionCatalogStorage? {
        get { developVersionSession.storage }
        nonmutating set { developVersionSession.storage = newValue }
    }

    private var developVersionPersistenceState: DevelopVersionPersistenceState {
        get { developVersionSession.persistenceState }
        nonmutating set { developVersionSession.persistenceState = newValue }
    }

    private var developVersionNotice: String? {
        get { developVersionSession.notice }
        nonmutating set { developVersionSession.notice = newValue }
    }

    private var primaryDevelopSettings: CameraRawSettings? {
        get { developVersionSession.primarySettings }
        nonmutating set { developVersionSession.primarySettings = newValue }
    }

    private var isSelectingAIMask: Bool { aiMaskSelection.isSelecting }
    private var isGeneratingAIMask: Bool { aiMaskSelection.isGenerating }
    private var replacingAIMaskID: UUID? { aiMaskSelection.replacingMaskID }

    // Transitional read aliases keep the existing presentation code compact while the
    // coordinator is the sole owner of mask-interaction state.
    private var isBrushPainting: Bool { maskInteraction.isBrushPainting }
    private var brushRadius: Double { maskInteraction.brushRadius }
    private var brushHardness: Double { maskInteraction.brushHardness }
    private var brushFlow: Double { maskInteraction.brushFlow }
    private var brushErase: Bool { maskInteraction.brushErase }
    private var maskMattePreviewMaskID: UUID? { maskInteraction.mattePreviewMaskID }

    private var isDraggingMask: Bool {
        get { layerGeometryInteraction.isDraggingMask }
        nonmutating set { layerGeometryInteraction.isDraggingMask = newValue }
    }

    private var isDraggingWatermark: Bool {
        get { layerGeometryInteraction.isDraggingWatermark }
        nonmutating set { layerGeometryInteraction.isDraggingWatermark = newValue }
    }

    private var dragMaskGeometry: EllipseMaskGeometry? {
        get { layerGeometryInteraction.maskGeometry }
        nonmutating set { layerGeometryInteraction.updateMaskGeometry(newValue) }
    }

    private var dragLinearGradientGeometry: LinearGradientMaskGeometry? {
        get { layerGeometryInteraction.linearGradientGeometry }
        nonmutating set { layerGeometryInteraction.updateLinearGradientGeometry(newValue) }
    }

    private var dragWatermarkGeometry: WatermarkGeometry? {
        get { layerGeometryInteraction.watermarkGeometry }
        nonmutating set { layerGeometryInteraction.updateWatermarkGeometry(newValue) }
    }

    private var editZoomScale: CGFloat { previewNavigation.zoomScale }
    private var editOffset: CGSize { previewNavigation.offset }

    // Transitional aliases keep the existing layout and input paths readable while the crop
    // coordinator remains the sole owner of this state.
    private var cropZoomScale: CGFloat {
        get { cropSession.zoomScale }
        nonmutating set { cropSession.zoomScale = newValue }
    }

    private var lastCropZoomScale: CGFloat {
        get { cropSession.lastZoomScale }
        nonmutating set { cropSession.lastZoomScale = newValue }
    }

    private var cropAspectRatio: CropAspectRatio {
        get { cropSession.aspectRatio }
        nonmutating set { cropSession.aspectRatio = newValue }
    }

    private var showCropControls: Bool {
        get { cropSession.isToolActive }
        nonmutating set { cropSession.isToolActive = newValue }
    }

    private var lockedCropImageRect: CGRect? {
        get { cropSession.lockedImageRect }
        nonmutating set { cropSession.lockedImageRect = newValue }
    }

    private var dragCropAngle: Double? { cropSession.dragAngle }
    private var dragCropRegion: NormalizedCropRegion? { cropSession.dragRegion }

    private var isShowingBefore: Bool { transientPreview.isShowingBefore }
    private var isMutingDevelop: Bool { transientPreview.isMutingDevelop }
    private var isMutingGlobal: Bool { transientPreview.isMutingGlobal }

    private var aiMaskTarget: AIMaskTarget {
        get { aiMaskSelection.target }
        nonmutating set { aiMaskSelection.target = newValue }
    }

    private var aiMaskError: String? {
        get { aiMaskSelection.errorMessage }
        nonmutating set { aiMaskSelection.errorMessage = newValue }
    }

    private var colorLUTImporterPresented: Binding<Bool> {
        Binding(
            get: { colorLUTImport.isImporterPresented },
            set: { colorLUTImport.setImporterPresented($0) }
        )
    }

    private var activeNamedDevelopVersion: DevelopNamedVersion? {
        developVersionSession.activeVersion
    }

    private var activeDevelopVersionLabel: String {
        activeNamedDevelopVersion?.name ?? String(localized: "Main Edit")
    }

    private var developVersionStatusColor: Color {
        switch developVersionPersistenceState {
        case .failed:
            .red
        case .dirty:
            .orange
        case .clean, .saved:
            .green
        case .unavailable, .loading, .saving:
            .secondary
        }
    }

    private var isDevelopVersionTransitioning: Bool {
        developVersionSession.isTransitioning
    }

    /// The inspector accepts edits only for a decoded, loaded photo outside a version transition.
    /// Multi-selection shows its own message and is not gated on the single-photo load.
    private var isDevelopInspectorBusy: Bool {
        isDecodingFullResolution || isDevelopVersionTransitioning
            || (canEditSingleImage && !isSelectedImageMetadataReady)
    }

    private var isDevelopComparisonActive: Bool {
        developComparison.isActive
    }

    private var hasDevelopVersionComparisonTargets: Bool {
        guard let catalog = developVersionCatalog else { return false }
        if catalog.activeVersionID != nil { return true }
        return !catalog.versions.isEmpty
    }

    private var hdrToggleBinding: Binding<Bool> {
        Binding(
            get: { activeCameraRaw?.hdrEditMode == 1 },
            set: { newValue in
                // HDR output mode is a saved Develop setting: route it through the shared edit
                // path so it is undoable and reaches the sidecar (or active named version). The
                // commit publishes it to the ImageFile and drops the cached edited renders —
                // the RAW decode itself is HDR-state independent (always full EDR headroom).
                updateCameraRaw(actionName: String(localized: "HDR")) { cameraRaw in
                    cameraRaw.hdrEditMode = newValue ? 1 : 0
                }
                commitEditAdjustments()
            }
        )
    }

    private var isEditingEmbeddedRAWPreview: Bool {
        guard let url = selectedImageURL else { return false }
        return unsupportedRAWPreviewURL == url
    }

    private var isCropEnabled: Bool {
        metadataViewModel.editingMetadata.cameraRaw?.crop?.hasCrop ?? false
    }

    /// Whether "Reset develop adjustments (keep crop)" would change anything.
    private var hasDevelopAdjustments: Bool {
        DevelopAdjustmentsResetBehavior.hasResettableAdjustments(
            metadataViewModel.editingMetadata.cameraRaw,
            isRaw: isSelectedImageRaw
        )
    }

    private var selectedImageOrientation: Int {
        selectedImage?.exifOrientation ?? 1
    }

    /// One immutable projection snapshot for every mask/watermark interaction. The coordinator
    /// owns the transforms; this view supplies only current image and presentation facts.
    private var layerGeometryProjection: DevelopLayerGeometryProjection {
        DevelopLayerGeometryProjection(
            orientation: selectedImageOrientation,
            displayImageSize: currentImageSize ?? .zero,
            crop: displayCrop,
            straightenAngle: displayCropAngle,
            straightenPivot: straightenPivot,
            zoomScale: editZoomScale
        )
    }

    /// The display-UV point the preview's straighten rotation pivots on. Confirmed crops render
    /// through the Metal crop viewport, which rotates sampling around the viewport centre (crop
    /// centre shifted by pan); elsewhere the frame centre is kept.
    private var straightenPivot: CGPoint {
        guard isCropEnabled, !showCropControls, !isShowingBefore,
              let imageSize = metalImageSize ?? currentImageSize else { return CGPoint(x: 0.5, y: 0.5) }
        let viewport = editCropViewport(in: previewPaneFrame.size, imageSize: imageSize)
        return CGPoint(
            x: Double(viewport.origin.x) + Double(viewport.size.x) / 2,
            y: Double(viewport.origin.y) + Double(viewport.size.y) / 2
        )
    }

    /// Sensor (stored) → display geometry for the overlay. Two stacked
    /// transforms, applied in pipeline order: (1) EXIF orientation (the source
    /// texture is display-oriented), then (2) the crop STRAIGHTEN angle (the Metal
    /// crop viewport rotates sampling around the viewport/crop centre, while the
    /// overlay maps through the un-rotated viewport, so it bakes the same rotation
    /// about `straightenPivot`). The straighten step is the identity when no
    /// angled crop is active (`displayCropAngle` == 0).
    private func maskGeometryForDisplay(_ geometry: EllipseMaskGeometry) -> EllipseMaskGeometry {
        layerGeometryInteraction.maskForDisplay(
            geometry,
            projection: layerGeometryProjection
        )
    }

    /// Display → sensor geometry on store: exact inverse of
    /// `maskGeometryForDisplay`, undoing the straighten first, then EXIF.
    private func maskGeometryForSensor(_ geometry: EllipseMaskGeometry) -> EllipseMaskGeometry {
        layerGeometryInteraction.maskForSensor(
            geometry,
            projection: layerGeometryProjection
        )
    }

    private func linearGradientGeometryForDisplay(
        _ geometry: LinearGradientMaskGeometry
    ) -> LinearGradientMaskGeometry {
        layerGeometryInteraction.linearGradientForDisplay(
            geometry,
            projection: layerGeometryProjection
        )
    }

    private func linearGradientGeometryForSensor(
        _ geometry: LinearGradientMaskGeometry
    ) -> LinearGradientMaskGeometry {
        layerGeometryInteraction.linearGradientForSensor(
            geometry,
            projection: layerGeometryProjection
        )
    }

    /// Sensor (stored) → display geometry for the watermark overlay, mirroring
    /// `maskGeometryForDisplay` — same two-stage EXIF-then-straighten transform, just for
    /// the simpler point-only `WatermarkGeometry`.
    private func watermarkGeometryForDisplay(_ geometry: WatermarkGeometry, includeStraighten: Bool = true) -> WatermarkGeometry {
        layerGeometryInteraction.watermarkForDisplay(
            geometry,
            projection: layerGeometryProjection,
            includesStraighten: includeStraighten
        )
    }

    /// Display → sensor geometry on store: exact inverse of `watermarkGeometryForDisplay`.
    private func watermarkGeometryForSensor(_ geometry: WatermarkGeometry, includeStraighten: Bool = true) -> WatermarkGeometry {
        layerGeometryInteraction.watermarkForSensor(
            geometry,
            projection: layerGeometryProjection,
            includesStraighten: includeStraighten
        )
    }

    /// The library asset's decoded aspect ratio (width/height) for a watermark layer's
    /// position-handle overlay — falls back to 1 (square) if the asset went missing, matching
    /// the Metal pipeline's own missing-asset fallback (a degenerate but non-crashing handle).
    private func assetAspect(forWatermarkAssetID id: UUID) -> Double {
        WatermarkStore.shared.asset(byID: id)?.aspectRatio ?? 1
    }

    private var activeCrop: NormalizedCropRegion {
        guard let crop = displayedCameraRaw?.crop else { return .full }
        let displayCrop = crop.transformedForDisplay(orientation: selectedImageOrientation)
        return NormalizedCropRegion(
            top: displayCrop.top ?? 0,
            left: displayCrop.left ?? 0,
            bottom: displayCrop.bottom ?? 1,
            right: displayCrop.right ?? 1
        )
    }

    private var activeCropAngle: Double {
        displayedCameraRaw?.crop?.angle ?? 0
    }

    /// During rotation drag, prefer the local @State over the ViewModel
    /// to avoid @Observable cascade while providing real-time visual feedback.
    private var displayCropAngle: Double {
        dragCropAngle ?? activeCropAngle
    }

    private var displayCrop: NormalizedCropRegion {
        dragCropRegion ?? activeCrop
    }

    private var sourceAspectRatio: Double {
        guard let size = metalImageSize, size.width > 0, size.height > 0 else { return 1.5 }
        return size.width / size.height
    }

    private func watermarkCropImageSize(from imageSize: CGSize) -> CGSize {
        var projection = layerGeometryProjection
        projection.displayImageSize = imageSize
        return layerGeometryInteraction.watermarkCropImageSize(
            projection: projection
        )
    }

    private func watermarkCropContentRect(in containerSize: CGSize, imageSize: CGSize) -> CGRect {
        var projection = layerGeometryProjection
        projection.displayImageSize = imageSize
        return layerGeometryInteraction.watermarkCropContentRect(
            in: containerSize,
            projection: projection
        )
    }

    private var workspaceLayout: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                developPreviewArea
                    .overlay(alignment: .bottom) {
                        if let banner = aiMaskModels.downloadOverlayBanner {
                            aiMaskModelDownloadOverlay(banner)
                                .padding(.horizontal, 16)
                                .padding(.bottom, showCropControls ? 68 : 18)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .animation(.easeInOut(duration: 0.22), value: aiMaskModels.downloadOverlayBanner)
                Divider()
                controlsPane
                    .frame(width: 330)
                    .background(Color(nsColor: .underPageBackgroundColor))
            }
            Divider()
            filmstrip
        }
    }

    private var workspaceWithLifecycle: some View {
        workspaceLayout
        .background(
            DisplayGamutObserver(
                scopeViewModel: scopeViewModel,
                settingsViewModel: settingsViewModel,
                isHDR: isHDREnabled
            )
        )
        .focusable()
        .focused($isWorkspaceFocused)
        .focusEffectDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Develop workspace")
        .accessibilityIdentifier("develop.workspace")
        .onTapGesture {
            isWorkspaceFocused = true
        }
        .onAppear {
            handleEditWorkspaceAppear()
        }
        .onDisappear {
            handleEditWorkspaceDisappear()
        }
        .onChange(of: browserViewModel.selectedImageIDs) { _, _ in
            ensureAtLeastOneSelected()
        }
        .onChange(of: browserViewModel.isLoading) { wasLoading, isLoading in
            // Switching folders while Develop is open clears `selectedImageIDs` before the new
            // folder's `visibleImages` exist. Once the scan finishes, select the first image so
            // metadata and preview load cleanly instead of idling with an empty selection.
            if wasLoading && !isLoading {
                let previousURL = selectedImageURL
                ensureAtLeastOneSelected()
                // Only kick off a preview load here if `selectedImageURL` did not just change;
                // when `ensureAtLeastOneSelected()` changed `selectedImageURL`, `onChange(of: selectedImageURL)`
                // handles the single load without cancelling a duplicate first attempt.
                if let url = selectedImageURL,
                   url == previousURL,
                   previewSession.activeImageURL != url || (!previewSession.hasLoadedSourceCIImage && !isLoadingPreview) {
                    loadSelectedImagePreview()
                }
            }
        }
        .onChange(of: browserViewModel.visibleImages.first?.url) { _, newFirstURL in
            if browserViewModel.selectedImageIDs.isEmpty, newFirstURL != nil {
                ensureAtLeastOneSelected()
            }
        }
        .onChange(of: selectedImageURL) { oldURL, newURL in
            if oldURL != newURL {
                restorableDevelopBackup = nil
                if isSwitchingComparisonFocus {
                    isSwitchingComparisonFocus = false
                    developComparison.cancelRender()
                } else {
                    closeDevelopComparison()
                }
                handleDevelopVersionImageChange(from: oldURL, to: newURL)
            }
            editLog.info("[\(newURL?.lastPathComponent ?? "nil")] loadSelectedImagePreview triggered by: onChange(selectedImageURL) old=\(oldURL?.lastPathComponent ?? "nil")")
            loadSelectedImagePreview()
        }
        .onChange(of: metadataViewModel.editingMetadata.cameraRaw) { _, _ in
            renderPreview()
        }
        .onChange(of: multiSelectSelectionKey, initial: true) { _, _ in
            syncMultiSelectState()
        }
        .onChange(of: multiSelectAnchorSettings) { _, _ in
            if isMultiImageDevelopEdit {
                renderPreview()
            }
        }
        .onChange(of: editZoomScale) { _, _ in
            // Zooming past fit-view runs the screen-res texture out of detail — upgrade to full-res.
            loadFullResEditTextureIfNeeded()
        }
        .onChange(of: metadataViewModel.metadataLoadGeneration) { _, _ in
            if primaryRecoveryReloadPending {
                primaryRecoveryReloadPending = false
                primaryDevelopSettings = metadataViewModel.editingMetadata.cameraRaw
                syncCameraRawToImageFile()
                loadSelectedImagePreview()
            }
            // Another app (e.g. Camera Raw) changed this photo's develop while it sat open and
            // idle here: adopt it as the Main Edit and refresh the filmstrip, like Bridge does.
            if developVersionCatalog?.activeVersionID == nil,
               metadataViewModel.selectedURLs.count == 1,
               undoHistoryImageURL == metadataViewModel.selectedURLs.first,
               DevelopUndoHistoryPolicy.reloadComparable(DevelopUndoHistoryPolicy.roundTripped(undoHistorySettings))
                != DevelopUndoHistoryPolicy.reloadComparable(metadataViewModel.editingMetadata.cameraRaw) {
                editLog.info("[\(selectedImageURL?.lastPathComponent ?? "nil")] adopted develop changed outside Develop")
                primaryDevelopSettings = metadataViewModel.editingMetadata.cameraRaw
                syncCameraRawToImageFile()
            }
            let replacedExternally = metadataViewModel.developSettingsReplacementGeneration
                != undoHistoryReplacementGeneration
            undoHistoryReplacementGeneration = metadataViewModel.developSettingsReplacementGeneration
            if metadataViewModel.selectedURLs.count == 1,
               DevelopUndoHistoryPolicy.shouldClearHistory(
                historyImageURL: undoHistoryImageURL,
                loadedImageURL: metadataViewModel.selectedURLs.first,
                settingsDevelopPublished: undoHistorySettings,
                loadedSettings: metadataViewModel.editingMetadata.cameraRaw,
                settingsReplacedExternally: replacedExternally
               ) {
                undoHistoryImageURL = metadataViewModel.selectedURLs.first
                persistenceSession.removeAllUndoActions()
            }
            // Re-apply HDR auto-enable after metadata load completes.
            // Now safe to include the "Render RAW as HDR" preference because
            // any XMP hdrEditMode value has been loaded and takes priority.
            autoEnableHDRIfNeeded(includeRawPreference: true)
            installLoadedDevelopVersionIfReady()
            undoHistorySettings = metadataViewModel.editingMetadata.cameraRaw
            // A crop tool left open across navigation adopts this photo's framing for Esc.
            captureCropEntryForLoadedPhotoIfNeeded()
            refreshRestorableDevelopBackup()
            renderPreview()
        }
        .onChange(of: metadataViewModel.primaryDevelopRecoveryReloadGeneration) { _, _ in
            // The exported revision is being replaced by a read of saved state. Its old Undo
            // closures and transient pointer overrides must not recreate discarded intent.
            primaryRecoveryReloadPending = true
            primaryTransitionRequestID = UUID()
            persistenceSession.removeAllUndoActions()
            cropSession.cancelInteraction()
            layerGeometryInteraction.endImageSession()
            maskInteraction.stopBrushPainting()
            selectedLayer = .global
        }
        .onChange(of: metadataViewModel.hasRetainedPrimaryDevelopWrites) { _, retained in
            if !retained { clearResolvedPrimaryTransitionNotice() }
            refreshRestorableDevelopBackup()
        }
        .onChange(of: metadataViewModel.primaryDevelopBackupRetirementGeneration) { _, _ in
            refreshRestorableDevelopBackup()
        }
    }

    private var workspaceWithPreviewObservers: some View {
        workspaceWithLifecycle
        .onChange(of: interactiveRender.isSliderInteractionActive) { wasDragging, isDragging in
            NotificationCenter.default.post(
                name: .editSliderDragStateChanged,
                object: nil,
                userInfo: ["isDragging": isDragging]
            )
            if isDragging, !wasDragging {
                metalSession.startContinuousRendering()
                cleanFeedPublication.setContinuousRendering(true, controller: cleanFeedController)
            }
            if wasDragging, !isDragging {
                // Commit crop drag to ViewModel before clearing overlay state
                let cropDrag = cropSession.finishInteraction()
                if let angle = cropDrag.angle {
                    updateCropAngle(angle, commit: false)
                }
                metalSession.stopContinuousRendering()
                cleanFeedPublication.setContinuousRendering(false, controller: cleanFeedController)
                renderPreview()
            }
        }
        .onChange(of: selectedImage?.exifOrientation) { oldVal, newVal in
            // Same image rotated in-app: rotate the retained source by the known delta
            // rather than re-decoding. A re-decode reads the file's just-rewritten EXIF
            // tag, which ImageIO can serve inconsistently (new pixels + stale reported
            // orientation) so the corrective rotation double-applies — the preview shows
            // 180° while the file only rotated 90°. Rotating the already-correct source
            // avoids the file round-trip entirely and is always a single, exact step.
            if let url = selectedImageURL, sourceCIImage != nil,
               let from = previewSession.loadedOrientation(for: url), let newVal, from != newVal,
               ImageFile.orientationCorrection(from: from, to: newVal) != .up {
                editLog.info("[\(url.lastPathComponent)] in-place rotate source \(from) → \(newVal)")
                rotateSourceInPlace(from: from, to: newVal)
                return
            }
            editLog.info("[\(selectedImageURL?.lastPathComponent ?? "nil")] loadSelectedImagePreview triggered by: onChange(exifOrientation) \(oldVal ?? 0) → \(newVal ?? 0)")
            loadSelectedImagePreview()
        }
        .onChange(of: isShowingBefore) { _, _ in
            // Re-sync viewport: crop mode uses identity viewport, but the "before"
            // view falls to the normal-fit path and needs a proper viewport.
            syncViewportToMetal()
            renderPreview()
        }
        .onChange(of: isMutingDevelop) { _, _ in
            syncViewportToMetal()
            renderPreview()
        }
        .onChange(of: selectedLayer) { _, _ in
            clearMaskMattePreview()
            // Clear Metal overlay — the AppKit MaskOverlayNSView handles
            // static display with interactive handles. Metal overlay is only used
            // during active mask drags for real-time feedback.
            metalPipeline?.updateOverlayParams(geometry: nil, visible: false)
            // Leaving a brush/AI layer (e.g. after deleting one) exits paint mode, so the brush
            // controls don't linger on Global or radial layers. Selecting a brush or AI layer keeps it.
            maskInteraction.selectedLayerDidChange(isBrush: selectedMaskIsBrush || selectedMaskIsAI)
            aiMaskSelection.cancelSelectionIfIdle()
            if let aiMask = selectedMaskResolvedShape?.aiMask {
                aiMaskSelection.adoptTarget(aiMask.resolvedTarget)
                aiMaskSelection.adoptSelectionSize(aiMask.resolvedSelectionSize)
            }
            syncMaskOverlayTarget()
            metalSession.requestRedraw()
        }
        .onChange(of: cleanFeedController.isEnabled) { _, enabled in
            // Feed toggled while editing — connect/disconnect the live mirror.
            updateCleanFeedMirror(enabled: enabled)
        }
        .onChange(of: scopeViewModel.showClippedGamut) { _, _ in
            updateGamutClipMode()
        }
        .onChange(of: scopeViewModel.targetGamut) { _, _ in
            updateGamutClipMode()
        }
    }

    var body: some View {
        workspaceWithPreviewObservers
        .environment(
            \.developSliderTargetID,
            DevelopSliderTargetID(imageURL: selectedImageURL, layer: selectedLayer)
        )
        .background(DevelopKeyboardWindowReader(reference: keyboardWindow))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let owner = keyboardWindow.window,
                  let resigned = notification.object as? NSWindow, resigned === owner else { return }
            releaseHeldDevelopInput()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            releaseHeldDevelopInput()
        }
        .onReceive(NotificationCenter.default.publisher(for: .rawDecodeSettingsDidChange)) { _ in
            // Neighbours decoded ahead of navigation used the previous decode settings. Stop the
            // running precache and reject anything it already decoded (permits are taken before
            // the decode), then purge the cache.
            adjacentRAWPrecacheTask?.cancel()
            metalPipeline?.discardSpeculativeTextures()
            if isSelectedImageRaw {
                reloadCurrentRAWSourceForDecodeProfileChange(targetProfile: effectiveCurrentRAWDecodeProfile)
            }
        }
        .onChange(of: effectiveCurrentRAWDecodeProfile) { _, newProfile in
            guard isSelectedImageRaw,
                  selectedImageURL != nil,
                  activeRAWDecodeProfileForSource != nil,
                  newProfile != activeRAWDecodeProfileForSource else { return }
            reloadCurrentRAWSourceForDecodeProfileChange(targetProfile: newProfile)
        }
        .onReceive(NotificationCenter.default.publisher(for: .watermarkLibraryDidChange)) { _ in
            refreshPreviewAfterWatermarkLibraryChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .watermarkDecodedImagesDidLoad)) { _ in
            refreshPreviewAfterWatermarkLibraryChange()
        }
        .onChange(of: isOverlayPresented, initial: true) { _, presented in
            // The key monitor closure captured this view value at install time, so the
            // flag must live in the reference-typed input session to be read live.
            workspaceInput.isOverlayPresented = presented
            if presented { releaseHeldDevelopInput() }
        }
        .onChange(of: commandRouter.latestDelivery) { _, delivery in
            guard let delivery else { return }
            switch delivery.command {
            case .addNewMask:
                guard canMutateSingleImageDevelop else { return }
                addNewMask(center: maskCenterUnderCursor())
            case .removeOrResetSelectedEditLayer:
                guard canMutateSingleImageDevelop else { return }
                removeOrResetSelectedEditLayer()
            case .toggleHDR:
                toggleHDRMode()
            case .applyDevelopTemplate(let template):
                guard canMutateSingleImageDevelop || browserViewModel.selectedImageIDs.count == 1 else { return }
                performWhenSelectedImageReady(String(localized: "Template")) { applyDevelopTemplate(template) }
            case .autoDraftSelected(let options):
                guard canMutateSingleImageDevelop || browserViewModel.selectedImageIDs.count == 1 else { return }
                var resolvedOptions = options
                resolvedOptions.useFaceDetection = autoDraftUseFaceDetection
                performWhenSelectedImageReady(String(localized: "Auto Draft")) {
                    guard canRunAutoDraft else { return }
                    runAutoDevelopDraft(options: resolvedOptions)
                }
            case .openFolder, .openRecentFolder, .setRating, .setLabel,
                 .renderSelected, .advancedExportSelected, .renderAll,
                 .saveAsJPEG, .saveAsPNG, .archiveRAW,
                 .selectPreviousImage, .selectNextImage,
                 .rotateClockwise, .rotateCounterclockwise,
                 .renameSelected, .duplicateSelected,
                 .resetAllEdits, .removeAllIPTC,
                 .showImport, .showWebImport, .backupEditedFiles, .backupEditedFilesForFolder,
                 .openInInternalEditor, .openInExternalEditor,
                 .deleteSelected, .moveRejectedToFolder,
                 .setScopeMode, .toggleGamutClipping,
                 .uploadSelected, .uploadAll,
                 .processVariablesSelected, .processVariablesAll, .transcribeVoiceMemosSelected,
                 .showTemplatePalette, .applyTemplateShortcut,
                 .writeAllPendingMetadata, .openCaptionWorkspace,
                 .openPlanningWorkspace, .openDeliverWorkspace,
                 .openImageAnalysis, .openComparison, .openMetadataReview,
                 .renderAndSignSelected, .copyIPTCMetadata, .pasteIPTCMetadata,
                 .showVariableReference, .showRawMetadata, .showStructuredKeywords,
                 .showKnownPeopleDatabase, .revealFolderInSidebar, .browserTab,
                 .restoreCaptionEditorFocus:
                break
            }
        }
        .overlay(alignment: .top) {
            if let feedback = workspaceSession.notice {
                HStack(spacing: 10) {
                    Text(feedback)
                    if let revealURL = workspaceSession.noticeRevealURL {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([revealURL])
                        } label: {
                            Text("Show in Finder").underline()
                        }
                        .buttonStyle(.plain)
                    }
                }
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: workspaceSession.notice)
        .modifier(DevelopPrimaryPersistenceFailureAlertModifier(
            persistenceSession: persistenceSession
        ))
        .modifier(DevelopBatchPersistenceFailureAlertModifier(
            persistenceSession: persistenceSession
        ))
        .modifier(EditWorkspaceExportFailureAlertModifier(exportSession: exportSession))
        .modifier(DevelopVersionDialogsModifier(
            dialogs: developVersionDialogs,
            promotionMessage: developVersionPromotionMessage,
            performNameAction: performDevelopVersionNameAction,
            deleteVersion: deleteDevelopVersion,
            promoteVersion: promoteDevelopVersion
        ))
        .alert(
            "Delete Develop Backup?",
            isPresented: Binding(
                get: { pendingBackupToDelete != nil },
                set: { if !$0 { pendingBackupToDelete = nil } }
            ),
            presenting: pendingBackupToDelete
        ) { target in
            Button("Cancel", role: .cancel) {
                pendingBackupToDelete = nil
            }
            Button("Delete Backup", role: .destructive) {
                metadataViewModel.deletePrimaryDevelopBackup(target.backup, for: target.imageURL)
                pendingBackupToDelete = nil
                refreshRestorableDevelopBackup()
            }
        } message: { _ in
            Text("This permanently removes the saved Develop backup file and cannot be undone.")
        }
        .alert("No Watermarks in Library", isPresented: $showWatermarkLibraryEmptyAlert) {
            if let openSettingsDestination {
                Button("Open Watermark Settings") { openSettingsDestination(.watermarks) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK") {}
            }
        } message: {
            Text("Import a PNG watermark or create a text watermark first, in Settings \u{2192} Watermarks.")
        }
        .alert(
            "AI Mask",
            isPresented: Binding(
                get: { aiMaskError != nil },
                set: { if !$0 { aiMaskSelection.clearError() } }
            )
        ) {
            if let missingKind = aiMaskSelection.missingModelKind {
                Button("Download \(missingKind.title) Model (\(missingKind.downloadSizeText))") {
                    aiMaskSelection.clearError()
                    aiMaskModels.download(missingKind)
                }
                .keyboardShortcut(.defaultAction)

                if aiMaskModels.missingKinds.count > 1 {
                    Button("Download All Models (\(aiMaskModels.missingDownloadSizeText))") {
                        aiMaskSelection.clearError()
                        aiMaskModels.downloadAll()
                    }
                }

                Button("Cancel", role: .cancel) {
                    aiMaskSelection.clearError()
                }
            } else {
                Button("OK") { aiMaskSelection.clearError() }
            }
        } message: {
            Text(aiMaskError ?? String(localized: "The mask could not be generated."))
        }
        .alert(
            "Color Transform",
            isPresented: Binding(
                get: { colorLUTImport.errorMessage != nil },
                set: { if !$0 { colorLUTImport.dismissError() } }
            )
        ) {
            Button("OK") { colorLUTImport.dismissError() }
        } message: {
            Text(colorLUTImport.errorMessage ?? String(localized: "The color transform could not be loaded."))
        }
        .alert("Rename Layer", isPresented: layerRenamePresented) {
            TextField("Layer name", text: layerNameDraftBinding)
            Button("Cancel", role: .cancel) {
                cancelLayerRename()
            }
            Button("Rename") {
                commitLayerRename()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(layerSession.nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Enter a name for this develop layer.")
        }
        .fileImporter(
            isPresented: colorLUTImporterPresented,
            allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            importColorLUT(result)
        }
    }

    @ViewBuilder
    private var developPreviewArea: some View {
        if let target = developComparisonTarget,
           let current = selectedImage {
            let left = developComparison.initialLeftImage ?? current
            if let developComparisonLiveSource {
                ComparisonWorkspaceView(
                    images: [left, target],
                    navigationImages: developComparisonNavigationImages,
                    availableImages: browserViewModel.imageOnlySortedImages,
                    fullScreenImageCache: browserViewModel.fullScreenImageCache,
                    origin: .develop,
                    initialLeftRepresentation: nil,
                    liveSource: developComparisonLiveSource,
                    initialRightSource: nil,
                    allowsSourceReplacement: true,
                    allowsDeletion: false,
                    onFocusedImageChange: { focusedImage in
                        focusComparisonImage(focusedImage)
                    },
                    onRequestDelete: { _ in },
                    onClose: { _, focusedURL in
                        closeDevelopComparison(focusedURL: focusedURL)
                    }
                )
            } else if let developComparisonError {
                ContentUnavailableView {
                    Label("Comparison Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(developComparisonError)
                } actions: {
                    Button("Try Again") { scheduleDevelopComparisonRender() }
                    Button("Close Compare") { closeDevelopComparison() }
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Preparing the live Develop comparison…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.previewBackground)
            }
        } else if developVersionComparisonTarget != nil,
                  let current = selectedImage {
            if let developComparisonLiveSource,
               let developVersionComparisonRightSource {
                ComparisonWorkspaceView(
                    images: [current, current],
                    navigationImages: [current],
                    availableImages: [current],
                    fullScreenImageCache: browserViewModel.fullScreenImageCache,
                    origin: .develop,
                    initialLeftRepresentation: nil,
                    liveSource: developComparisonLiveSource,
                    initialRightSource: developVersionComparisonRightSource,
                    allowsSourceReplacement: false,
                    allowsDeletion: false,
                    onFocusedImageChange: { _ in },
                    onRequestDelete: { _ in },
                    onClose: { _, _ in closeDevelopComparison() }
                )
            } else if let developComparisonError {
                ContentUnavailableView {
                    Label("Version Comparison Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(developComparisonError)
                } actions: {
                    Button("Try Again") { scheduleDevelopComparisonRender() }
                    Button("Close Compare") { closeDevelopComparison() }
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Preparing the Develop version comparison…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.previewBackground)
            }
        } else {
            previewPane
        }
    }

    private var previewPane: some View {
        GeometryReader { geometry in
            ZStack {
                Self.previewBackground

                if let imageSize = currentImageSize, (displayCIImage != nil || metalPipeline?.hasSourceTexture == true) {
                    if (showCropControls || isCropEnabled), !isShowingBefore {
                        // Crop-centered: image scales/positions so crop fills view
                        let zoom = showCropControls ? cropZoomScale : 1.0
                        let computedImageRect = previewNavigation.cropFittedImageRect(
                            containerSize: geometry.size,
                            imageSize: imageSize,
                            crop: displayCrop,
                            angleDegrees: displayCropAngle,
                            zoomScale: zoom,
                            handlePadding: EditCropPreviewFraming.handlePadding(
                                isCropToolActive: showCropControls
                            )
                        )
                        // Lock image rect during crop interaction to prevent
                        // image rescaling while the overlay stays stable
                        let imageRect = lockedCropImageRect ?? computedImageRect

                        if showCropControls {
                            // Crop editing mode: zoom via cropZoomScale only
                            MetalPreviewView(
                                ciImage: displayCIImage,
                                isHDR: isHDREnabled && !isShowingBefore,
                                metalPipeline: metalPipeline,
                                useComputeShader: !isShowingBefore && metalPipeline?.hasSourceTexture == true,
                                useNearestNeighbor: scaling.useNearestNeighbor,
                                coordinator: metalCoordinator
                            )
                                .frame(width: imageRect.width, height: imageRect.height)
                                .rotationEffect(.degrees(-displayCropAngle))
                                .position(x: imageRect.midX, y: imageRect.midY)

                            if canEditSingleImage {
                                CropOverlayView(
                                    imageRect: imageRect,
                                    viewSize: geometry.size,
                                    crop: displayCrop,
                                    angle: displayCropAngle,
                                    aspectRatio: cropAspectRatio,
                                    imageAspectRatio: sourceAspectRatio,
                                    onChange: { newCrop in
                                        if lockedCropImageRect == nil {
                                            lockedCropImageRect = computedImageRect
                                        }
                                        // Coordinator-local state only — bypass metadata during
                                        // drag to avoid an expensive observation cascade.
                                        cropSession.updateCropDrag(newCrop)
                                    },
                                    onAngleChange: { newAngle in
                                        if lockedCropImageRect == nil {
                                            lockedCropImageRect = computedImageRect
                                        }
                                        let clampedAngle = min(max(newAngle, -45), 45)
                                        let currentRegion = dragCropRegion ?? activeCrop
                                        let ar = sourceAspectRatio
                                        // The crop keeps its (upright) dimensions; only re-fit
                                        // its position/scale to the new rotated image bounds.
                                        let fitted = currentRegion
                                            .centerClampedForRotation(angleDegrees: clampedAngle, aspectRatio: ar)
                                            .fittingRotated(angleDegrees: clampedAngle, aspectRatio: ar)
                                        cropSession.updateAngleDrag(clampedAngle, region: fitted)
                                    },
                                    onCommit: {
                                        // Commit accumulated drag state to ViewModel
                                        // Region and straighten land as one Undo step.
                                        let cropDrag = cropSession.finishInteraction()
                                        applyCropDrag(region: cropDrag.region, angle: cropDrag.angle)
                                        commitEditAdjustments()
                                    },
                                    onAspectRatioOverride: { newRatio in
                                        cropAspectRatio = newRatio
                                    }
                                )
                            }
                        } else {
                            // Crop applied, normal editing: support zoom/pan
                            let cropViewport = editCropViewport(in: geometry.size, imageSize: metalImageSize ?? imageSize)
                            ZStack {
                                MetalPreviewView(
                                    ciImage: displayCIImage,
                                    isHDR: isHDREnabled && !isShowingBefore,
                                    metalPipeline: metalPipeline,
                                    useComputeShader: !isShowingBefore && metalPipeline?.hasSourceTexture == true,
                                    useNearestNeighbor: scaling.useNearestNeighbor,
                                    coordinator: metalCoordinator
                                )
                                    .frame(width: geometry.size.width, height: geometry.size.height)

                                // Ellipse / linear-gradient mask overlay (crop-applied path) —
                                // resolves linked masks so dragging edits the shared shape.
                                if let maskIdx = selectedMaskIndex,
                                   let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                                   maskIdx < masks.count,
                                   !masks[maskIdx].isFullFrame,
                                   showsMaskOutlines,
                                   maskMattePreviewMaskID == nil,
                                   !isBrushPainting,
                                   !isShowingBefore {
                                    let shape = masks[maskIdx].resolvedMaskShape(in: masks)
                                    let shapeID = shape.id
                                    if let gradient = shape.linearGradient, shape.brush == nil, shape.aiMask == nil {
                                        LinearGradientOverlayRepresentable(
                                            viewportOrigin: cropViewport.origin,
                                            viewportSize: cropViewport.size,
                                            viewSize: geometry.size,
                                            geometry: linearGradientGeometryForDisplay(dragLinearGradientGeometry ?? gradient),
                                            inverted: masks[maskIdx].inverted,
                                            onStart: {
                                                layerGeometryInteraction.beginMaskDrag()
                                                interactiveRender.setSliderInteraction(active: true)
                                            },
                                            onChange: { newGeometry in
                                                let sensorGeometry = linearGradientGeometryForSensor(newGeometry)
                                                dragLinearGradientGeometry = sensorGeometry
                                                if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                                    var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                                    if let idx = settings.localAdjustments?.firstIndex(where: { $0.id == shapeID }) {
                                                        settings.localAdjustments?[idx].linearGradient = sensorGeometry
                                                    }
                                                    pipeline.updateParams(settingsForPipeline(settings))
                                                }
                                            },
                                            onCommit: {
                                                if let finalGeo = layerGeometryInteraction.consumeLinearGradientGeometry() {
                                                    updateCameraRaw(actionName: String(localized: "Move Gradient Mask")) { cameraRaw in
                                                        guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == shapeID }) else { return }
                                                        cameraRaw.localAdjustments?[idx].linearGradient = finalGeo
                                                    }
                                                }
                                                interactiveRender.setSliderInteraction(active: false)
                                                commitEditAdjustments()
                                            }
                                        )
                                        .allowsHitTesting(!isSpaceHandToolActive)
                                    } else if shape.brush == nil, shape.aiMask == nil {
                                        MaskOverlayRepresentable(
                                            viewportOrigin: cropViewport.origin,
                                            viewportSize: cropViewport.size,
                                            viewSize: geometry.size,
                                            geometry: maskGeometryForDisplay(dragMaskGeometry ?? shape.geometry),
                                            inverted: masks[maskIdx].inverted,
                                            onStart: {
                                                layerGeometryInteraction.beginMaskDrag()
                                                interactiveRender.setSliderInteraction(active: true)
                                            },
                                            onChange: { newGeometry in
                                                // The overlay drags in the display frame; store sensor-frame.
                                                let sensorGeometry = maskGeometryForSensor(newGeometry)
                                                dragMaskGeometry = sensorGeometry
                                                if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                                    var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                                    if let idx = settings.localAdjustments?.firstIndex(where: { $0.id == shapeID }) {
                                                        settings.localAdjustments?[idx].geometry = sensorGeometry
                                                    }
                                                    pipeline.updateParams(settingsForPipeline(settings))
                                                }
                                            },
                                            onCommit: {
                                                if let finalGeo = layerGeometryInteraction.consumeMaskGeometry() {
                                                    updateCameraRaw(actionName: String(localized: "Move Mask")) { cameraRaw in
                                                        guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == shapeID }) else { return }
                                                        cameraRaw.localAdjustments?[idx].geometry = finalGeo
                                                    }
                                                }
                                                interactiveRender.setSliderInteraction(active: false)
                                                commitEditAdjustments()
                                            }
                                        )
                                        .allowsHitTesting(!isSpaceHandToolActive)
                                    }
                                }

                                // Watermark position handle (crop-applied path).
                                if let wmIdx = selectedWatermarkIndex,
                                   let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                                   wmIdx < layers.count,
                                   !isShowingBefore, let imgSize = currentImageSize {
                                    let watermarkID = layers[wmIdx].id
                                    let watermarkImageSize = watermarkCropImageSize(from: imgSize)
                                    WatermarkOverlayRepresentable(
                                        viewportOrigin: cropViewport.origin,
                                        viewportSize: cropViewport.size,
                                        viewSize: geometry.size,
                                        geometry: watermarkGeometryForDisplay(
                                            dragWatermarkGeometry ?? layers[wmIdx].geometry,
                                            includeStraighten: false
                                        ),
                                        assetAspect: assetAspect(forWatermarkAssetID: layers[wmIdx].libraryAssetID),
                                        imageSize: watermarkImageSize,
                                        contentRect: watermarkCropContentRect(in: geometry.size, imageSize: imgSize),
                                        onStart: {
                                            layerGeometryInteraction.beginWatermarkDrag()
                                            interactiveRender.setSliderInteraction(active: true)
                                        },
                                        onChange: { newGeometry in
                                            let sensorGeometry = watermarkGeometryForSensor(newGeometry, includeStraighten: false)
                                            dragWatermarkGeometry = sensorGeometry
                                            if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                                var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                                if let idx = settings.watermarkLayers?.firstIndex(where: { $0.id == watermarkID }) {
                                                    settings.watermarkLayers?[idx].geometry = sensorGeometry
                                                }
                                                pipeline.updateParams(settingsForPipeline(settings))
                                            }
                                        },
                                        onCommit: {
                                            if let finalGeo = layerGeometryInteraction.consumeWatermarkGeometry() {
                                                updateCameraRaw(actionName: String(localized: "Move Watermark")) { cameraRaw in
                                                    guard let idx = cameraRaw.watermarkLayers?.firstIndex(where: { $0.id == watermarkID }) else { return }
                                                    cameraRaw.watermarkLayers?[idx].geometry = finalGeo
                                                }
                                            }
                                            interactiveRender.setSliderInteraction(active: false)
                                            commitEditAdjustments()
                                        }
                                    )
                                    .allowsHitTesting(!isSpaceHandToolActive)
                                }

                                // White-balance eyedropper over the crop-framed preview.
                                if whiteBalanceSession.isPickerActive, !isShowingBefore {
                                    WhiteBalancePickOverlay(
                                        marquee: whiteBalanceDragRectangleBinding,
                                        probe: { rect in
                                            probeLinearRGB(
                                                forPaneRect: rect, paneSize: geometry.size,
                                                viewportOrigin: cropViewport.origin, viewportSize: cropViewport.size,
                                                rotationDegrees: displayCropAngle
                                            )
                                        },
                                        onPick: { rect in
                                            performWhiteBalancePick(
                                                inPaneRect: rect, paneSize: geometry.size,
                                                viewportOrigin: cropViewport.origin, viewportSize: cropViewport.size,
                                                rotationDegrees: displayCropAngle
                                            )
                                        }
                                    )
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .allowsHitTesting(!isSpaceHandToolActive)
                                }

                                // Freeform brush paint overlay (crop-applied path).
                                brushOverlay(viewportOrigin: cropViewport.origin, viewportSize: cropViewport.size, viewSize: geometry.size)
                                    .allowsHitTesting(!isSpaceHandToolActive)

                                aiMaskSelectionOverlay(
                                    viewportOrigin: cropViewport.origin,
                                    viewportSize: cropViewport.size,
                                    viewSize: geometry.size
                                )
                                .allowsHitTesting(!isSpaceHandToolActive)
                            }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            // The normal pan gesture yields to brush painting, active overlay
                            // handle drags, AI picking, and the Space hand-tool surface.
                            .gesture(editPanGesture(in: geometry.size, imageSize: geometry.size),
                                     including: (isBrushPainting || isSelectingAIMask || isSpaceHandToolActive || isDraggingMask || isDraggingWatermark) ? .subviews : .all)
                        }
                    } else {
                        // Normal fit: Metal viewport handles zoom/pan and letterboxing
                        let viewport = currentViewport
                        let vpOrigin = viewport.origin
                        let vpSize = viewport.size

                        ZStack {
                            MetalPreviewView(
                                ciImage: displayCIImage,
                                isHDR: isHDREnabled && !isShowingBefore,
                                metalPipeline: metalPipeline,
                                useComputeShader: !isShowingBefore && metalPipeline?.hasSourceTexture == true,
                                useNearestNeighbor: scaling.useNearestNeighbor,
                                coordinator: metalCoordinator
                            )
                                .frame(width: geometry.size.width, height: geometry.size.height)

                            // Ellipse / linear-gradient mask overlay — resolves linked masks so
                            // dragging edits the shared shape directly.
                            if let maskIdx = selectedMaskIndex,
                               let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                               maskIdx < masks.count,
                               !masks[maskIdx].isFullFrame,
                               showsMaskOutlines,
                               maskMattePreviewMaskID == nil,
                               !isBrushPainting,
                               !isShowingBefore {
                                let shape = masks[maskIdx].resolvedMaskShape(in: masks)
                                let shapeID = shape.id
                                if let gradient = shape.linearGradient, shape.brush == nil, shape.aiMask == nil {
                                    LinearGradientOverlayRepresentable(
                                        viewportOrigin: vpOrigin,
                                        viewportSize: vpSize,
                                        viewSize: geometry.size,
                                        geometry: linearGradientGeometryForDisplay(dragLinearGradientGeometry ?? gradient),
                                        inverted: masks[maskIdx].inverted,
                                        onStart: {
                                            layerGeometryInteraction.beginMaskDrag()
                                            interactiveRender.setSliderInteraction(active: true)
                                        },
                                        onChange: { newGeometry in
                                            let sensorGeometry = linearGradientGeometryForSensor(newGeometry)
                                            dragLinearGradientGeometry = sensorGeometry
                                            if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                                var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                                if let idx = settings.localAdjustments?.firstIndex(where: { $0.id == shapeID }) {
                                                    settings.localAdjustments?[idx].linearGradient = sensorGeometry
                                                }
                                                pipeline.updateParams(settingsForPipeline(settings))
                                            }
                                        },
                                        onCommit: {
                                            if let finalGeo = layerGeometryInteraction.consumeLinearGradientGeometry() {
                                                updateCameraRaw(actionName: String(localized: "Move Gradient Mask")) { cameraRaw in
                                                    guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == shapeID }) else { return }
                                                    cameraRaw.localAdjustments?[idx].linearGradient = finalGeo
                                                }
                                            }
                                            interactiveRender.setSliderInteraction(active: false)
                                            commitEditAdjustments()
                                        }
                                    )
                                    .allowsHitTesting(!isSpaceHandToolActive)
                                } else if shape.brush == nil, shape.aiMask == nil {
                                    MaskOverlayRepresentable(
                                        viewportOrigin: vpOrigin,
                                        viewportSize: vpSize,
                                        viewSize: geometry.size,
                                        geometry: maskGeometryForDisplay(dragMaskGeometry ?? shape.geometry),
                                        inverted: masks[maskIdx].inverted,
                                        onStart: {
                                            layerGeometryInteraction.beginMaskDrag()
                                            interactiveRender.setSliderInteraction(active: true)
                                        },
                                        onChange: { newGeometry in
                                            // The overlay drags in the display frame; store sensor-frame.
                                            // Track drag geometry locally — bypass ViewModel
                                            let sensorGeometry = maskGeometryForSensor(newGeometry)
                                            dragMaskGeometry = sensorGeometry
                                            // Direct Metal update for real-time preview + scope
                                            if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                                var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                                if let idx = settings.localAdjustments?.firstIndex(where: { $0.id == shapeID }) {
                                                    settings.localAdjustments?[idx].geometry = sensorGeometry
                                                }
                                                pipeline.updateParams(settingsForPipeline(settings))
                                            }
                                        },
                                        onCommit: {
                                            // Commit final geometry to ViewModel
                                            if let finalGeo = layerGeometryInteraction.consumeMaskGeometry() {
                                                updateCameraRaw(actionName: String(localized: "Move Mask")) { cameraRaw in
                                                    guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == shapeID }) else { return }
                                                    cameraRaw.localAdjustments?[idx].geometry = finalGeo
                                                }
                                            }
                                            interactiveRender.setSliderInteraction(active: false)
                                            commitEditAdjustments()
                                        }
                                    )
                                    .allowsHitTesting(!isSpaceHandToolActive)
                                }
                            }

                            // Watermark position handle.
                            if let wmIdx = selectedWatermarkIndex,
                               let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                               wmIdx < layers.count,
                               !isShowingBefore, let imgSize = currentImageSize {
                                let watermarkID = layers[wmIdx].id
                                WatermarkOverlayRepresentable(
                                    viewportOrigin: vpOrigin,
                                    viewportSize: vpSize,
                                    viewSize: geometry.size,
                                    geometry: watermarkGeometryForDisplay(dragWatermarkGeometry ?? layers[wmIdx].geometry),
                                    assetAspect: assetAspect(forWatermarkAssetID: layers[wmIdx].libraryAssetID),
                                    imageSize: imgSize,
                                    contentRect: nil,
                                    onStart: {
                                        layerGeometryInteraction.beginWatermarkDrag()
                                        interactiveRender.setSliderInteraction(active: true)
                                    },
                                    onChange: { newGeometry in
                                        let sensorGeometry = watermarkGeometryForSensor(newGeometry)
                                        dragWatermarkGeometry = sensorGeometry
                                        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                                            var settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
                                            if let idx = settings.watermarkLayers?.firstIndex(where: { $0.id == watermarkID }) {
                                                settings.watermarkLayers?[idx].geometry = sensorGeometry
                                            }
                                            pipeline.updateParams(settingsForPipeline(settings))
                                        }
                                    },
                                    onCommit: {
                                        if let finalGeo = layerGeometryInteraction.consumeWatermarkGeometry() {
                                            updateCameraRaw(actionName: String(localized: "Move Watermark")) { cameraRaw in
                                                guard let idx = cameraRaw.watermarkLayers?.firstIndex(where: { $0.id == watermarkID }) else { return }
                                                cameraRaw.watermarkLayers?[idx].geometry = finalGeo
                                            }
                                        }
                                        interactiveRender.setSliderInteraction(active: false)
                                        commitEditAdjustments()
                                    }
                                )
                                .allowsHitTesting(!isSpaceHandToolActive)
                            }

                            // White-balance eyedropper: click a neutral grey or drag a
                            // rectangle to average an area, then solve for temperature/tint.
                            if whiteBalanceSession.isPickerActive, !isShowingBefore {
                                WhiteBalancePickOverlay(
                                    marquee: whiteBalanceDragRectangleBinding,
                                    probe: { rect in
                                        probeLinearRGB(
                                            forPaneRect: rect, paneSize: geometry.size,
                                            viewportOrigin: vpOrigin, viewportSize: vpSize
                                        )
                                    },
                                    onPick: { rect in
                                        performWhiteBalancePick(
                                            inPaneRect: rect, paneSize: geometry.size,
                                            viewportOrigin: vpOrigin, viewportSize: vpSize
                                        )
                                    }
                                )
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .allowsHitTesting(!isSpaceHandToolActive)
                            }

                            // Freeform brush paint overlay (bare "B").
                            brushOverlay(viewportOrigin: vpOrigin, viewportSize: vpSize, viewSize: geometry.size)
                                .allowsHitTesting(!isSpaceHandToolActive)

                            aiMaskSelectionOverlay(
                                viewportOrigin: vpOrigin,
                                viewportSize: vpSize,
                                viewSize: geometry.size
                            )
                            .allowsHitTesting(!isSpaceHandToolActive)
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        // The normal pan gesture yields to brush painting, active overlay
                        // handle drags, AI picking, and the Space hand-tool surface.
                        .gesture(editPanGesture(in: geometry.size, imageSize: imageSize),
                                 including: (isBrushPainting || isSelectingAIMask || isSpaceHandToolActive || isDraggingMask || isDraggingWatermark) ? .subviews : .all)
                    }
                } else if isLoadingPreview {
                    ProgressView("Loading preview...")
                        .controlSize(.large)
                } else {
                    ContentUnavailableView(
                        "No image selected",
                        systemImage: "photo",
                        description: Text("Choose an image from the filmstrip to start editing.")
                    )
                }

                if showCropControls, canEditSingleImage {
                    VStack {
                        Spacer()
                        cropPreviewToolbar
                            .onHover { hovering in
                                isHoveringCropPreviewToolbar = hovering
                                if hovering {
                                    NSCursor.arrow.set()
                                }
                            }
                            .onDisappear {
                                isHoveringCropPreviewToolbar = false
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                }

                // Full-resolution decode indicator for RAW files
                if isDecodingFullResolution {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Decoding RAW...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }

                // Zoom percentage indicator
                if editZoomScale > 1.01 {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text("\(Int(editZoomScale * 100))%")
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.6), in: Capsule())
                                .padding(8)
                        }
                    }
                }

                // Space temporarily owns all pointer input over the preview. Keeping this
                // surface above the AppKit brush/mask/watermark overlays makes panning work
                // consistently without changing or dismissing the selected editing tool.
                if isSpaceHandToolActive, !showCropControls {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            editHandPanGesture(
                                in: geometry.size,
                                imageSize: currentImageSize ?? geometry.size
                            )
                        )
                }
            }
            .environment(\.suppressesEditCursorOverlays, isSpaceHandToolActive || isHoveringCropPreviewToolbar)
            .clipped()
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            previewPaneFrame = proxy.frame(in: .global)
                            syncViewportToMetal()
                        }
                        .onChange(of: proxy.size) { _, _ in
                            previewPaneFrame = proxy.frame(in: .global)
                            syncViewportToMetal()
                        }
                }
            )
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    if !isCursorOverPreview { isCursorOverPreview = true }
                    if isSpaceHandToolActive { NSCursor.openHand.set() }
                case .ended:
                    if isCursorOverPreview { isCursorOverPreview = false }
                    if isSpaceHandToolActive { NSCursor.arrow.set() }
                }
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        if showCropControls {
                            let dampened = 1.0 + (value.magnification - 1.0) * 0.4
                            cropZoomScale = (lastCropZoomScale * dampened).clamped(to: 0.25...3.0)
                        } else {
                            previewNavigation.updateMagnification(value.magnification)
                            syncViewportToMetal()
                        }
                    }
                    .onEnded { _ in
                        if showCropControls {
                            lastCropZoomScale = cropZoomScale
                        } else {
                            previewNavigation.finishMagnification()
                            if editZoomScale > 1.0, isCropEnabled, !isShowingBefore {
                                constrainEditOffset(in: geometry.size, imageSize: geometry.size)
                            }
                            syncViewportToMetal()
                        }
                    }
            )
        }
    }

    private var controlsPane: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button {
                        requestEditWorkspaceExit()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Exit Edit View (Esc)")
                    .accessibilityLabel("Exit Edit View")
                    Spacer()
                    if canEditSingleImage {
                        HStack(spacing: 2) {
                            Button {
                                runAutoDevelopDraft(options: AutoDevelopDraftOptions(
                                    adjustWhiteBalance: true,
                                    adjustTone: true,
                                    adjustColor: true,
                                    useFaceDetection: autoDraftUseFaceDetection
                                ))
                            } label: {
                                Group {
                                    if isRunningAutoDraft {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.75)
                                    } else {
                                        Image(systemName: "wand.and.stars")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.plain)
                            .disabled(!canRunAutoDraft)
                            .help(autoDraftHelp)
                            .accessibilityLabel("Auto Draft")

                            Menu {
                                Button("Auto Draft") {
                                    runAutoDevelopDraft(options: AutoDevelopDraftOptions(
                                        adjustWhiteBalance: true,
                                        adjustTone: true,
                                        adjustColor: true,
                                        useFaceDetection: autoDraftUseFaceDetection,
                                        mode: .fast
                                    ))
                                }
                                Divider()
                                Button("Auto Tone") {
                                    runAutoDevelopDraft(options: AutoDevelopDraftOptions(
                                        adjustWhiteBalance: false,
                                        adjustTone: true,
                                        adjustColor: false,
                                        useFaceDetection: autoDraftUseFaceDetection
                                    ))
                                }
                                Button("Auto White Balance") {
                                    runAutoDevelopDraft(options: AutoDevelopDraftOptions(
                                        adjustWhiteBalance: true,
                                        adjustTone: false,
                                        adjustColor: false,
                                        useFaceDetection: autoDraftUseFaceDetection
                                    ))
                                }
                                Button("Auto Color") {
                                    runAutoDevelopDraft(options: AutoDevelopDraftOptions(
                                        adjustWhiteBalance: false,
                                        adjustTone: false,
                                        adjustColor: true,
                                        useFaceDetection: autoDraftUseFaceDetection
                                    ))
                                }
                                Divider()
                                Toggle("Face-Aware Exposure", isOn: $autoDraftUseFaceDetection)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 3)
                                    .padding(.horizontal, 1)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .disabled(!canRunAutoDraft)
                            .help("Auto Draft options")
                            .accessibilityLabel("Auto Draft Options")
                        }

                        Button {
                            saveCurrentRenderedImage()
                        } label: {
                            Image(systemName: exportSession.isExporting ? "hourglass" : "square.and.arrow.down")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedImageURL == nil || exportSession.isExporting)
                        .help(saveButtonLabel)
                        .accessibilityLabel(saveButtonLabel)

                        Button {
                            toggleCropControls()
                        } label: {
                            Image(systemName: "crop")
                                .font(.system(size: 11, weight: showCropControls ? .semibold : .regular))
                                .foregroundStyle(showCropControls ? Color.accentColor : Color.secondary)
                                .padding(4)
                                .background(
                                    showCropControls ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(showCropControls ? "Finish Crop (C)" : "Crop (C)")
                        .accessibilityLabel(showCropControls ? "Finish Crop" : "Crop")
                    }
                    if canEditGlobalLayer {
                        Menu {
                            if isMultiImageDevelopEdit {
                                Button("Compare \(editableSelectedImages.count) Selected Photos") {
                                    openDevelopComparisonFromMultiSelect()
                                }
                            } else if let target = defaultDevelopComparisonTarget {
                                Button("Compare with \(target.filename)") {
                                    openDevelopComparison(with: target)
                                }
                            } else {
                                Text("No other supported image is available")
                            }

                            Divider()
                            Text("Or right-click an image in the filmstrip")

                            if isDevelopComparisonActive {
                                Divider()
                                Button("Close Comparison") {
                                    closeDevelopComparison()
                                }
                            }
                        } label: {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 11, weight: isDevelopComparisonActive ? .semibold : .regular))
                                .foregroundStyle(isDevelopComparisonActive ? Color.accentColor : Color.secondary)
                                .padding(4)
                                .background(
                                    isDevelopComparisonActive ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(!isMultiImageDevelopEdit && defaultDevelopComparisonTarget == nil && !isDevelopComparisonActive)
                        .help(isDevelopComparisonActive ? "Develop comparison options" : (isMultiImageDevelopEdit ? "Compare selected photos side by side for color matching" : "Compare the live edit with another image"))
                        .accessibilityLabel("Develop comparison")

                        Button {
                            persistenceSession.undo()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!persistenceSession.canUndoFromMenu)
                        .help("\(persistenceSession.undoMenuTitle) (⌘Z)")
                        .accessibilityLabel(persistenceSession.undoMenuTitle)

                        Button {
                            persistenceSession.redo()
                        } label: {
                            Image(systemName: "arrow.uturn.forward")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!persistenceSession.canRedoFromMenu)
                        .help("\(persistenceSession.redoMenuTitle) (⇧⌘Z)")
                        .accessibilityLabel(persistenceSession.redoMenuTitle)
                    }
                    if canEditSingleImage, hasDevelopAdjustments {
                        Button {
                            resetDevelopAdjustmentsKeepingCrop()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Reset develop adjustments (keep crop)")
                        .accessibilityLabel("Reset Develop Adjustments")
                    }
                }

                if canEditSingleImage, isEditingEmbeddedRAWPreview {
                    // Persistent: every edit and export of this photo is affected.
                    Label(
                        "This RAW format isn't supported by this version of macOS — you're editing its embedded preview; exports use the preview's resolution.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                }

                if canEditSingleImage {
                    developVersionSelector
                        .padding(.vertical, 6)
                }

                if canEditSingleImage {
                    if isDevelopComparisonActive, developVersionComparisonTarget == nil, let current = selectedImage {
                        HStack(spacing: 6) {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("Editing \(current.filename)")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text("Click a pane or Tab")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, 4)
                    }
                    if showCropControls {
                        cropInspectorControls
                    } else {
                        if metadataViewModel.hasEmbeddedCropNotLoaded {
                            Button {
                                // One undoable, named-version-aware crop mutation like every
                                // other Develop crop change.
                                guard let embeddedCrop = metadataViewModel.embeddedCropForImport else { return }
                                updateCameraRaw(actionName: String(localized: "Import Crop")) { cameraRaw in
                                    cameraRaw.crop = embeddedCrop
                                }
                                if !showCropControls {
                                    toggleCropControls()
                                }
                                commitEditAdjustments()
                            } label: {
                                Label("Load Embedded Crop", systemImage: "square.and.arrow.down")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.orange)
                            .help("Load crop from embedded image metadata")
                        }

                        // ── Mask Selector ──
                        maskSelectorBar

                        if let id = selectedMaskID,
                           let mask = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.first(where: { $0.id == id }),
                           let linkedID = mask.linkedMaskID,
                           let sourceMask = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.first(where: { $0.id == linkedID }) {
                            linkedMaskBanner(maskID: id, sourceMask: sourceMask)
                        }

                        if isSelectingAIMask || isGeneratingAIMask {
                            aiMaskToolbar(id: replacingAIMaskID ?? aiMaskSelection.refiningMaskID)
                        } else if selectedMaskIsAI, let id = selectedMaskID {
                            aiMaskToolbar(id: id)
                            if isBrushPainting {
                                brushToolbar
                            }
                        } else if isBrushPainting || selectedMaskIsBrush {
                            brushToolbar
                        } else if selectedMaskIsLinearGradient, let idx = selectedMaskIndex, let id = selectedMaskID {
                            linearGradientMaskToolbar(index: idx, id: id)
                        } else if !selectedMaskIsFullFrame,
                                  let idx = selectedMaskIndex, let id = selectedMaskID {
                            analyticMaskToolbar(index: idx, id: id)
                        }

                        if selectedColorTransformIndex == nil,
                           !selectedMaskIsBrush,
                           !(isBrushPainting && !selectedMaskIsAI),
                           let idx = selectedMaskIndex {
                            luminanceRangeSection(index: idx)
                        }

                        if selectedColorTransformIndex != nil {
                            colorTransformLayerControls
                        } else if selectedMaskIndex != nil {
                            maskAdjustmentSliders
                        } else if selectedWatermarkIndex != nil {
                            watermarkLayerControls
                        } else {
                            globalAdjustmentSliders
                        }
                    }

                } else if isMultiImageDevelopEdit {
                    multiSelectGlobalHeader
                    globalAdjustmentSliders
                } else {
                    Text("Select an image to edit.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 14)
            .padding(.vertical, 14)
            // macOS uses a substantially wider, permanently visible scroller when
            // “Show scroll bars: Always” is enabled (common on desktop Macs without a
            // trackpad). ScrollView overlays that scroller, so reserve enough trailing
            // space to keep slider values, reset buttons, and picker edges unobscured.
            .padding(.trailing, 28)
            .disabled(isDevelopInspectorBusy)
            .opacity(isDevelopInspectorBusy ? 0.6 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: isDecodingFullResolution)
            .animation(.easeInOut(duration: 0.15), value: isDevelopVersionTransitioning)
        }
    }

    private var developVersionSelector: some View {
        let versions = developVersionCatalog?.versions ?? []
        let watermarkData: [UUID: Data] = {
            guard !versions.isEmpty else { return [:] }
            let referencedWatermarkIDs = Set(
                versions.flatMap { version in
                    version.snapshot.dependencyManifest.compactMap { dependency in
                        dependency.kind == .watermark ? UUID(uuidString: dependency.identifier) : nil
                    }
                }
            )
            guard !referencedWatermarkIDs.isEmpty else { return [:] }
            let availableWatermarkIDs = Set(watermarkStore.allAssets().map(\.id))
            let watermarkPairs: [(UUID, Data)] = referencedWatermarkIDs.compactMap {
                id -> (UUID, Data)? in
                guard availableWatermarkIDs.contains(id) else { return nil }
                return watermarkStore.imageData(forAssetID: id).map { (id, $0) }
            }
            return Dictionary(uniqueKeysWithValues: watermarkPairs)
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("Version")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Menu {
                    let mainEditIsDefault = developVersionCatalog.map {
                        !$0.versions.isEmpty && $0.defaultVersionID == nil
                    } ?? false
                    Button {
                        switchDevelopVersion(to: nil)
                    } label: {
                        Label(
                            mainEditIsDefault ? "Main Edit (Default)" : "Main Edit",
                            systemImage: developVersionCatalog?.activeVersionID == nil
                                ? "checkmark" : "photo"
                        )
                    }

                    if let catalog = developVersionCatalog, !catalog.versions.isEmpty {
                        Divider()
                        ForEach(catalog.versions) { version in
                            Button {
                                switchDevelopVersion(to: version.id)
                            } label: {
                                Label(
                                    developVersionMenuLabel(
                                        for: version,
                                        isDefault: catalog.defaultVersionID == version.id,
                                        watermarkData: watermarkData
                                    ),
                                    systemImage: developVersionMenuIcon(
                                        for: version,
                                        isActive: catalog.activeVersionID == version.id,
                                        watermarkData: watermarkData
                                    )
                                )
                            }
                        }
                    }

                    Divider()
                    Button("New Version from Current…", systemImage: "plus") {
                        beginDevelopVersionNameAction(.create)
                    }

                    if let activeVersion = activeNamedDevelopVersion {
                        Button("Duplicate…", systemImage: "plus.square.on.square") {
                            beginDevelopVersionNameAction(.duplicate(activeVersion.id))
                        }
                        Button("Rename…", systemImage: "pencil") {
                            beginDevelopVersionNameAction(.rename(activeVersion.id))
                        }
                        Button(
                            developVersionCatalog?.defaultVersionID == activeVersion.id
                                ? "Clear Default" : "Set as Default",
                            systemImage: developVersionCatalog?.defaultVersionID == activeVersion.id
                                ? "star.slash" : "star"
                        ) {
                            toggleDefaultDevelopVersion(activeVersion.id)
                        }
                        Button("Make Main Edit…", systemImage: "arrow.up.doc") {
                            developVersionDialogs.requestPromotion(activeVersion.id)
                        }
                        Divider()
                        Button("Delete…", systemImage: "trash", role: .destructive) {
                            developVersionDialogs.requestDelete(activeVersion.id)
                        }
                    } else if developVersionCatalog?.defaultVersionID != nil {
                        Button("Set as Default", systemImage: "star") {
                            clearDefaultDevelopVersion()
                        }
                    }

                    // Compare and export used to sit in a second menu beside this one; one
                    // version menu keeps every version action in the same place.
                    Divider()
                    Menu("Compare With", systemImage: "rectangle.split.2x1") {
                        if developVersionCatalog?.activeVersionID != nil {
                            Button {
                                beginDevelopVersionComparison(with: .primary)
                            } label: {
                                Label(
                                    "Main Edit",
                                    systemImage: developVersionComparisonTarget == .primary
                                        ? "checkmark" : "photo"
                                )
                            }
                        }

                        if let catalog = developVersionCatalog {
                            ForEach(catalog.versions.filter { $0.id != catalog.activeVersionID }) { version in
                                Button {
                                    beginDevelopVersionComparison(with: .named(version.id))
                                } label: {
                                    Label(
                                        version.name,
                                        systemImage: developVersionComparisonTarget == .named(version.id)
                                            ? "checkmark" : "camera.filters"
                                    )
                                }
                            }
                        }

                        if isDevelopComparisonActive {
                            Divider()
                            Button("Close Comparison") { closeDevelopComparison() }
                        }
                    }
                    .disabled(!hasDevelopVersionComparisonTargets || isDevelopVersionTransitioning)

                    Button("Export All Versions", systemImage: "square.and.arrow.down.on.square") {
                        exportAllDevelopVersions()
                    }
                    .disabled(
                        (developVersionCatalog?.versions.isEmpty ?? true)
                            || exportSession.isExporting
                            || isDevelopVersionTransitioning
                    )
                } label: {
                    // macOS `.borderlessButton` menus draw their own trailing chevron; adding an
                    // `Image(systemName: "chevron.down")` caused AppKit to render it as a second
                    // leading icon alongside the native right-side chevron.
                    Text(activeDevelopVersionLabel)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .disabled(
                    developVersionCatalog == nil
                        || developVersionPersistenceState == .loading
                        || developVersionPersistenceState == .saving
                )
                .help("Switch, manage, compare, or export Develop versions")

                Image(systemName: developVersionPersistenceState.systemImage)
                    .foregroundStyle(developVersionStatusColor)
                    .help(developVersionPersistenceState.label)
                    .accessibilityLabel("Version status: \(developVersionPersistenceState.label)")
            }

            if let activeVersion = activeNamedDevelopVersion {
                HStack(spacing: 5) {
                    Text(activeVersion.summary)
                    Text("•")
                    Text(developVersionPersistenceState.label)
                    if developVersionCatalog?.defaultVersionID == activeVersion.id {
                        Text("• Default")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(
                    "Created \(activeVersion.createdAt.formatted(date: .abbreviated, time: .shortened)); updated \(activeVersion.updatedAt.formatted(date: .abbreviated, time: .shortened))"
                )
                Text(
                    "Created \(activeVersion.createdAt.formatted(date: .abbreviated, time: .omitted)) • Updated \(activeVersion.updatedAt.formatted(date: .abbreviated, time: .shortened))"
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)

                if let warning = developVersionDependencyWarning(
                    for: activeVersion,
                    watermarkData: watermarkData
                ) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Version dependency warning: \(warning)")
                }
            } else {
                HStack(spacing: 5) {
                    Text("Main Edit, saved in the photo’s XMP")
                    if let catalog = developVersionCatalog,
                       !catalog.versions.isEmpty,
                       catalog.defaultVersionID == nil {
                        Text("• Default")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            if let warning = developVersionStorage?.portabilityWarning {
                Label(warning, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if let developVersionNotice {
                Label(developVersionNotice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            if let primaryTransitionNotice {
                Label(primaryTransitionNotice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            if developVersionCatalog?.activeVersionID == nil, let url = selectedImageURL,
               metadataViewModel.hasFailedPrimaryDevelop(for: url) {
                unsavedPrimaryDevelopActions(for: url)
            } else if developVersionCatalog?.activeVersionID == nil, let url = selectedImageURL,
                      let backup = restorableDevelopBackup {
                restorableDevelopBackupActions(for: url, backup: backup)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Develop version selector")
    }

    /// Recovery for a Main Edit whose save failed: redo the save against a fresh read, review and
    /// export it, or find its backup copy.
    private func unsavedPrimaryDevelopActions(for url: URL) -> some View {
        let backup = metadataViewModel.primaryDevelopBackupURL(for: url)
        return VStack(alignment: .leading, spacing: 4) {
            if primaryTransitionNotice == nil {
                Label("This photo's latest Develop edit isn't saved yet.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            if backup != nil {
                Text("A backup copy of the edit is kept, so you can leave Develop.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("Try Again", action: tryAgainPrimaryDevelop)
                    .disabled(isRetryingPrimaryDevelop)
                    .help("Read the photo again and save this edit on top of what's on disk now.")
                    .accessibilityIdentifier("develop.primary.tryAgain")
                Button("Review…") {
                    finishPrimaryDevelopControls()
                    do { try metadataViewModel.showPrimaryDevelopReview() }
                    catch { primaryTransitionNotice = error.localizedDescription }
                }
                .disabled(isRetryingPrimaryDevelop)
                .help("Review the unsaved edit to optionally export a recovery file or discard it.")
                .accessibilityIdentifier("develop.primary.review")
                if let backup {
                    Button("Show Backup") { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
                        .help(backup.path)
                        .accessibilityIdentifier("develop.primary.showBackup")
                }
                if isRetryingPrimaryDevelop { ProgressView().controlSize(.small) }
            }
            .controlSize(.small)
        }
    }

    /// A backup left by an earlier failed save (the app quit, or the edit was discarded in
    /// Review): put it back as an undoable edit, or let it go.
    private func restorableDevelopBackupActions(for url: URL, backup: URL) -> some View {
        let date = (try? backup.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return VStack(alignment: .leading, spacing: 4) {
            Label(date.map { String(localized: "A Develop edit from \($0.formatted(date: .abbreviated, time: .shortened)) wasn't saved, but a backup is kept.") }
                    ?? String(localized: "An earlier Develop edit wasn't saved, but a backup is kept."),
                  systemImage: "clock.arrow.circlepath")
                .font(.caption2)
                .foregroundStyle(.orange)
            if restorableDevelopBackupRecordsAnotherPhoto {
                Label("It was made for a different file with this name, so it may belong to another photo.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                Button("Restore Backup") { restoreDevelopBackup(backup, for: url) }
                    .help("Replace this photo's Develop settings with the backed-up edit and save it. You can undo this.")
                    .accessibilityIdentifier("develop.primary.restoreBackup")
                Button("Show Backup") { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
                    .help(backup.path)
                    .accessibilityIdentifier("develop.primary.showRestorableBackup")
                Button("Delete Backup", role: .destructive) {
                    pendingBackupToDelete = (backup, url)
                }
                .accessibilityIdentifier("develop.primary.deleteBackup")
            }
            .controlSize(.small)
        }
    }

    private func refreshRestorableDevelopBackup() {
        restorableDevelopBackup = selectedImageURL.flatMap {
            metadataViewModel.selectedURLs == [$0] ? metadataViewModel.restorablePrimaryDevelopBackup(for: $0) : nil
        }
        restorableDevelopBackupRecordsAnotherPhoto = restorableDevelopBackup.map { backup in
            selectedImageURL.map { metadataViewModel.primaryDevelopBackupRecordsAnotherPhoto(backup, for: $0) } ?? false
        } ?? false
    }

    private func restoreDevelopBackup(_ backup: URL, for url: URL) {
        guard isSelectedImageMetadataReady, selectedImageURL == url,
              developVersionCatalog?.activeVersionID == nil else { return }
        finishPrimaryDevelopControls()
        let settings: CameraRawSettings?
        do { settings = try metadataViewModel.adoptPrimaryDevelopBackup(backup, for: url) }
        catch { primaryTransitionNotice = error.localizedDescription; return }
        let current = metadataViewModel.editingMetadata.cameraRaw
        if DevelopUndoHistoryPolicy.reloadComparable(DevelopUndoHistoryPolicy.roundTripped(settings))
            == DevelopUndoHistoryPolicy.reloadComparable(DevelopUndoHistoryPolicy.roundTripped(current)) {
            // The photo already carries this edit (saved since, or by another app).
            metadataViewModel.deletePrimaryDevelopBackup(backup, for: url)
            refreshRestorableDevelopBackup()
            return
        }
        updateCameraRaw(actionName: String(localized: "Restore Backup")) { $0 = settings ?? CameraRawSettings() }
        restorableDevelopBackup = nil
        // Same write as Reset All: the restored record replaces the whole crs block, including
        // a JPEG's embedded one.
        commitDevelopReset()
        renderPreview()
    }

    private func tryAgainPrimaryDevelop() {
        guard !isRetryingPrimaryDevelop else { return }
        finishPrimaryDevelopControls()
        isRetryingPrimaryDevelop = true
        Task { @MainActor in
            defer { isRetryingPrimaryDevelop = false }
            do {
                try await metadataViewModel.tryAgainPrimaryDevelop()
                clearResolvedPrimaryTransitionNotice()
            } catch {
                primaryTransitionNotice = error.localizedDescription
            }
            // The editor was re-read and the edit re-applied; keep grid and preview in step.
            syncCameraRawToImageFile()
            renderPreview()
        }
    }

    private func developVersionDiagnostics(
        for version: DevelopNamedVersion,
        watermarkData: [UUID: Data]
    ) -> [DevelopVersionDependencyDiagnostic] {
        versionDiagnosticsMemo.diagnostics(
            for: version,
            libraryRevision: WatermarkStore.currentLibraryRevision,
            watermarkData: watermarkData
        )
    }

    private func developVersionMenuLabel(
        for version: DevelopNamedVersion,
        isDefault: Bool,
        watermarkData: [UUID: Data]
    ) -> String {
        let suffix: String
        let diagnostics = developVersionDiagnostics(for: version, watermarkData: watermarkData)
        if diagnostics.contains(where: { $0.status == .missing }) {
            suffix = " • " + String(localized: "Missing Watermark")
        } else if diagnostics.contains(where: { $0.status == .changed }) {
            suffix = " • " + String(localized: "Changed Watermark")
        } else if diagnostics.contains(where: { $0.status == .unsupported }) {
            suffix = " • " + String(localized: "Unsupported Dependency")
        } else {
            suffix = ""
        }
        return (isDefault ? String(localized: "\(version.name) (Default)") : version.name) + suffix
    }

    private func developVersionMenuIcon(
        for version: DevelopNamedVersion,
        isActive: Bool,
        watermarkData: [UUID: Data]
    ) -> String {
        let diagnostics = developVersionDiagnostics(for: version, watermarkData: watermarkData)
        return diagnostics.contains(where: { $0.status != .resolved })
            ? "exclamationmark.triangle.fill"
            : (isActive ? "checkmark" : "camera.filters")
    }

    private func developVersionDependencyWarning(
        for version: DevelopNamedVersion,
        watermarkData: [UUID: Data]
    ) -> String? {
        let diagnostics = developVersionDiagnostics(for: version, watermarkData: watermarkData)
        let missing = diagnostics.filter { $0.status == .missing }.count
        let changed = diagnostics.filter { $0.status == .changed }.count
        let unsupported = diagnostics.filter { $0.status == .unsupported }.count
        var parts: [String] = []
        if missing > 0 {
            parts.append(missing == 1 ? String(localized: "1 watermark is missing") : String(localized: "\(missing) watermarks are missing"))
        }
        if changed > 0 {
            parts.append(changed == 1 ? String(localized: "1 watermark has changed") : String(localized: "\(changed) watermarks have changed"))
        }
        if unsupported > 0 {
            parts.append(unsupported == 1 ? String(localized: "1 dependency is unsupported") : String(localized: "\(unsupported) dependencies are unsupported"))
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "; ") + ". " + String(localized: "Rendering may not match the saved version.")
    }

    private var cropInspectorControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Crop", systemImage: "crop")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Done") {
                    toggleCropControls()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: [])
                .help("Finish Crop (Return or C)")
            }

            Text("Drag the frame or its handles on the image. Hold Command for a free crop.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Aspect Ratio")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                cropAspectRatioButtonGrid
                    .onChange(of: cropAspectRatio) { _, newRatio in
                        // Both the inspector buttons and the compact toolbar picker share this
                        // selection. Observe it only on the always-present inspector so one
                        // change creates one undo step.
                        applyAspectRatioToCrop(newRatio)
                    }
            }

            cropRotationSliderRow

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Preview Zoom")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if abs(cropZoomScale - 1.0) > 0.01 {
                        Button {
                            resetCropZoom()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Reset preview zoom to 100%")
                        .accessibilityLabel("Reset preview zoom to 100%")
                    }
                    Spacer()
                    Text("\(Int((cropZoomScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                EditSlider(
                    value: cropZoomBinding,
                    range: 0.25...3.0,
                    step: 0.01,
                    // The slider's AppKit view consumes mouse-downs, so a SwiftUI tap gesture
                    // never sees the double-click; the slider reports it through onReset.
                    onReset: resetCropZoom,
                    label: String(localized: "Preview Zoom"),
                    valueText: { "\(Int(($0 * 100).rounded()))%" }
                )
                .frame(height: 20)
                .onChange(of: cropZoomScale) { _, _ in
                    lastCropZoomScale = cropZoomScale
                }
            }

            Divider()

            Button(role: .destructive) {
                resetCrop()
            } label: {
                Label("Reset Crop", systemImage: "arrow.counterclockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!isCropEnabled)
            .help("Clear the crop and return to the full image")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cropPreviewToolbar: some View {
        HStack(spacing: 10) {
            Label("Crop", systemImage: "crop")
                .font(.system(size: 11, weight: .semibold))

            Divider()
                .frame(height: 22)

            cropAspectRatioPicker
                .frame(width: 108)

            Image(systemName: "rotate.left")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            EditSlider(
                value: cropAngleBinding,
                range: -45...45,
                step: 0.01,
                onEditingChanged: { editing in
                    interactiveRender.setSliderInteraction(active: editing)
                    if !editing {
                        commitEditAdjustments()
                    }
                },
                onDragValueChanged: { value in
                    updateCropAngleDragPreview(value)
                },
                onReset: {
                    resetCropAngle()
                    commitEditAdjustments()
                },
                label: String(localized: "Straighten"),
                valueText: { signedDoubleString($0, precision: 1) + "°" }
            )
            .frame(width: 130, height: 20)
            .help("Straighten angle. Hold Option for precision; double-click to reset.")

            Text(signedDoubleString(displayCropAngle, precision: 1) + "°")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 43, alignment: .trailing)

            Divider()
                .frame(height: 22)

            Button {
                resetCrop()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!isCropEnabled)

            Button("Done") {
                toggleCropControls()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help("Finish Crop (Return or C)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }

    private var cropAspectRatioButtonGrid: some View {
        let adaptiveRatios: [CropAspectRatio] = [.free, .original]
        let fixedRatios = Array(CropAspectRatio.menuOrder.dropFirst(2))
        let fixedColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(adaptiveRatios) { ratio in
                    cropAspectRatioButton(for: ratio)
                }
            }

            LazyVGrid(columns: fixedColumns, spacing: 6) {
                ForEach(fixedRatios) { ratio in
                    cropAspectRatioButton(for: ratio)
                }
            }
        }
    }

    private func cropAspectRatioButton(for ratio: CropAspectRatio) -> some View {
        let isSelected = cropAspectRatio == ratio
        return Button {
            cropAspectRatio = ratio
        } label: {
            VStack(spacing: 4) {
                cropAspectRatioIcon(for: ratio, isSelected: isSelected)
                    .frame(width: 24, height: 22)
                Text(ratio.label)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.10),
                        lineWidth: isSelected ? 1.25 : 0.75
                    )
            )
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Aspect ratio \(ratio.label)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("develop.crop.aspectRatio.\(ratio.rawValue)")
    }

    @ViewBuilder
    private func cropAspectRatioIcon(for ratio: CropAspectRatio, isSelected: Bool) -> some View {
        let size = ratio.iconFrameSize(diagonal: 20.0, imageAspectRatio: sourceAspectRatio)
        let fillOpacity: Double = isSelected ? 0.22 : 0.08
        switch ratio {
        case .free:
            RoundedRectangle(cornerRadius: 2)
                .fill((isSelected ? Color.accentColor : Color.primary).opacity(isSelected ? 0.16 : 0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.75),
                            style: StrokeStyle(lineWidth: 1.35, dash: [3, 2])
                        )
                )
                .frame(width: size.width, height: size.height)
        case .original:
            ZStack {
                RoundedRectangle(cornerRadius: 2)
                    .fill((isSelected ? Color.accentColor : Color.primary).opacity(fillOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color.primary.opacity(0.75),
                                lineWidth: 1.35
                            )
                    )
                Image(systemName: "photo")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.8))
            }
            .frame(width: size.width, height: size.height)
        default:
            RoundedRectangle(cornerRadius: 2)
                .fill((isSelected ? Color.accentColor : Color.primary).opacity(fillOpacity))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.75),
                            lineWidth: 1.35
                        )
                )
                .frame(width: size.width, height: size.height)
        }
    }

    private var cropAspectRatioPicker: some View {
        Picker("Aspect Ratio", selection: Binding(
            get: { cropAspectRatio },
            set: { cropAspectRatio = $0 }
        )) {
            ForEach(CropAspectRatio.menuOrder) { ratio in
                Text(ratio.label).tag(ratio)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .help("Crop aspect ratio")
        .accessibilityLabel("Crop Aspect Ratio")
    }

    private var cropRotationSliderRow: some View {
        sliderRow(
            String(localized: "Straighten"),
            value: cropAngleBinding,
            range: -45...45,
            step: 0.01,
            formatter: { signedDoubleString($0, precision: 2) + "°" },
            settingsMutator: { [self] _, value in
                updateCropAngleDragPreview(value)
            },
            onReset: {
                resetCropAngle()
            }
        )
    }

    private var filmstrip: some View {
        // Refreshed on every evaluation (no observation, so it triggers nothing): the strip keeps
        // calling the current workspace's handlers without being rebuilt to receive them.
        filmstripActions.select = { url, modifiers in
            requestDevelopImageSelection(url, modifiers: modifiers)
        }
        filmstripActions.copySettings = { image in copyFilmstripSettings(from: image) }
        filmstripActions.pasteSettings = { url in pasteCopiedSettings(to: [url]) }
        filmstripActions.compare = { image in openDevelopComparison(with: image) }
        filmstripActions.applySettingsToSelection = { image in
            applyFilmstripSettingsFromImageToCurrentSelection(image)
        }
        return EditFilmstripView(
            browserViewModel: browserViewModel,
            workspaceInput: workspaceInput,
            actions: filmstripActions,
            selectedImageURL: selectedImageURL
        )
    }

    private func handleDevelopVersionImageChange(from oldURL: URL?, to newURL: URL?) {
        guard oldURL != newURL else { return }
        resetDevelopVersionState()
        loadDevelopVersionCatalog()
    }

    private func resetDevelopVersionState() {
        developVersionSession.reset()
        developVersionDialogs.reset()
    }

    private func loadDevelopVersionCatalog() {
        guard let image = selectedImage else {
            resetDevelopVersionState()
            return
        }

        developVersionSession.beginLoading(
            imageURL: image.url,
            orientation: image.exifOrientation
        ) {
            installLoadedDevelopVersionIfReady()
        }
    }

    /// Installs the persisted active named version only after the XMP-backed Primary buffer for
    /// this image has finished loading. That Primary snapshot remains in memory for lossless
    /// switching back without adding it to the JSON catalog.
    private func installLoadedDevelopVersionIfReady() {
        guard let installation = developVersionSession.loadedSettingsToInstallIfReady(
            metadataIsLoading: metadataViewModel.isLoading,
            selectedCount: metadataViewModel.selectedCount,
            metadataSelectedURL: metadataViewModel.selectedURLs.first,
            currentPrimarySettings: metadataViewModel.editingMetadata.cameraRaw
        ) else { return }
        installDevelopSettings(installation.settings)
    }

    private func installDevelopSettings(_ settings: CameraRawSettings?) {
        metadataViewModel.editingMetadata.cameraRaw = settings
        // Named-version changes belong to the JSON catalog, not the XMP-backed Primary record.
        metadataViewModel.hasChanges = false
        persistenceSession.removeAllUndoActions()
        selectedLayer = .global
        maskInteraction.stopBrushPainting()
        aiMaskSelection.cancelSelection()
        layerSession.cancelRename()
        draggingLayer = nil
        dropTargetLayer = nil
        resetCropZoom()
        syncCameraRawToImageFile()
        renderPreview()
        syncViewportToMetal()
        updateCleanFeedMirror(enabled: cleanFeedController.isEnabled)
    }

    private func beginDevelopVersionNameAction(_ action: DevelopVersionNameAction) {
        developVersionDialogs.beginNameAction(action, catalog: developVersionCatalog)
    }

    private func performDevelopVersionNameAction() {
        guard let (action, name) = developVersionDialogs.consumeNameAction() else { return }
        closeDevelopComparison()

        switch action {
        case .create:
            createDevelopVersion(name: name)
        case let .rename(id):
            renameDevelopVersion(id: id, name: name)
        case let .duplicate(id):
            duplicateDevelopVersion(id: id, name: name)
        }
    }

    private func createDevelopVersion(name: String) {
        performAfterPrimaryDevelopFlush { createDevelopVersionAfterPrimaryFlush(name: name) }
    }

    private func createDevelopVersionAfterPrimaryFlush(name: String) {
        guard var candidate = developVersionCatalog else { return }
        let settings = metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
        if candidate.activeVersionID == nil {
            primaryDevelopSettings = metadataViewModel.editingMetadata.cameraRaw
        }

        do {
            _ = try candidate.createVersion(
                name: name,
                settings: settings,
                watermarkDataProvider: watermarkStore.imageData(forAssetID:)
            )
        } catch {
            developVersionNotice = error.localizedDescription
            return
        }
        persistDevelopVersionCatalogAfterPrimaryFlush(candidate, settingsToInstall: nil, installsSettings: false)
    }

    private func duplicateDevelopVersion(id: UUID, name: String) {
        performAfterPrimaryDevelopFlush {
            guard var candidate = developVersionCatalog else { return }
            do {
                try developVersionSession.captureLiveEditorSettings(
                    metadataViewModel.editingMetadata.cameraRaw,
                    into: &candidate,
                    watermarkDataProvider: watermarkStore.imageData(forAssetID:)
                )
                _ = try candidate.duplicateVersion(id: id, name: name)
            } catch {
                developVersionNotice = error.localizedDescription
                return
            }
            persistDevelopVersionCatalogAfterPrimaryFlush(candidate, settingsToInstall: nil, installsSettings: false)
        }
    }

    private func renameDevelopVersion(id: UUID, name: String) {
        performAfterPrimaryDevelopFlush {
            guard var candidate = developVersionCatalog else { return }
            do {
                try developVersionSession.captureLiveEditorSettings(
                    metadataViewModel.editingMetadata.cameraRaw,
                    into: &candidate,
                    watermarkDataProvider: watermarkStore.imageData(forAssetID:)
                )
                try candidate.renameVersion(id: id, name: name)
            } catch {
                developVersionNotice = error.localizedDescription
                return
            }
            persistDevelopVersionCatalogAfterPrimaryFlush(candidate, settingsToInstall: nil, installsSettings: false)
        }
    }

    private func toggleDefaultDevelopVersion(_ id: UUID) {
        performAfterPrimaryDevelopFlush {
            guard var candidate = developVersionCatalog else { return }
            do {
                try developVersionSession.captureLiveEditorSettings(
                    metadataViewModel.editingMetadata.cameraRaw,
                    into: &candidate,
                    watermarkDataProvider: watermarkStore.imageData(forAssetID:)
                )
                try candidate.setDefaultVersion(candidate.defaultVersionID == id ? nil : id)
            } catch {
                developVersionNotice = error.localizedDescription
                return
            }
            persistDevelopVersionCatalogAfterPrimaryFlush(candidate, settingsToInstall: nil, installsSettings: false)
        }
    }

    private func clearDefaultDevelopVersion() {
        performAfterPrimaryDevelopFlush {
            guard var candidate = developVersionCatalog else { return }
            do {
                try developVersionSession.captureLiveEditorSettings(
                    metadataViewModel.editingMetadata.cameraRaw,
                    into: &candidate,
                    watermarkDataProvider: watermarkStore.imageData(forAssetID:)
                )
                try candidate.setDefaultVersion(nil)
            } catch {
                developVersionNotice = error.localizedDescription
                return
            }
            persistDevelopVersionCatalogAfterPrimaryFlush(candidate, settingsToInstall: nil, installsSettings: false)
        }
    }

    private func deleteDevelopVersion(id: UUID) {
        performAfterPrimaryDevelopFlush {
            closeDevelopComparison()
            guard var candidate = developVersionCatalog else { return }
            let wasActive = candidate.activeVersionID == id
            if !wasActive {
                do {
                    try developVersionSession.captureLiveEditorSettings(
                        metadataViewModel.editingMetadata.cameraRaw,
                        into: &candidate,
                        watermarkDataProvider: watermarkStore.imageData(forAssetID:)
                    )
                } catch {
                    developVersionNotice = error.localizedDescription
                    return
                }
            }
            guard candidate.deleteVersion(id: id) else { return }
            persistDevelopVersionCatalogAfterPrimaryFlush(
                candidate,
                settingsToInstall: wasActive ? primaryDevelopSettings : nil,
                installsSettings: wasActive
            )
        }
    }

    private var developVersionPromotionMessage: String {
        guard let id = developVersionDialogs.pendingPromotionID,
              let version = developVersionCatalog?.versions.first(where: { $0.id == id }),
              let imageURL = selectedImageURL else { return "" }

        let primarySummary = primaryDevelopSettings?.hasEffectiveEdits == true
            ? String(localized: "Develop adjustments")
            : String(localized: "No adjustments")
        let availableWatermarkIDs = Set(watermarkStore.allAssets().map(\.id))
        let diagnostics = version.snapshot.dependencyDiagnostics { id in
            guard availableWatermarkIDs.contains(id) else { return nil }
            return watermarkStore.imageData(forAssetID: id)
        }
        let unresolved = diagnostics.filter { $0.status != .resolved }.count
        let dependencyWarning = unresolved == 0
            ? ""
            : " " + (unresolved == 1
                ? String(localized: "Warning: 1 external dependency is missing or changed.")
                : String(localized: "Warning: \(unresolved) external dependency are missing or changed."))

        return String(localized: "\(version.name) (\(version.summary)) will replace the main edit (\(primarySummary)) of \(imageURL.lastPathComponent). The current main edit is kept first as a dated version, and the result is checked after saving. Other apps see only the main edit.") + dependencyWarning
    }

    private func promoteDevelopVersion(id: UUID) {
        performAfterPrimaryDevelopFlush { promoteDevelopVersionAfterPrimaryFlush(id: id) }
    }

    private func promoteDevelopVersionAfterPrimaryFlush(id: UUID) {
        guard !developVersionSession.hasTransition,
              let repository = developVersionSession.repository as? DevelopVersionCatalogRepository,
              let imageURL = selectedImageURL,
              var candidate = developVersionCatalog else { return }
        closeDevelopComparison()
        developVersionSession.cancelSave()

        let versionName = candidate.versions.first(where: { $0.id == id })?.name ?? String(localized: "Named version")
        let recoveryName = String(localized: "Main edit before promotion — \(Date().formatted(date: .abbreviated, time: .shortened))")
        let preparation: DevelopVersionPromotionPreparation
        do {
            preparation = try candidate.preparePromotion(
                of: id,
                currentSettings: metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings(),
                primarySettings: primaryDevelopSettings,
                recoveryName: recoveryName,
                watermarkDataProvider: watermarkStore.imageData(forAssetID:)
            )
        } catch {
            developVersionPersistenceState = .failed(error.localizedDescription)
            developVersionNotice = error.localizedDescription
            return
        }

        let service = DevelopVersionPromotionService(
            repository: repository,
            imageURL: imageURL,
            orientation: selectedImageOrientation
        )
        let sourceHash = preparation.catalog.source.sha256
        developVersionPersistenceState = .saving
        developVersionNotice = nil
        startDevelopTransition {
            do {
                let result = try await service.promote(preparation)
                guard !Task.isCancelled,
                      developVersionRevision?.sha256 == sourceHash,
                      selectedImageURL == imageURL else { return }
                developVersionCatalog = result.catalog
                developVersionStorage = result.storage
                primaryDevelopSettings = result.promotedSettings
                developVersionPersistenceState = .saved
                installDevelopSettings(result.promotedSettings)
                metadataViewModel.adoptPromotedPrimaryCameraRaw(
                    result.promotedSettings,
                    xmpSnapshot: result.xmpSnapshot,
                    for: imageURL
                )
                showCopyPasteFeedback(String(localized: "\(versionName) is now the main edit"))
            } catch is CancellationError {
                return
            } catch {
                guard developVersionRevision?.sha256 == sourceHash,
                      selectedImageURL == imageURL else { return }
                if let promotionError = error as? DevelopVersionPromotionError,
                   promotionError.recoveryCatalogWasSaved {
                    // The first catalog write is durable. Reflect that recovery snapshot locally
                    // even when a later XMP/read-back/finalization boundary fails.
                    developVersionCatalog = preparation.catalog
                    let actualPrimary = XMPSidecarService().loadDevelopSettings(for: imageURL)
                    primaryDevelopSettings = actualPrimary
                }
                developVersionPersistenceState = .failed(error.localizedDescription)
                developVersionNotice = error.localizedDescription
            }
        }
    }

    private func switchDevelopVersion(to targetID: UUID?) {
        performAfterPrimaryDevelopFlush { switchDevelopVersionAfterPrimaryFlush(to: targetID) }
    }

    private func switchDevelopVersionAfterPrimaryFlush(to targetID: UUID?) {
        guard targetID != developVersionCatalog?.activeVersionID,
              var candidate = developVersionCatalog else { return }
        closeDevelopComparison()

        developVersionSession.cancelSave()
        let currentSettings = metadataViewModel.editingMetadata.cameraRaw
        if candidate.activeVersionID == nil {
            primaryDevelopSettings = currentSettings
        }
        let targetSettings: CameraRawSettings?
        do {
            targetSettings = try candidate.prepareSwitch(
                to: targetID,
                savingCurrentSettings: currentSettings,
                primarySettings: primaryDevelopSettings,
                watermarkDataProvider: watermarkStore.imageData(forAssetID:)
            )
        } catch {
            developVersionNotice = error.localizedDescription
            return
        }

        // Persist both the flushed source version and the new active selection before changing
        // the editor. A write failure leaves the visible version untouched.
        persistDevelopVersionCatalogAfterPrimaryFlush(
            candidate,
            settingsToInstall: targetSettings,
            installsSettings: true
        )
    }

    private func persistDevelopVersionCatalogAfterPrimaryFlush(
        _ candidate: DevelopVersionCatalog,
        settingsToInstall: CameraRawSettings?,
        installsSettings: Bool
    ) {
        developVersionSession.persist(candidate) {
            if installsSettings {
                installDevelopSettings(settingsToInstall)
            } else {
                metadataViewModel.hasChanges = false
            }
        }
    }

    private func scheduleActiveDevelopVersionSave() {
        let didSchedule = developVersionSession.scheduleActiveSave(
            settings: metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings(),
            watermarkDataProvider: watermarkStore.imageData(forAssetID:)
        ) {
            metadataViewModel.hasChanges = false
        }
        if didSchedule {
            metadataViewModel.hasChanges = false
        }
    }

    private func flushActiveDevelopVersion(
        reason: DevelopVersionFlushReason
    ) async -> DevelopVersionFlushOutcome {
        finishPrimaryDevelopControls()
        while let pendingMultiSelectTask = multiSelectPersistenceTask {
            await pendingMultiSelectTask.value
            if multiSelectPersistenceTask == pendingMultiSelectTask {
                break
            }
        }
        // Leaving the photo or Develop accepts a failed edit that has a backup copy;
        // export and termination require a durable Primary write so stale disk XMP isn't used.
        do {
            try await DevelopPrimaryLifecycleCoordinator.shared.flush(
                allowingBackedUp: reason != .applicationTermination && reason != .export
            )
        }
        catch {
            let message = error.localizedDescription
            primaryTransitionNotice = message
            return .failed(message)
        }
        clearResolvedPrimaryTransitionNotice()
        return await developVersionSession.flushActive(
            reason: reason,
            settings: metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings(),
            watermarkDataProvider: watermarkStore.imageData(forAssetID:)
        ) {
            metadataViewModel.hasChanges = false
        }
    }

    /// Version actions can replace the Primary editor without leaving this view. They cross the
    /// same retained-intent boundary as navigation before preparing or installing another state.
    private func performAfterPrimaryDevelopFlush(_ action: @escaping @MainActor () -> Void) {
        guard !developVersionSession.hasTransition else { return }
        finishPrimaryDevelopControls()
        let imageURL = selectedImageURL
        let loadGeneration = metadataViewModel.metadataLoadGeneration
        let activeVersionID = developVersionCatalog?.activeVersionID
        let requestID = UUID()
        primaryTransitionRequestID = requestID
        Task { @MainActor in
            do {
                try await DevelopPrimaryLifecycleCoordinator.shared.flush()
                guard !Task.isCancelled, workspaceSession.isWorkspaceActive,
                      primaryTransitionRequestID == requestID,
                      !developVersionSession.hasTransition,
                      selectedImageURL == imageURL,
                      metadataViewModel.metadataLoadGeneration == loadGeneration,
                      developVersionCatalog?.activeVersionID == activeVersionID else { return }
                clearResolvedPrimaryTransitionNotice()
                action()
            } catch {
                guard workspaceSession.isWorkspaceActive, primaryTransitionRequestID == requestID,
                      selectedImageURL == imageURL else { return }
                primaryTransitionNotice = error.localizedDescription
            }
        }
    }

    private func clearResolvedPrimaryTransitionNotice() {
        // Primary recovery and saves do not own the named-version notice. Keep both failures
        // independent, and retain this one while another accepted or live Primary edit remains.
        guard !DevelopPrimaryLifecycleCoordinator.shared.hasPendingWork else { return }
        primaryTransitionNotice = nil
    }

    /// Pointer geometry is a live editor buffer. Copy both pieces before a lifecycle capture or
    /// recovery checkpoint; ending the crop session first would discard an unfinished drag.
    private func finishPrimaryDevelopControls() {
        EditSliderInteractionController.shared.flushPendingKeySteps()
        guard selectedImageURL == metadataViewModel.selectedURLs.first,
              metadataViewModel.selectedCount == 1, !metadataViewModel.isLoading else { return }
        let drag = cropSession.finishInteraction()
        applyCropDrag(region: drag.region, angle: drag.angle)
    }

    private var hasUncapturedPrimaryDevelopWork: Bool {
        developVersionCatalog?.activeVersionID == nil
            && (cropSession.dragRegion != nil || cropSession.dragAngle != nil
                || metadataViewModel.hasUncapturedPrimaryDevelopEdits(mode: .writeToXMPSidecar))
    }

    private func capturePrimaryDevelopForLifecycle() throws {
        guard developVersionCatalog?.activeVersionID == nil else { return }
        finishPrimaryDevelopControls()
        guard metadataViewModel.hasUncapturedPrimaryDevelopEdits(mode: .writeToXMPSidecar) else { return }
        schedulePrimaryMetadataCommit(mode: .writeToXMPSidecar)
        guard !metadataViewModel.hasUncapturedPrimaryDevelopEdits(mode: .writeToXMPSidecar) else {
            throw PrimaryDevelopWriteError(message: metadataViewModel.saveError
                ?? String(localized: "Couldn't hold on to your latest adjustment. Keep this photo open and try again."))
        }
    }

    private func requestDevelopImageSelection(
        _ imageURL: URL,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        guard !EditSliderInteractionController.shared.isDraggingAnySlider,
              !layerGeometryInteraction.isDraggingMask,
              !layerGeometryInteraction.isDraggingWatermark else {
            return
        }
        EditSliderInteractionController.shared.flushPendingKeySteps()
        guard !developVersionSession.hasTransition else {
            pendingDevelopNavigation = .select(imageURL, modifiers: modifiers)
            return
        }
        let oldSelectedIDs = browserViewModel.selectedImageIDs
        let oldAnchor = browserViewModel.lastClickedImageURL
        let visibleImages = browserViewModel.visibleImages
        let visibleIndex = browserViewModel.urlToVisibleIndex

        startDevelopTransition {
            let outcome = await flushActiveDevelopVersion(reason: .imageNavigation)
            guard !Task.isCancelled else { return }
            guard outcome == .succeeded else {
                // Explicitly retain both pieces of selection state. This also protects against
                // future callers that optimistically mutate selection before requesting a flush.
                browserViewModel.selectedImageIDs = oldSelectedIDs
                browserViewModel.lastClickedImageURL = oldAnchor
                return
            }

            if modifiers.contains(.command) {
                if browserViewModel.selectedImageIDs.contains(imageURL) {
                    browserViewModel.selectedImageIDs.remove(imageURL)
                } else {
                    browserViewModel.selectedImageIDs.insert(imageURL)
                }
            } else if modifiers.contains(.shift), let anchor = oldAnchor,
                      let anchorIndex = visibleIndex[anchor],
                      let imageIndex = visibleIndex[imageURL] {
                let range = min(anchorIndex, imageIndex)...max(anchorIndex, imageIndex)
                for index in range {
                    browserViewModel.selectedImageIDs.insert(visibleImages[index].url)
                }
            } else {
                browserViewModel.selectedImageIDs = [imageURL]
            }
            browserViewModel.lastClickedImageURL = imageURL
            filmstripKeyboardScrollTarget = imageURL
            isWorkspaceFocused = true
        }
    }

    private func requestAdjacentDevelopImage(forward: Bool) {
        guard !EditSliderInteractionController.shared.isDraggingAnySlider,
              !layerGeometryInteraction.isDraggingMask,
              !layerGeometryInteraction.isDraggingWatermark else {
            return
        }
        EditSliderInteractionController.shared.flushPendingKeySteps()
        guard !developVersionSession.hasTransition else {
            // Resolved against the selection the running transition leaves behind.
            pendingDevelopNavigation = .adjacent(forward: forward)
            return
        }
        guard let currentURL = selectedImageURL,
              let currentIndex = browserViewModel.urlToVisibleIndex[currentURL] else { return }
        let targetIndex = forward ? currentIndex + 1 : currentIndex - 1
        guard browserViewModel.visibleImages.indices.contains(targetIndex) else { return }
        requestDevelopImageSelection(browserViewModel.visibleImages[targetIndex].url)
    }

    private func requestEditWorkspaceExit() {
        guard !developVersionSession.hasTransition else {
            pendingDevelopNavigation = .exit
            return
        }
        startDevelopTransition {
            let outcome = await flushActiveDevelopVersion(reason: .workspaceExit)
            guard !Task.isCancelled else { return }
            if outcome == .succeeded {
                onExit()
            }
        }
    }

    /// Starts a version transition and, once it has ended, applies the latest navigation the
    /// user requested meanwhile instead of dropping it.
    private func startDevelopTransition(_ operation: @escaping @MainActor () async -> Void) {
        pendingDevelopNavigation = nil
        developVersionSession.startTransition {
            await operation()
            // The coordinator clears its transition right after this operation returns.
            Task { @MainActor in applyPendingDevelopNavigation() }
        }
    }

    private func applyPendingDevelopNavigation() {
        guard workspaceSession.isWorkspaceActive, !developVersionSession.hasTransition,
              let pending = pendingDevelopNavigation else { return }
        pendingDevelopNavigation = nil
        switch pending {
        case .select(let url, let modifiers):
            requestDevelopImageSelection(url, modifiers: modifiers)
        case .adjacent(let forward):
            requestAdjacentDevelopImage(forward: forward)
        case .comparisonFocus(let image):
            focusComparisonImage(image)
        case .exit:
            requestEditWorkspaceExit()
        }
    }

    private func handleEditWorkspaceDisappear() {
        // Retention belongs to the metadata owner, so an unexpected view teardown must capture
        // before transient geometry is cleared. Normal exits already crossed the async flush.
        do { try capturePrimaryDevelopForLifecycle() }
        catch { metadataViewModel.saveError = error.localizedDescription }
        primaryTransitionRequestID = UUID()
        primaryRecoveryReloadPending = false
        DevelopPrimaryLifecycleCoordinator.shared.unregisterEditor(ownerID: primaryEditorOwnerID)
        metadataViewModel.unregisterPrimaryDevelopRecoveryEditorBarrier(owner: primaryEditorOwnerID)
        DevelopUndoMenuRouter.shared.unregister(ownerID: primaryEditorOwnerID)
        KeyboardShortcutAlternateDispatcher.unregisterDevelopGestureOwner(primaryEditorOwnerID)
        exportSession.endWorkspaceSession()
        colorLUTImport.endImageSession()
        layerSession.endImageSession()
        layerGeometryInteraction.endImageSession()
        transientPreview.endImageSession()
        cropSession.endImageSession()
        whiteBalanceSession.endImageSession()
        cancelAutoDevelopDraft()
        watermarkLoadTask?.cancel()
        watermarkLoadTask = nil
        multiSelectAnchorLoadTask?.cancel()
        multiSelectAnchorLoadTask = nil
        maskInteraction.endImageSession()
        metalSession.endImageSession()
        developComparison.close()
        NSCursor.arrow.set()

        // Captured Primary work remains owned after this presentation disappears.
        syncCameraRawToImageFile()

        workspaceSession.endWorkspace()
        developVersionSession.reset()
        aiMaskSelection.endImageSession()
        previewSession.endImageSession()
        previewRender.endImageSession()

        // Tear down the clean-feed publication session; browse mode resumes driving the feed.
        cleanFeedPublication.endWorkspace(
            editorPipeline: metalPipeline,
            controller: cleanFeedController
        )

        metadataViewModel.isInEditView = false
        metadataViewModel.developAllowsExternalReload = nil
        lastScreenResRAWSource = nil
        activeRAWDecodeProfileForSource = nil
        metalSession.endWorkspace()
        scopeViewModel.stopMetalScopeContinuousRendering()
        scopeViewModel.detachMetalEditPipeline()
        interactiveRender.endWorkspace()
        workspaceInput.endWorkspace()

        // Proactively re-warm caches for every image whose develop settings changed this session,
        // so the return to the grid/loupe is instant and correct instead of catching up reactively
        // a beat later (which flashes a stale preview). `commitEditAdjustments` above already flushed
        // the current image's edit through `syncCameraRawToImageFile`, so it's in the set too.
        let editedURLs = persistenceSession.endWorkspace()
        guard !editedURLs.isEmpty else { return }

        // Snapshot settings + orientation off the MainActor model into plain values so the warm
        // tasks don't reach back into `browserViewModel.images`. `thumbSettings` keeps the raw
        // settings (thumbnails render SDR); `fsSettings` applies the loupe's HDR normalization so
        // warmed full-screen previews aren't SDR-clipped relative to the foreground render.
        var thumbSettings: [URL: CameraRawSettings] = [:]
        var fsSettings: [URL: CameraRawSettings] = [:]
        var orientationByURL: [URL: Int] = [:]
        let thumbnailService = browserViewModel.thumbnailService
        for url in editedURLs {
            guard let index = browserViewModel.validImageIndex(for: url) else { continue }
            let imageFile = browserViewModel.images[index]
            orientationByURL[url] = imageFile.exifOrientation
            guard let settings = imageFile.cameraRawSettings, !settings.isEmpty else { continue }
            thumbSettings[url] = settings
            var normalized = settings
            if imageFile.isNativeHDR, normalized.hdrEditMode == nil {
                normalized.hdrEditMode = 1
            }
            fsSettings[url] = normalized
        }

        // Regenerate grid thumbnails so the browser reflects the edits immediately.
        for (url, settings) in thumbSettings {
            let orientation = orientationByURL[url] ?? 1
            thumbnailService.invalidateEditedThumbnail(for: url)
            Task.detached(priority: .utility) {
                _ = await thumbnailService.renderEditedThumbnail(
                    for: url,
                    settings: settings,
                    exifOrientation: orientation
                )
            }
        }

        // Pre-warm the full-screen edited previews (loupe + grid full-screen cache). Screen-res
        // decode matches the loupe's own load path.
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let screenMaxPx = max(NSScreen.main?.frame.width ?? 3840, NSScreen.main?.frame.height ?? 2160) * screenScale
        let fsSettingsSnapshot = fsSettings
        let orientationSnapshot = orientationByURL
        // Nearest to the photo being left first: those are what the loupe shows next.
        let anchorIndex = selectedImageURL.flatMap { browserViewModel.urlToVisibleIndex[$0] } ?? 0
        let warmOrder = fsSettingsSnapshot.keys.sorted {
            abs((browserViewModel.urlToVisibleIndex[$0] ?? Int.max / 2) - anchorIndex)
                < abs((browserViewModel.urlToVisibleIndex[$1] ?? Int.max / 2) - anchorIndex)
        }
        browserViewModel.fullScreenImageCache.warmEditedPreviews(
            for: warmOrder,
            screenMaxPx: screenMaxPx,
            settingsForURL: { fsSettingsSnapshot[$0] },
            orientationForURL: { orientationSnapshot[$0] ?? 1 }
        )
    }

    private func handleEditWorkspaceAppear() {
        let revisionBeforeWatermarkLoad = WatermarkStore.currentLibraryRevision
        watermarkLoadTask?.cancel()
        watermarkLoadTask = Task {
            await watermarkStore.loadIfNeeded()
            guard !Task.isCancelled, metalSession.isWorkspaceActive else { return }
            let hasWatermarks = !(displayedCameraRaw?.watermarkLayers?.isEmpty ?? true)
            if WatermarkStore.currentLibraryRevision != revisionBeforeWatermarkLoad || hasWatermarks {
                renderPreview()
            }
        }
        persistenceSession.beginWorkspace()
        interactiveRender.beginWorkspace()
        exportSession.beginWorkspaceSession()
        workspaceInput.beginWorkspace()
        ensureSingleSelection()
        metalSession.beginWorkspace()
        if let pipeline = metalPipeline {
            scopeViewModel.metalEditPipeline = pipeline
            if scopeViewModel.metalScopePipeline == nil {
                // Build MetalScopePipeline off-main so opening Develop before the background
                // prewarm finishes never stalls the UI on scope shader compilation.
                Task { @MainActor in
                    let scopePipeline = await Task.detached(priority: .userInitiated) {
                        MetalScopePipeline(
                            device: MetalPreviewView.Coordinator.device,
                            commandQueue: MetalPreviewView.Coordinator.commandQueue
                        )
                    }.value
                    guard let scopePipeline, scopeViewModel.metalScopePipeline == nil else { return }
                    scopeViewModel.metalScopePipeline = scopePipeline
                    scopeViewModel.metalScopeCoordinator = MetalScopeView.Coordinator(scopePipeline: scopePipeline)
                    if metalSession.isWorkspaceActive {
                        scopeViewModel.refreshMetalSourceRevision()
                        renderPreview()
                    }
                }
            }
            scopeViewModel.refreshMetalSourceRevision()
        }
        cleanFeedPublication.beginWorkspace(controller: cleanFeedController)
        // Wire the clean-feed mirror only when the feed is actually enabled, so users
        // who never use it pay no overhead on the core edit path.
        updateCleanFeedMirror(enabled: cleanFeedController.isEnabled)

        updateGamutClipMode()
        metadataViewModel.isInEditView = true
        metadataViewModel.developAllowsExternalReload = { [self] in
            developVersionCatalog?.activeVersionID == nil && !hasUncapturedPrimaryDevelopWork
                && !interactiveRender.isSliderInteractionActive
        }
        DevelopPrimaryLifecycleCoordinator.shared.unregisterEditor(ownerID: primaryEditorOwnerID)
        metadataViewModel.unregisterPrimaryDevelopRecoveryEditorBarrier(owner: primaryEditorOwnerID)
        DevelopUndoMenuRouter.shared.unregister(ownerID: primaryEditorOwnerID)
        KeyboardShortcutAlternateDispatcher.unregisterDevelopGestureOwner(primaryEditorOwnerID)
        primaryEditorOwnerID = UUID()
        DevelopPrimaryLifecycleCoordinator.shared.registerEditor(ownerID: primaryEditorOwnerID,
            hasPendingWork: { hasUncapturedPrimaryDevelopWork },
            capture: { try capturePrimaryDevelopForLifecycle() })
        metadataViewModel.registerPrimaryDevelopRecoveryEditorBarrier(owner: primaryEditorOwnerID) {
            finishPrimaryDevelopControls()
        }
        workspaceSession.beginWorkspace(
            flushHandler: { reason in
                await flushActiveDevelopVersion(reason: reason)
            },
            activeVersionProvider: { url in
                guard selectedImageURL == url else { return nil }
                return developVersionCatalog?.activeVersionID
            }
        )
        // A photo already loaded on entry owns the history; only a later load of another
        // photo starts a fresh one (same-photo reloads keep Undo).
        undoHistoryImageURL = isSelectedImageMetadataReady ? selectedImageURL : nil
        undoHistorySettings = metadataViewModel.editingMetadata.cameraRaw
        undoHistoryReplacementGeneration = metadataViewModel.developSettingsReplacementGeneration
        loadDevelopVersionCatalog()
        editLog.info("[\(selectedImageURL?.lastPathComponent ?? "nil")] loadSelectedImagePreview triggered by: onAppear")
        loadSelectedImagePreview()
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [self] event in
            handleKeyEvent(event)
        }
        if let keyMonitor {
            workspaceInput.installKeyMonitor(keyMonitor) { NSEvent.removeMonitor($0) }
        }
        // Install scroll-wheel zoom here right after `workspaceInput.beginWorkspace()` so it
        // can never race with child `previewPane.onAppear` ordering and be discarded.
        let scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [self] event in
            guard keyboardWindow.admitsInput(in: event.window),
                  isCursorOverPreview else { return event }
            // Only handle direct scroll input, ignore momentum to avoid drift
            guard event.phase != [] || event.momentumPhase == [] else { return event }
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.01 else { return event }

            if showCropControls {
                let zoomFactor = EditZoomBehavior.cropScrollZoomFactor(forDelta: delta)
                let newScale = (cropZoomScale * zoomFactor).clamped(to: 0.25...3.0)
                cropZoomScale = newScale
                lastCropZoomScale = newScale
            } else {
                handleEditScrollZoom(delta: delta, event: event)
            }
            return nil
        }
        if let scrollMonitor {
            workspaceInput.installScrollMonitor(scrollMonitor) { NSEvent.removeMonitor($0) }
        }
        // ⌘D and ⌥V stay Develop's hold and paste gestures only where handleKeyEvent takes them.
        // The process-wide registry keeps this closure until disappear, so it holds only what
        // the check reads, not the whole view.
        KeyboardShortcutAlternateDispatcher.registerDevelopGestureOwner(primaryEditorOwnerID) {
            [workspaceInput, keyboardWindow, browserViewModel] event, chord in
            Self.ownsInput(in: event.window, workspaceInput: workspaceInput, keyboardWindow: keyboardWindow)
                && Self.takesDevelopGesture(chord, browserViewModel: browserViewModel)
        }
        // Edit ▸ Undo/Redo drive this history (with step names) while Develop owns input; the
        // menu falls back to the responder chain for text fields and other windows.
        DevelopUndoMenuRouter.shared.register(.init(
            ownerID: primaryEditorOwnerID,
            session: persistenceSession,
            window: { [self] in keyboardWindow.window },
            canRoute: { [self] in
                developOwnsInput(in: NSApp.keyWindow) && !isTextFieldActive()
            },
            perform: { [self] redo in
                // Same gate as the ⌘Z key handler: history belongs to the loaded photo or active multi-selection.
                guard isSelectedImageMetadataReady || isMultiImageDevelopEdit else { return }
                if redo { persistenceSession.redo() } else { persistenceSession.undo() }
            }
        ))
        // DaVinci Resolve-style grade copy: middle-click the hovered filmstrip thumbnail to
        // apply its develop settings to the current selection without changing that selection.
        let middleMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [self] event in
            guard keyboardWindow.admitsInput(in: event.window),
                  event.buttonNumber == 2,
                  let sourceURL = hoveredFilmstripURL,
                  let source = browserViewModel.images.first(where: { $0.url == sourceURL }) else {
                return event
            }
            applyFilmstripSettingsFromImageToCurrentSelection(source)
            return nil
        }
        if let middleMouseMonitor {
            workspaceInput.installMiddleMouseMonitor(middleMouseMonitor) { NSEvent.removeMonitor($0) }
        }
    }

    private func ensureSingleSelection() {
        if browserViewModel.selectedImageIDs.count == 1 { return }
        guard let fallback = browserViewModel.lastClickedImageURL ?? browserViewModel.visibleImages.first?.url else { return }
        browserViewModel.selectedImageIDs = [fallback]
        browserViewModel.lastClickedImageURL = fallback
    }

    private func ensureAtLeastOneSelected() {
        if !browserViewModel.selectedImageIDs.isEmpty { return }
        let preferredFirst = browserViewModel.visibleImages.first(where: { $0.isImageFile && !$0.isICloudDownloadPending })
            ?? browserViewModel.visibleImages.first
        let validAnchor = browserViewModel.lastClickedImageURL.flatMap {
            browserViewModel.validImageIndex(for: $0) != nil ? $0 : nil
        }
        guard let fallback = validAnchor ?? preferredFirst?.url else { return }
        browserViewModel.selectedImageIDs = [fallback]
        browserViewModel.lastClickedImageURL = fallback
    }

    /// Auto-enable HDR mode when no explicit `hdrEditMode` has been set in metadata.
    ///
    /// Priority order:
    /// 1. **XMP / embedded metadata** — if `hdrEditMode` was read from the file, it is
    ///    authoritative and this method is a no-op (`hdrEditMode != nil`).
    /// 2. **Native HDR** (PQ/HLG transfer function) — always auto-enables, even before
    ///    the async metadata load finishes, because the file's transfer function is
    ///    inherent to the image data.
    /// 3. **"Render RAW as HDR" preference** — only applied when `includeRawPreference`
    ///    is `true`, which should be after the metadata load has completed so that any
    ///    XMP `hdrEditMode` value takes precedence.
    ///
    /// - Parameter includeRawPreference: Pass `true` only after the metadata load has
    ///   finished (i.e. in the `metadataLoadGeneration` handler), so that XMP values
    ///   are already present and won't be overridden by the preference.
    private func autoEnableHDRIfNeeded(includeRawPreference: Bool = false) {
        guard let image = selectedImage, image.isNativeHDR,
              metadataViewModel.editingMetadata.cameraRaw?.hdrEditMode == nil else { return }

        // For RAW files, isNativeHDR may reflect the user's "Render RAW as HDR"
        // preference rather than the file's actual transfer function. Skip the
        // preference-based case when metadata hasn't loaded yet, so that XMP
        // values get a chance to take priority.
        if !includeRawPreference && SupportedImageFormats.isRaw(url: image.url) {
            return
        }
        let url = image.url
        editLog.info("[\(url.lastPathComponent)] Auto-enabling HDR mode for native HDR image")
        if metadataViewModel.editingMetadata.cameraRaw == nil {
            metadataViewModel.editingMetadata.cameraRaw = CameraRawSettings()
        }
        metadataViewModel.editingMetadata.cameraRaw?.hdrEditMode = 1
        // Propagate to ImageFile
        if let index = browserViewModel.validImageIndex(for: url) {
            if browserViewModel.images[index].cameraRawSettings == nil {
                browserViewModel.images[index].cameraRawSettings = CameraRawSettings()
            }
            browserViewModel.images[index].cameraRawSettings?.hdrEditMode = 1
        }
    }

    private func loadSelectedImagePreview() {
        let filename = selectedImageURL?.lastPathComponent ?? "nil"
        editLog.info("[\(filename)] loadSelectedImagePreview: resetting state, cancelling previous tasks")
        // Park the outgoing screen-res RAW texture back into the speculative cache BEFORE
        // `metalSession.beginImageSession` clears `sourceTexture`, so stepping back (`B → A`)
        // is an instant GPU hit and adjacent precache doesn't immediately re-decode `prev`.
        if let outgoing = lastScreenResRAWSource,
           outgoing.url != selectedImageURL,
           !isEditFullResLoaded,
           let pipeline = metalPipeline,
           pipeline.hasSourceTexture {
            pipeline.parkCurrentSourceInSpeculativeCache(
                for: outgoing.url,
                neutralTemperature: outgoing.neutralTemperature,
                neutralTint: outgoing.neutralTint,
                exifOrientation: outgoing.orientation,
                decodeMaxPixelSize: outgoing.maxPixelSize,
                rawDecodeProfile: outgoing.decodeProfile
            )
        }
        lastScreenResRAWSource = nil
        activeRAWDecodeProfileForSource = nil
        persistenceSession.beginImageSession(selectedImageURL)
        colorLUTImport.beginImageSession(selectedImageURL)
        layerSession.beginImageSession(selectedImageURL)
        layerGeometryInteraction.beginImageSession(selectedImageURL)
        transientPreview.beginImageSession(selectedImageURL)
        previewSession.beginImageSession(
            selectedImageURL,
            orientation: selectedImageURL == nil ? nil : selectedImageOrientation
        )
        metalSession.beginImageSession(previewSession.sessionGeneration)
        scopeViewModel.refreshMetalSourceRevision()
        previewRender.beginImageSession()
        interactiveRender.beginImageSession()
        whiteBalanceSession.beginImageSession(selectedImageURL)
        cancelAutoDevelopDraft()
        aiMaskSelection.beginImageSession(selectedImageURL)
        maskInteraction.beginImageSession(selectedImageURL)
        cropSession.beginImageSession(selectedImageURL, isCropEnabled: isCropEnabled)
        resetEditZoom()
        guard let selectedImageURL else {
            editLog.info("[nil] loadSelectedImagePreview: no selectedImageURL, returning")
            return
        }

        autoEnableHDRIfNeeded()

        let previewMaxPixelSize = previewWorkingMaxPixelSize
        let isRaw = SupportedImageFormats.isRaw(url: selectedImageURL)

        // The file's baked-in orientation can differ from the in-memory orientation:
        // C2PA images can't be modified, and rotation writes the new tag to the file
        // asynchronously. Each decode below computes its own corrective rotation from
        // the orientation of the bytes it actually decoded — a single upfront read can
        // race the pending write (Phase 2 decodes seconds later) and over-rotate.
        let targetOrientation = selectedImageOrientation
        let previewSessionGeneration = previewSession.sessionGeneration
        // The preview-session owner recorded this image/orientation before reset so a later
        // in-app rotation can rotate the retained source in place instead of re-decoding.

        // Synchronous fast path BEFORE spawning `previewTask`:
        // - For a precached RAW texture hit, promote the exact screen-res texture right now
        //   so Frame 1 mounts `MetalPreviewView` directly without flashing a spinner.
        // - Otherwise, seed Frame 0 synchronously from the already-cached browser thumbnail
        //   so `MetalPreviewView` mounts on Frame 1 with pixels immediately.
        // Always prefer the uncropped original thumbnail when crop or Before mode is active so
        // Frame 0 never double-crops an already-cropped edited grid thumbnail.
        let preferOriginalThumbnail = isCropEnabled
            || showCropControls
            || isShowingBefore
            || selectedImage?.hasCropEdits == true
        let cachedBrowserThumbnail = browserViewModel.thumbnailService.thumbnail(
            for: selectedImageURL,
            preferOriginal: preferOriginalThumbnail
        )
        let rawDecodeProfile = resolvedRAWDecodeProfile(
            for: activeCameraRaw ?? selectedImage?.cameraRawSettings
        )
        if isRaw {
            activeRAWDecodeProfileForSource = rawDecodeProfile
        }
        if isRaw,
           let pipeline = metalPipeline,
           let cachedWB = pipeline.applyCachedTexture(
               for: selectedImageURL,
               exifOrientation: targetOrientation,
               decodeMaxPixelSize: previewMaxPixelSize,
               rawDecodeProfile: rawDecodeProfile
           ) {
            lastScreenResRAWSource = (
                url: selectedImageURL,
                orientation: targetOrientation,
                maxPixelSize: previewMaxPixelSize,
                neutralTemperature: cachedWB.neutralTemperature,
                neutralTint: cachedWB.neutralTint,
                decodeProfile: rawDecodeProfile
            )
            if whiteBalanceSession.publishAsShotNeutral(
                temperature: cachedWB.neutralTemperature,
                tint: cachedWB.neutralTint,
                for: selectedImageURL
            ) {
                pipeline.asShotTemperature = Double(cachedWB.neutralTemperature)
                pipeline.asShotTint = Double(cachedWB.neutralTint)
            }
            if let cachedBrowserThumbnail {
                _ = previewSession.publishSource(
                    image: cachedBrowserThumbnail,
                    ciImage: nil,
                    for: selectedImageURL,
                    sessionGeneration: previewSessionGeneration
                )
            }
            isPreviewSourcePlaceholder = false
            syncViewportToMetal()
            renderPreview()
            isLoadingPreview = false
            editLog.info("[\(filename)] Phase 1+2: skipped (precached screen-res texture promoted synchronously)")
            precacheAdjacentRAWTextures(currentURL: selectedImageURL, pipeline: pipeline)
            previewTask = Task {
                guard !Task.isCancelled else { return }
                guard await publishSourceReadback(
                    from: pipeline,
                    fallback: nil,
                    for: selectedImageURL,
                    sessionGeneration: previewSessionGeneration,
                    maxPixelSize: previewMaxPixelSize
                ) else { return }
                syncViewportToMetal()
                renderPreview()
                loadFullResEditTextureIfNeeded()
            }
            return
        }

        isPreviewSourcePlaceholder = true
        if let cachedBrowserThumbnail,
           let cgThumb = cachedBrowserThumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            _ = previewSession.publishSource(
                image: cachedBrowserThumbnail,
                ciImage: CIImage(cgImage: cgThumb),
                for: selectedImageURL,
                sessionGeneration: previewSessionGeneration
            )
            syncViewportToMetal()
        }

        isLoadingPreview = true
        editLog.info("[\(filename)] loadSelectedImagePreview: starting previewTask (isRaw=\(isRaw), maxPx=\(Int(previewMaxPixelSize)), targetOrientation=\(targetOrientation))")

        previewTask = Task {
            // Guarantee the loading spinner clears on every early exit (cancelled decode,
            // failed Metal upload, iCloud/video item) unless a newer session took over.
            defer {
                previewSession.finishPreviewLoad(sessionGeneration: previewSessionGeneration)
            }
            guard !Task.isCancelled else {
                editLog.info("[\(filename)] previewTask: cancelled before start")
                return
            }

            if isRaw {
                // RAW two-phase load: embedded JPEG preview (instant), then a
                // CIRAWFilter decode at screen resolution (not full sensor — that
                // wasted seconds demosaicing 45MP for a ~5MP display). Full-res is
                // loaded lazily on zoom via loadFullResEditTextureIfNeeded().

                // Phase 1: Extract embedded JPEG preview from RAW container (no RAW decode).
                // Oriented to the in-memory target inside the task — see orientedToTarget.
                let phase1Start = ContinuousClock.now
                let quickPreview = await DevelopSourceDecodeService.shared.loadEmbeddedRAWPreview(
                    from: selectedImageURL,
                    targetOrientation: targetOrientation
                )
                let phase1Elapsed = ContinuousClock.now - phase1Start

                guard !Task.isCancelled else {
                    editLog.info("[\(filename)] Phase 1: cancelled after \(phase1Elapsed)")
                    return
                }

                // Thumbnail fallback needs no correction either — thumbnails are
                // kept rotated to match the in-memory orientation.
                if let quickPreview, let image = quickPreview.image {
                    editLog.info("[\(filename)] Phase 1: embedded preview in \(phase1Elapsed) (\(image.size.width)x\(image.size.height))")
                    guard previewSession.publishSource(
                        image: image,
                        ciImage: quickPreview.ciImage,
                        for: selectedImageURL,
                        sessionGeneration: previewSessionGeneration
                    ) else { return }
                } else {
                    editLog.info("[\(filename)] Phase 1: no embedded preview, falling back to thumbnail")
                    let thumbnail = await browserViewModel.thumbnailService.loadThumbnail(for: selectedImageURL)
                    guard !Task.isCancelled else {
                        editLog.info("[\(filename)] Phase 1: cancelled during thumbnail fallback")
                        return
                    }
                    guard previewSession.publishSource(
                        image: thumbnail,
                        ciImage: thumbnail?.tiffRepresentation.flatMap { CIImage(data: $0) },
                        for: selectedImageURL,
                        sessionGeneration: previewSessionGeneration
                    ) else { return }
                }

                // Sync viewport before Metal upload so the CIImage fallback path
                // (used while the texture upload is in flight) letterboxes correctly
                // instead of stretching the preview to fill the drawable.
                syncViewportToMetal()

                // Overlap Phase 2 CIRAWFilter decode with Phase 1's Metal texture upload so the
                // RAW demosaic starts immediately instead of waiting for the Phase 1 GPU sync.
                let phase2Start = ContinuousClock.now
                let hasMetalPipeline = metalPipeline != nil
                async let overlappedPhase2RAW: FullScreenImageCache.RAWDecodeResult? = {
                    guard hasMetalPipeline else { return nil }
                    return await DevelopSourceDecodeService.shared.loadRAW(
                        from: selectedImageURL,
                        maxPixelSize: previewMaxPixelSize,
                        targetOrientation: targetOrientation,
                        decodeProfile: rawDecodeProfile
                    )
                }()

                if let ci = sourceCIImage, let pipeline = metalPipeline {
                    // Upload Phase 1 preview to Metal for immediate interactive editing
                    // (mirrors non-RAW path so WB/tonal adjustments render as soon as
                    // metadata loads, even before the full RAW decode completes).
                    // sourceCIImage is already target-oriented — no correction here.
                    let didPublishTexture = await Task.detached(priority: .userInitiated) {
                        pipeline.uploadSourceImage(
                            ci,
                            exifOrientation: targetOrientation,
                            sessionGeneration: previewSessionGeneration
                        )
                    }.value
                    guard didPublishTexture, !Task.isCancelled else {
                        editLog.info("[\(filename)] Phase 1: cancelled during Metal upload")
                        return
                    }
                }
                syncViewportToMetal()
                renderPreview()
                isLoadingPreview = false

                isDecodingFullResolution = true
                // A failed or abandoned upload must not leave the inspector disabled.
                defer {
                    previewSession.finishFullResolutionDecode(sessionGeneration: previewSessionGeneration)
                }

                // Phase 2: CIRAWFilter decode at screen resolution → Metal texture.
                // After upload, the retained CI source is read back from that texture, which
                // releases the heavyweight CIRAWFilter pipeline (~260MB per instance).
                if let pipeline = metalPipeline {
                    editLog.info("[\(filename)] Phase 2: awaiting overlapped decode")

                    let rawResult = await overlappedPhase2RAW
                    let rawCIImage = rawResult?.image
                    let decodeElapsed = ContinuousClock.now - phase2Start

                    if let rawResult,
                       whiteBalanceSession.publishAsShotNeutral(
                           temperature: rawResult.neutralTemperature,
                           tint: rawResult.neutralTint,
                           for: selectedImageURL
                       ) {
                        // Propagate to Metal pipeline so WB adjustments are relative to as-shot
                        if let pipeline = metalPipeline {
                            pipeline.asShotTemperature = Double(rawResult.neutralTemperature)
                            pipeline.asShotTint = Double(rawResult.neutralTint)
                        }
                    }

                    guard !Task.isCancelled else {
                        editLog.info("[\(filename)] Phase 2: cancelled after decode (\(decodeElapsed))")
                        return
                    }
                    editLog.info("[\(filename)] Phase 2: decoded in \(decodeElapsed) (result=\(rawCIImage != nil))")

                    // The system RAW decoder can't read this file: the embedded preview stays
                    // the edit (and export) source. Flag it for the persistent notice.
                    unsupportedRAWPreviewURL = rawCIImage == nil ? selectedImageURL : nil
                    if let rawCIImage {
                        let uploadStart = ContinuousClock.now
                        // Already target-oriented from the decode task.
                        let didPublishTexture = await Task.detached(priority: .userInitiated) {
                            pipeline.uploadSourceImage(
                                rawCIImage,
                                exifOrientation: targetOrientation,
                                sessionGeneration: previewSessionGeneration
                            )
                        }.value
                        let uploadElapsed = ContinuousClock.now - uploadStart
                        guard didPublishTexture, !Task.isCancelled else {
                            editLog.info("[\(filename)] Phase 2: cancelled after upload (\(uploadElapsed))")
                            return
                        }
                        if let rawResult {
                            lastScreenResRAWSource = (
                                url: selectedImageURL,
                                orientation: targetOrientation,
                                maxPixelSize: previewMaxPixelSize,
                                neutralTemperature: rawResult.neutralTemperature,
                                neutralTint: rawResult.neutralTint,
                                decodeProfile: rawDecodeProfile
                            )
                        }
                        editLog.info("[\(filename)] Phase 2: texture uploaded in \(uploadElapsed)")
                        // Eagerly update Metal params before state changes — setting
                        // isDecodingFullResolution triggers SwiftUI re-eval → setNeedsDisplay,
                        // which would otherwise draw the new flat RAW texture with stale params.
                        syncViewportToMetal()
                        renderPreview()
                    }
                    isDecodingFullResolution = false

                    // Pre-cache adjacent RAW images at screen resolution for instant navigation.
                    // Started as soon as this image's decode is done, not after materialization.
                    precacheAdjacentRAWTextures(
                        currentURL: selectedImageURL,
                        pipeline: pipeline
                    )

                    // Replace the retained CI source with a CPU readback of the texture just
                    // uploaded — the same flat screen-res pixels — instead of rendering the
                    // CIRAWFilter graph a second time. sourceCIImage feeds the WB eyedropper,
                    // AI masks, comparison and the CPU scope fallback.
                    if let rawCIImage {
                        guard await publishSourceReadback(
                            from: pipeline,
                            fallback: rawCIImage,
                            for: selectedImageURL,
                            sessionGeneration: previewSessionGeneration,
                            maxPixelSize: previewMaxPixelSize
                        ) else { return }
                    }
                    isPreviewSourcePlaceholder = false
                    let totalPhase2 = ContinuousClock.now - phase2Start
                    editLog.info("[\(filename)] Phase 2: complete in \(totalPhase2), hasTexture=\(pipeline.hasSourceTexture)")
                    syncViewportToMetal()
                    renderPreview()

                    // If the user already zoomed in while Phase 2 was decoding, upgrade
                    // the now-current screen-res texture to full resolution.
                    loadFullResEditTextureIfNeeded()
                }
            } else {
                // Non-RAW load (Frame 0 already seeded synchronously above when cached):
                // Phase 1: Decode at screen resolution → Metal texture for display and editing.
                // Full resolution is decoded lazily on zoom (loadFullResEditTextureIfNeeded),
                // so a 45 MP JPEG no longer pins a ~480 MB mipmapped rgba16F texture.

                // Phase 1: HDR-preserving path (keeps float values >1.0 for HEIC-HLG, AVIF, JXL).
                // Falls back to SDR CGImageSource path for formats CIImage can't decode.
                let phase1Start = ContinuousClock.now
                // Oriented to the in-memory target inside the task — see orientedToTarget.
                let previewSource = await DevelopSourceDecodeService.shared.loadNonRAWPreview(
                    from: selectedImageURL,
                    maxPixelSize: previewMaxPixelSize,
                    targetOrientation: targetOrientation
                )
                let phase1Elapsed = ContinuousClock.now - phase1Start

                guard !Task.isCancelled else { return }

                let hasDecodedPreview = previewSource?.ciImage != nil || previewSource?.image != nil
                if let previewSource, hasDecodedPreview {
                    let cardImage = previewSource.image ?? cachedBrowserThumbnail
                    guard previewSession.publishSource(
                        image: cardImage,
                        ciImage: previewSource.ciImage,
                        for: selectedImageURL,
                        sessionGeneration: previewSessionGeneration
                    ) else { return }
                    let dims = previewSource.ciImage?.extent.size ?? previewSource.image?.size ?? .zero
                    editLog.info("[\(filename)] Phase 1: preview in \(phase1Elapsed) (\(Int(dims.width))x\(Int(dims.height)))")
                } else {
                    let thumbnail: NSImage?
                    if let cachedBrowserThumbnail {
                        thumbnail = cachedBrowserThumbnail
                    } else {
                        thumbnail = await browserViewModel.thumbnailService.loadThumbnail(for: selectedImageURL)
                    }
                    guard !Task.isCancelled else { return }
                    guard previewSession.publishSource(
                        image: thumbnail,
                        ciImage: thumbnail?.tiffRepresentation.flatMap { CIImage(data: $0) },
                        for: selectedImageURL,
                        sessionGeneration: previewSessionGeneration
                    ) else { return }
                    editLog.info("[\(filename)] Phase 1: thumbnail fallback in \(phase1Elapsed)")
                }

                // Upload Phase 1 preview to Metal for immediate interactive editing.
                // sourceCIImage is already target-oriented — no correction here.
                if let ci = sourceCIImage, let pipeline = metalPipeline {
                    let didPublishTexture = await Task.detached(priority: .userInitiated) {
                        pipeline.uploadSourceImage(
                            ci,
                            exifOrientation: targetOrientation,
                            sessionGeneration: previewSessionGeneration
                        )
                    }.value
                    guard didPublishTexture, !Task.isCancelled else { return }
                    syncViewportToMetal()
                }

                if hasDecodedPreview {
                    isPreviewSourcePlaceholder = false
                }
                renderPreview()
                isLoadingPreview = false

                guard let pipeline = metalPipeline else { return }

                // Like RAW, the editing texture stays at screen resolution; zooming past fit
                // upgrades it via loadFullResEditTextureIfNeeded(). The Phase 1 decode above
                // is already that screen-res source. Only a thumbnail fallback needs a full
                // decode — and that one is uploaded at screen resolution too.
                if !hasDecodedPreview {
                    isDecodingFullResolution = true
                    // A failed or abandoned upload must not leave the inspector disabled.
                    defer {
                        previewSession.finishFullResolutionDecode(sessionGeneration: previewSessionGeneration)
                    }
                    let phase2Start = ContinuousClock.now
                    // Oriented to the in-memory target inside the task — see orientedToTarget.
                    let fullRes = await DevelopSourceDecodeService.shared.loadNonRAWFullResolution(
                        from: selectedImageURL,
                        targetOrientation: targetOrientation
                    )
                    guard !Task.isCancelled else { return }
                    if let fullRes {
                        let screenRes = FullScreenImageCache.downsample(
                            fullRes,
                            maxPixelSize: previewMaxPixelSize
                        )
                        let didPublishTexture = await Task.detached(priority: .userInitiated) {
                            pipeline.uploadSourceImage(
                                screenRes,
                                exifOrientation: targetOrientation,
                                sessionGeneration: previewSessionGeneration
                            )
                        }.value
                        guard didPublishTexture, !Task.isCancelled else { return }
                        editLog.info("[\(filename)] Phase 2: decoded + uploaded after thumbnail fallback in \(ContinuousClock.now - phase2Start)")
                    }
                    isDecodingFullResolution = false
                }

                // Replace the lazy file-backed CI graph with a CPU readback of the uploaded
                // texture, so scope/eyedropper/AI-mask reads don't re-decode the file.
                guard await publishSourceReadback(
                    from: pipeline,
                    fallback: nil,
                    for: selectedImageURL,
                    sessionGeneration: previewSessionGeneration,
                    maxPixelSize: previewMaxPixelSize
                ) else { return }
                isPreviewSourcePlaceholder = false
                syncViewportToMetal()
                renderPreview()

                // If the user already zoomed in while the source loaded, upgrade now.
                loadFullResEditTextureIfNeeded()
            }
        }
    }

    /// Pre-cache Metal textures for the adjacent RAW images in the user's travel direction.
    /// Uses screen-resolution decode to limit memory (~50MB per texture vs ~260MB at full res).
    /// Runs at low priority so it doesn't compete with the current image's decode.
    private func precacheAdjacentRAWTextures(
        currentURL: URL,
        pipeline: MetalLivePreviewPipeline
    ) {
        let images = browserViewModel.visibleImages
        guard let currentIndex = browserViewModel.urlToVisibleIndex[currentURL] else { return }
        let movingForward = lastNavigatedVisibleIndex.map { currentIndex >= $0 } ?? true
        lastNavigatedVisibleIndex = currentIndex

        let screenMaxPx = previewWorkingMaxPixelSize
        var candidateIndices: [Int] = []
        if movingForward {
            if currentIndex < images.count - 1 { candidateIndices.append(currentIndex + 1) }
            if currentIndex > 0 { candidateIndices.append(currentIndex - 1) }
        } else {
            if currentIndex > 0 { candidateIndices.append(currentIndex - 1) }
            if currentIndex < images.count - 1 { candidateIndices.append(currentIndex + 1) }
        }

        // RAW decode is HDR-state independent (always full EDR headroom), so precached
        // textures stay valid regardless of each neighbor's HDR edit mode. Skip neighbors
        // already parked or cached at the matching orientation & size.
        var adjacentRAWs: [(url: URL, targetOrientation: Int, decodeProfile: RAWDecodeProfile)] = []
        for idx in candidateIndices {
            let neighbor = images[idx]
            let neighborProfile = resolvedRAWDecodeProfile(for: neighbor.cameraRawSettings)
            guard SupportedImageFormats.isRaw(url: neighbor.url),
                  !pipeline.hasCachedTexture(
                      for: neighbor.url,
                      exifOrientation: neighbor.exifOrientation,
                      decodeMaxPixelSize: screenMaxPx,
                      rawDecodeProfile: neighborProfile
                  ) else { continue }
            adjacentRAWs.append((neighbor.url, neighbor.exifOrientation, neighborProfile))
        }

        guard !adjacentRAWs.isEmpty else { return }
        editLog.info("[\(currentURL.lastPathComponent)] precacheAdjacent: \(adjacentRAWs.map(\.url.lastPathComponent)) at \(Int(screenMaxPx))px")

        adjacentRAWPrecacheTask?.cancel()
        adjacentRAWPrecacheTask = Task.detached(priority: .background) {
            for (url, neighborOrientation, neighborProfile) in adjacentRAWs {
                guard !Task.isCancelled else {
                    editLog.info("[\(url.lastPathComponent)] precache: cancelled")
                    return
                }
                let start = ContinuousClock.now
                // Same flat screen-res CIRAWFilter decode as Phase 2, tagged with its
                // orientation, size, and RAW decode profile so navigation promotes it
                // only when it is interchangeable with the foreground decode.
                let stored = await DevelopSourceDecodeService.shared.precacheRAWTexture(
                    for: url,
                    targetOrientation: neighborOrientation,
                    maxPixelSize: screenMaxPx,
                    decodeProfile: neighborProfile,
                    into: pipeline
                )
                let elapsed = ContinuousClock.now - start
                editLog.info("[\(url.lastPathComponent)] precache: \(stored ? "done" : "skipped") in \(elapsed)")
            }
        }
    }

    private func resolvedRAWDecodeProfile(for settings: CameraRawSettings?) -> RAWDecodeProfile {
        settings?.rawDecodeProfile ?? settingsViewModel.rawDecodeProfile
    }

    private var effectiveCurrentRAWDecodeProfile: RAWDecodeProfile {
        resolvedRAWDecodeProfile(for: activeCameraRaw ?? selectedImage?.cameraRawSettings)
    }

    /// Re-decodes the currently displayed RAW source texture in place when the image's effective
    /// RAW decode profile changes (per-image override, undo/redo, sidecar load, or global Settings).
    /// Keeps the current texture visible until the replacement uploads so there is no flash.
    private func reloadCurrentRAWSourceForDecodeProfileChange(targetProfile: RAWDecodeProfile) {
        guard let url = selectedImageURL,
              SupportedImageFormats.isRaw(url: url),
              let pipeline = metalPipeline else { return }
        activeRAWDecodeProfileForSource = targetProfile
        lastScreenResRAWSource = nil
        pipeline.discardSpeculativeTexture(for: url)
        isEditFullResLoaded = false
        editFullResTask?.cancel()
        editFullResTask = nil
        previewTask?.cancel()

        let previewMaxPixelSize = previewWorkingMaxPixelSize
        let targetOrientation = selectedImageOrientation
        let previewSessionGeneration = previewSession.sessionGeneration
        let filename = url.lastPathComponent
        isDecodingFullResolution = true
        editLog.info("[\(filename)] RAW decode profile changed to \(targetProfile.rawValue); reloading source in place")

        previewTask = Task {
            defer {
                previewSession.finishFullResolutionDecode(sessionGeneration: previewSessionGeneration)
                previewSession.finishPreviewLoad(sessionGeneration: previewSessionGeneration)
            }
            guard !Task.isCancelled else { return }
            let rawResult = await DevelopSourceDecodeService.shared.loadRAW(
                from: url,
                maxPixelSize: previewMaxPixelSize,
                targetOrientation: targetOrientation,
                decodeProfile: targetProfile
            )
            guard !Task.isCancelled, selectedImageURL == url else { return }
            if let rawResult,
               whiteBalanceSession.publishAsShotNeutral(
                   temperature: rawResult.neutralTemperature,
                   tint: rawResult.neutralTint,
                   for: url
               ) {
                pipeline.asShotTemperature = Double(rawResult.neutralTemperature)
                pipeline.asShotTint = Double(rawResult.neutralTint)
            }
            unsupportedRAWPreviewURL = rawResult == nil ? url : nil
            guard let rawResult else { return }
            let rawCIImage = rawResult.image
            let didPublishTexture = await Task.detached(priority: .userInitiated) {
                pipeline.uploadSourceImage(
                    rawCIImage,
                    exifOrientation: targetOrientation,
                    sessionGeneration: previewSessionGeneration
                )
            }.value
            guard didPublishTexture, !Task.isCancelled, selectedImageURL == url else { return }
            lastScreenResRAWSource = (
                url: url,
                orientation: targetOrientation,
                maxPixelSize: previewMaxPixelSize,
                neutralTemperature: rawResult.neutralTemperature,
                neutralTint: rawResult.neutralTint,
                decodeProfile: targetProfile
            )
            syncViewportToMetal()
            renderPreview()
            isLoadingPreview = false
            isDecodingFullResolution = false

            guard await publishSourceReadback(
                from: pipeline,
                fallback: rawCIImage,
                for: url,
                sessionGeneration: previewSessionGeneration,
                maxPixelSize: previewMaxPixelSize
            ) else { return }
            isPreviewSourcePlaceholder = false
            syncViewportToMetal()
            renderPreview()
            loadFullResEditTextureIfNeeded()
        }
    }

    /// Replaces the retained Core Image source with a CPU readback of the texture that was just
    /// published (see `MetalLivePreviewPipeline.readBackSourceTexture`). Returns false only when
    /// the image session is no longer current; a failed readback keeps `fallback` (or the
    /// current source when nil).
    private func publishSourceReadback(
        from pipeline: MetalLivePreviewPipeline,
        fallback: CIImage?,
        for imageURL: URL,
        sessionGeneration: UInt64,
        maxPixelSize: CGFloat
    ) async -> Bool {
        let handle = pipeline.sourceTextureHandle()
        let cgImage: CGImage?
        if let handle {
            cgImage = await Task.detached(priority: .medium) {
                pipeline.readBackSourceTexture(handle, maxPixelSize: maxPixelSize)
            }.value
        } else {
            cgImage = nil
        }
        guard !Task.isCancelled else { return false }
        guard let materialized = cgImage.map({ CIImage(cgImage: $0) }) ?? fallback else {
            editLog.info("[\(imageURL.lastPathComponent)] source readback unavailable; keeping current source")
            return previewSession.sessionGeneration == sessionGeneration
        }
        return previewSession.publishMaterializedSource(
            materialized,
            for: imageURL,
            sessionGeneration: sessionGeneration
        )
    }

    /// Rotate the already-loaded source in place by the `from → to` orientation delta and
    /// re-upload it, instead of re-decoding the file. The retained source is known-good at
    /// `from`, so applying exactly the `from → to` correction yields a single, correct step —
    /// sidestepping the ImageIO re-decode that double-applies the rotation for non-RAW files
    /// (whose EXIF tag is rewritten on rotate). Full resolution is dropped and re-fetched
    /// lazily on the next zoom, matching the normal load path.
    private func rotateSourceInPlace(from: Int, to: Int) {
        lastScreenResRAWSource = nil
        let (rotatedCI, rotatedNS) = DevelopSourceDecodeService.orientedToTarget(
            ciImage: sourceCIImage, nsImage: sourceImage, from: from, to: to
        )
        guard let imageURL = selectedImageURL,
              previewSession.replaceSourceAfterRotation(
                  image: rotatedNS,
                  ciImage: rotatedCI,
                  orientation: to,
                  for: imageURL
              ) else { return }
        // Aspect ratio swapped (landscape ↔ portrait) — re-fit and re-fetch full-res on zoom.
        isEditFullResLoaded = false
        editFullResTask?.cancel()
        editFullResTask = nil
        resetCropZoom()
        resetEditZoom()

        guard let ci = rotatedCI, let pipeline = metalPipeline else {
            renderPreview()
            return
        }
        metalSession.replaceSourceImagePublication(previewSession.sessionGeneration)
        previewTask?.cancel()
        let previewSessionGeneration = previewSession.sessionGeneration
        previewTask = Task {
            let didPublishTexture = await Task.detached(priority: .userInitiated) {
                pipeline.uploadSourceImage(
                    ci,
                    exifOrientation: to,
                    sessionGeneration: previewSessionGeneration
                )
            }.value
            guard didPublishTexture, !Task.isCancelled else { return }
            syncViewportToMetal()
            renderPreview()
        }
    }

    /// Phase 2 decodes the RAW at screen resolution, which is sharp at fit-to-view but
    /// soft when the user zooms in to pixel-peep. When zoomed past 100%, lazily re-decode
    /// the current image at full sensor resolution and swap the Metal source texture.
    /// Mirrors FullScreenImageView.loadFullResIfNeeded(). One-shot per image (reset on
    /// navigation). Non-RAW images take the same path: their source texture is screen-res too.
    private func loadFullResEditTextureIfNeeded() {
        guard editZoomScale > 1.0 else { return }
        guard !isEditFullResLoaded, editFullResTask == nil else { return }
        // Don't compete with the in-flight Phase 2 decode of the same file; Phase 2's
        // completion re-invokes this if the user is still zoomed in.
        guard !isDecodingFullResolution else { return }
        guard let url = selectedImageURL,
              let pipeline = metalPipeline, pipeline.hasSourceTexture,
              let texSize = pipeline.sourceTextureSize else { return }

        // Only worth a re-decode if the source has materially more detail than the
        // current (screen-res) texture. Match loadRAWImage's 1.5× slack.
        let texMax = max(texSize.width, texSize.height)
        guard let nativeMax = FullScreenImageCache.nativeLongestSide(of: url),
              nativeMax > texMax * 1.5 else {
            isEditFullResLoaded = true   // already effectively full-res — don't retry
            return
        }

        let targetOrientation = selectedImageOrientation
        let isRaw = SupportedImageFormats.isRaw(url: url)
        let decodeProfile = effectiveCurrentRAWDecodeProfile
        let filename = url.lastPathComponent
        let previewSessionGeneration = previewSession.sessionGeneration
        editLog.info("[\(filename)] zoom upgrade: decoding full-res (native \(Int(nativeMax))px, tex \(Int(texMax))px)")

        editFullResTask = Task {
            let start = ContinuousClock.now
            let fullRes: CIImage?
            if isRaw {
                // nil maxPixelSize → full sensor resolution on the shared RAW executor.
                fullRes = await DevelopSourceDecodeService.shared.loadRAW(
                    from: url,
                    maxPixelSize: nil,
                    targetOrientation: targetOrientation,
                    decodeProfile: decodeProfile
                )?.image
            } else {
                fullRes = await DevelopSourceDecodeService.shared.loadNonRAWFullResolution(
                    from: url,
                    targetOrientation: targetOrientation
                )
            }

            guard !Task.isCancelled, selectedImageURL == url, let fullRes else {
                previewSession.finishFullResolutionUpgrade(
                    sessionGeneration: previewSessionGeneration
                )
                return
            }
            let didPublishTexture = await Task.detached(priority: .medium) {
                pipeline.uploadSourceImage(
                    fullRes,
                    exifOrientation: targetOrientation,
                    sessionGeneration: previewSessionGeneration
                )
            }.value
            guard didPublishTexture, !Task.isCancelled, selectedImageURL == url else {
                previewSession.finishFullResolutionUpgrade(
                    sessionGeneration: previewSessionGeneration
                )
                return
            }
            isEditFullResLoaded = true
            previewSession.finishFullResolutionUpgrade(
                sessionGeneration: previewSessionGeneration
            )
            syncViewportToMetal()
            renderPreview()
            editLog.info("[\(filename)] zoom upgrade: full-res texture uploaded in \(ContinuousClock.now - start)")
        }
    }

    private func updateDisplayGamut() {
        scopeViewModel.displayGamut = renderPolicy.displayGamut(
            isHDR: isHDREnabled,
            sdr: settingsViewModel.exportColorGamutSDR,
            hdr: settingsViewModel.exportColorGamutHDR
        )
    }

    private func updateGamutClipMode() {
        updateDisplayGamut()
        guard let pipeline = metalPipeline else { return }
        pipeline.gamutClipMode = renderPolicy.gamutClipMode(
            isEnabled: scopeViewModel.showClippedGamut,
            target: scopeViewModel.targetGamut
        )
        pipeline.updateParams(settingsForPipeline(activeCameraRaw))
        metalSession.requestRedraw()
    }

    /// Returns the transient coordinator's render-only projection of the editable settings. The
    /// sticky section owner supplies a value snapshot so neither owner can mutate the other's state.
    private func settingsForPipeline(_ settings: CameraRawSettings?) -> CameraRawSettings? {
        let isRawSource = selectedImageURL.map { SupportedImageFormats.isRaw(url: $0) } ?? false
        return transientPreview.settingsForPipeline(
            settings,
            isRawSource: isRawSource,
            sectionMutes: sectionMutes.snapshot
        )
    }

    /// Connect (or disconnect) the clean-feed mirror to this editor's Metal pipeline.
    /// When connected, the feed pipeline shares the source texture and receives every
    /// `updateParams` so the second display tracks edits live. Called on edit-view
    /// appear and whenever the feed is toggled while editing.
    private func updateCleanFeedMirror(enabled: Bool) {
        cleanFeedPublication.updateMirror(
            enabled: enabled,
            editorPipeline: metalPipeline,
            controller: cleanFeedController,
            renderCurrent: renderPreview
        )
    }

    /// Push the current editor display state to the clean-feed window. The compute
    /// path (`useEditPipeline`) is used whenever the editor itself renders via Metal
    /// — i.e. a source texture exists and we're not showing "before"/muted, where the
    /// editor falls back to the CIImage. In those fallback cases the feed shows
    /// `displayCIImage` (aspect-fit on black) instead.
    private func syncCleanFeed() {
        let proposedCrop: CleanFeedController.FeedCrop?
        if let imageSize = currentImageSize {
            let crop = activeCrop
            proposedCrop = CleanFeedController.FeedCrop(
                left: crop.left, top: crop.top, right: crop.right, bottom: crop.bottom,
                angle: activeCropAngle, imageSize: imageSize
            )
        } else {
            proposedCrop = nil
        }
        let redaction = cleanFeedRedactionKnowledge
        var redactedSettings: CameraRawSettings?
        if redaction == .redacts, transientPreview.isTransientComparisonActive {
            var full = displayedCameraRaw
            if let asShot = whiteBalanceSession.asShotNeutral {
                full?.asShotNeutralTemperature = Double(asShot.temperature)
                full?.asShotNeutralTint = Double(asShot.tint)
            }
            let isRawSource = selectedImageURL.map { SupportedImageFormats.isRaw(url: $0) } ?? false
            redactedSettings = transientPreview.settingsForPipelineIgnoringTransientComparisons(
                full, isRawSource: isRawSource, sectionMutes: sectionMutes.snapshot
            )
        }
        cleanFeedPublication.publish(
            fallbackImage: displayCIImage,
            isHDR: isHDREnabled,
            hasSourceTexture: metalPipeline?.hasSourceTexture == true,
            isShowingBefore: isShowingBefore,
            isMutingDevelop: isMutingDevelop,
            isMutingLayer: transientPreview.isMutingGlobal || transientPreview.isMutingSelectedMask,
            redaction: redaction,
            redactedSettings: redactedSettings,
            editorPipeline: metalPipeline,
            isCropToolActive: showCropControls,
            proposedCrop: proposedCrop,
            controller: cleanFeedController
        )
    }

    /// Whether the photo on screen redacts, for Clean Feed. Once the edit buffer is this photo's,
    /// either copy redacting counts (never under-redact the audience display); before that only
    /// the Browser's copy is available, and its settings may not have loaded yet.
    private var cleanFeedRedactionKnowledge: RedactionKnowledge {
        let browserKnowledge = selectedImage.map(RedactionPrivacyGuard.knowledge(for:)) ?? .unknown
        if isMultiImageDevelopEdit {
            if displayedCameraRaw?.hasActiveRedaction == true || browserKnowledge == .redacts {
                return .redacts
            }
            return .none
        }
        guard isSelectedImageMetadataReady else { return browserKnowledge }
        if metadataViewModel.editingMetadata.cameraRaw?.hasActiveRedaction == true
            || browserKnowledge == .redacts {
            return .redacts
        }
        return .none
    }

    private func renderPreview() {
        // Every texture upload, precache promotion, zoom upgrade and in-place rotation ends in
        // a render; let the scope panel notice a source texture that appeared or changed.
        scopeViewModel.refreshMetalSourceRevision()
        updateDisplayGamut()
        syncCleanFeed()
        let renderStart = ContinuousClock.now
        let decision = renderPolicy.decision(for: DevelopRenderPolicyInput(
            hasSourceImage: sourceCIImage != nil,
            isSliderInteractionActive: interactiveRender.isSliderInteractionActive,
            hasMetalScopePipeline: scopeViewModel.metalScopePipeline != nil,
            hasMetalSourceTexture: metalPipeline?.hasSourceTexture == true,
            isCropInteractionActive: lockedCropImageRect != nil,
            isComparisonActive: isDevelopComparisonActive
        ))

        let settings: CameraRawSettings? = {
            // "Before" still needs the SDR output tonemap for RAW sources so the
            // unedited baseline matches the previous SDR decode appearance.
            if isShowingBefore { return settingsForPipeline(nil) }
            var s = displayedCameraRaw
            if let asShot = whiteBalanceSession.asShotNeutral {
                s?.asShotNeutralTemperature = Double(asShot.temperature)
                s?.asShotNeutralTint = Double(asShot.tint)
            }
            return settingsForPipeline(s)
        }()

        guard decision.workPath != .sourceFallback, let sourceCIImage else {
            // A synchronously promoted precached RAW texture has `metalPipeline.hasSourceTexture`
            // before `publishSourceReadback` populates `sourceCIImage`. Still push current edit
            // params and scope crop to Metal so Frame 1 never renders with the previous image's
            // stale parameters.
            if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                let crop = activeCrop
                scopeViewModel.updateMetalScopeCrop(
                    left: Float(crop.left),
                    top: Float(crop.top),
                    right: Float(crop.right),
                    bottom: Float(crop.bottom)
                )
                if !interactiveRender.isSliderInteractionActive {
                    pipeline.updateParams(settings)
                    syncViewportToMetal()
                    pipeline.updateOverlayParams(geometry: nil, visible: false)
                    metalSession.requestRedraw()
                    scopeViewModel.requestMetalScopeRedraw()
                }
            }
            previewRender.publishWithoutImage(
                isHDR: isHDREnabled,
                scopePublisher: publishDevelopPreviewToScope
            )
            return
        }

        if decision.shouldScheduleComparison {
            scheduleDevelopComparisonRender()
        }

        // Keep Metal scope coordinators' crop region up to date
        if decision.shouldUpdateScopeCrop {
            let crop = activeCrop
            scopeViewModel.updateMetalScopeCrop(
                left: Float(crop.left),
                top: Float(crop.top),
                right: Float(crop.right),
                bottom: Float(crop.bottom)
            )
        }

        // During drag: Metal update already handled by EditSlider.onDragValueChanged
        // (direct callback that bypasses SwiftUI body re-evaluation delay).
        // Only handle scope updates here.
        switch decision.workPath {
        case .interactiveMetalScope:
            let elapsed = ContinuousClock.now - renderStart
            editLog.debug("renderPreview: drag path (\(elapsed))")
            return
        case .interactiveCPUScope:
            let elapsed = ContinuousClock.now - renderStart
            editLog.debug("renderPreview: drag path (\(elapsed))")
            updateScopeDuringDrag()
            return
        case .sourceFallback, .cropInteraction, .materializePreview:
            break
        }

        // Full render: update Metal compute params + request redraw.
        if decision.shouldUpdateMetalPipeline, let pipeline = metalPipeline {
            pipeline.updateParams(settings)
            syncViewportToMetal()
            // Metal overlay is only used during active drags — SwiftUI handles static display
            pipeline.updateOverlayParams(geometry: nil, visible: false)
            if decision.shouldRequestMetalScopeRedraw {
                scopeViewModel.requestMetalScopeRedraw()
            }
        }
        if decision.workPath == .cropInteraction {
            editLog.debug("renderPreview: crop interaction path (full-res Metal, skip CGImage)")
            return
        }

        let hdr = isHDREnabled
        guard decision.shouldMaterializeScopeSource else {
            // The Metal scope renders the live pipeline output itself and nothing else in
            // Develop reads a materialized image, so skip the offscreen render + readback.
            // Still publish the HDR mode so the scope's waveform scale and gamut follow it.
            previewRender.publishWithoutImage(isHDR: hdr, scopePublisher: publishDevelopPreviewToScope)
            return
        }

        editLog.debug("renderPreview: CPU scope path (downsampled CGImage generation)")

        // CPU scope fallback only (no Metal scope): render a ≤1024 px scope source. The scope
        // rasterizes into a few hundred pixels, so a full-resolution render bought nothing.
        let scopeSource = sourceCIImage
        let orientation = selectedImageOrientation
        previewRender.requestRender(
            isHDR: hdr,
            operation: {
                let render = Task.detached(priority: .userInitiated) { () -> DevelopPreviewRenderCoordinator.Output? in
                    let maxDimension: CGFloat = 1024
                    let extent = scopeSource.extent
                    guard extent.width > 0, extent.height > 0 else { return nil }
                    let scale = min(maxDimension / extent.width, maxDimension / extent.height, 1.0)
                    let small = scale < 1.0
                        ? scopeSource.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        : scopeSource
                    let filtered = await CameraRawApproximation.applyAsync(
                        to: small,
                        settings: settings,
                        exifOrientation: orientation
                    )
                    guard !Task.isCancelled else { return nil }
                    let cropped = CameraRawApproximation.applyCrop(
                        to: filtered, originalExtent: small.extent,
                        settings: settings, exifOrientation: orientation
                    )
                    guard let cgImage = CameraRawApproximation.ciContext.createCGImage(
                        cropped, from: cropped.extent,
                        format: .RGBAh,
                        colorSpace: CameraRawApproximation.workingColorSpace
                    ), !Task.isCancelled else { return nil }
                    return DevelopPreviewRenderCoordinator.Output(scopeImage: cgImage)
                }
                // Replacing the request cancels this task; forward that into the detached render
                // so a superseded job short-circuits on the shared offscreen render queue.
                return await withTaskCancellationHandler {
                    await render.value
                } onCancel: {
                    render.cancel()
                }
            },
            scopePublisher: publishDevelopPreviewToScope
        )
    }

    private func publishDevelopPreviewToScope(_ image: CGImage?, isHDR: Bool) {
        NotificationCenter.default.post(
            name: .scopeSourceImageDidChange,
            object: nil,
            userInfo: ScopeSourceImageUpdate(image: image, isHDR: isHDR).userInfo
        )
    }

    private var defaultDevelopComparisonTarget: ImageFile? {
        guard let selectedImageURL else { return nil }
        return DevelopComparisonSelectionResolver.target(
            in: browserViewModel.visibleImages,
            currentURL: selectedImageURL
        )
    }

    private var developComparisonNavigationImages: [ImageFile] {
        guard let navURLs = developComparison.navigationImageURLs, !navURLs.isEmpty else {
            return browserViewModel.visibleImages
        }
        let resolved = navURLs.compactMap { browserViewModel.image(at: $0) }
        return resolved.count >= 2 ? resolved : browserViewModel.visibleImages
    }

    private func openDevelopComparison(with target: ImageFile) {
        if isMultiImageDevelopEdit {
            openDevelopComparisonFromMultiSelect(preferredTarget: target)
            return
        }
        guard let current = selectedImage,
              target.url != selectedImageURL,
              SupportedImageFormats.isSupported(url: target.url) else { return }
        if showCropControls {
            toggleCropControls()
        }
        developComparison.openImageComparison(left: current, target: target)
        scheduleDevelopComparisonRender()
    }

    private func openDevelopComparisonFromMultiSelect(preferredTarget: ImageFile? = nil) {
        let selected = editableSelectedImages
        guard selected.count >= 2, let left = selectedImage else { return }
        let right: ImageFile
        if let preferredTarget,
           preferredTarget.url != left.url,
           SupportedImageFormats.isSupported(url: preferredTarget.url) {
            right = preferredTarget
        } else if let other = selected.first(where: { $0.url != left.url }) {
            right = other
        } else {
            return
        }
        if showCropControls {
            toggleCropControls()
        }
        let restoreSnapshot = DevelopComparisonRenderCoordinator.SelectionSnapshot(
            ids: browserViewModel.selectedImageIDs,
            active: browserViewModel.lastClickedImageURL
        )
        var navURLs = selected.map(\.url)
        if !navURLs.contains(right.url) {
            navURLs.append(right.url)
        }
        developComparison.openImageComparison(
            left: left,
            target: right,
            navigationImageURLs: navURLs,
            restoreSelectionOnClose: restoreSnapshot
        )
        // Focus the anchor photo for full single-photo Develop editing while viewing the
        // compared photos; clicking another pane switches the Develop target live.
        isSwitchingComparisonFocus = true
        browserViewModel.applySelection(ids: [left.url], active: left.url)
        isSwitchingComparisonFocus = false
        scheduleDevelopComparisonRender()
    }

    private func focusComparisonImage(_ image: ImageFile) {
        guard isDevelopComparisonActive,
              developVersionComparisonTarget == nil,
              image.url != selectedImageURL else { return }
        developComparison.cancelRender()
        guard !developVersionSession.hasTransition else {
            pendingDevelopNavigation = .comparisonFocus(image)
            return
        }
        if canEditSingleImage, isSelectedImageMetadataReady, metadataViewModel.hasChanges {
            commitEditAdjustments()
        }
        let targetURL = image.url
        startDevelopTransition {
            let outcome = await flushActiveDevelopVersion(reason: .imageNavigation)
            guard !Task.isCancelled, outcome == .succeeded else { return }
            guard isDevelopComparisonActive,
                  developVersionComparisonTarget == nil,
                  selectedImageURL != targetURL,
                  browserViewModel.validImageIndex(for: targetURL) != nil else { return }
            isSwitchingComparisonFocus = true
            browserViewModel.applySelection(ids: [targetURL], active: targetURL)
        }
    }

    private func beginDevelopVersionComparison(with target: DevelopVersionComparisonTarget) {
        guard resolvedDevelopVersionComparisonTarget(target) != nil else { return }
        if showCropControls {
            toggleCropControls()
        }
        developComparison.openVersionComparison(target: target)
        scheduleDevelopComparisonRender()
    }

    private func closeDevelopComparison(focusedURL: URL? = nil) {
        let restore = developComparison.restoreSelectionOnClose
        developComparison.close()
        isSwitchingComparisonFocus = false
        if let restore {
            let validIDs = restore.ids.filter { browserViewModel.validImageIndex(for: $0) != nil }
            if validIDs.count > 1 {
                let activeURL = focusedURL.flatMap { validIDs.contains($0) ? $0 : nil }
                    ?? selectedImageURL.flatMap { validIDs.contains($0) ? $0 : nil }
                    ?? restore.active.flatMap { validIDs.contains($0) ? $0 : nil }
                    ?? validIDs.first
                browserViewModel.applySelection(ids: validIDs, active: activeURL)
            }
        }
    }

    private func scheduleDevelopComparisonRender(
        overrideSettings: CameraRawSettings? = nil,
        interactive: Bool = false
    ) {
        if !interactive {
            developComparison.cancelRender()
        }
        guard isDevelopComparisonActive,
              let current = selectedImage,
              let sourceCIImage,
              previewSession.activeImageURL == current.url,
              !isPreviewSourcePlaceholder,
              !isDecodingFullResolution else { return }

        if let versionTarget = developVersionComparisonTarget {
            scheduleDevelopVersionComparisonRender(
                current: current,
                sourceImage: sourceCIImage,
                target: versionTarget
            )
            return
        }

        // While switching focused panes in Compare, wait for the newly focused photo's metadata
        // load to finish before publishing a live frame so the previous photo's edits never flash.
        if canEditSingleImage && !isSelectedImageMetadataReady && overrideSettings == nil {
            return
        }

        var liveSettings = settingsForPipeline(overrideSettings ?? displayedCameraRaw)
        if let asShot = whiteBalanceSession.asShotNeutral {
            liveSettings?.asShotNeutralTemperature = Double(asShot.temperature)
            liveSettings?.asShotNeutralTint = Double(asShot.tint)
        }
        let renderToken = FullScreenImageCache.renderToken(
            settings: liveSettings,
            isEdited: true
        ) ?? "live-unedited"
        let existingRevision = developComparison.cachedRevisionsByURL[current.url]
            ?? (developComparisonLiveSource?.source.revision.canonicalURL == current.url
                ? developComparisonLiveSource?.source.revision
                : nil)
        let maxPixelSize = min(max(previewWorkingMaxPixelSize, 2_048), 4_096)

        // Fast path: once we have this photo's revision and its source texture is hot in Metal,
        // snapshot directly from `metalPipeline` (~2–4 ms) instead of re-uploading through CIImage.
        if let pipeline = metalPipeline,
           pipeline.hasSourceTexture,
           let existingRevision {
            let maxLongEdge = Int(ComparisonRenderPolicy.boundedLongEdge(maxPixelSize))
            let orientation = current.exifOrientation
            let effectiveIsHDR = liveSettings?.hdrEditMode == 1
                || (liveSettings?.hdrEditMode == nil && current.isNativeHDR)
            let dynamicRange: ComparisonDynamicRange = effectiveIsHDR ? .hdr : .sdr
            let rendersRedaction = liveSettings?.hasActiveRedaction == true
            let expectedSourceRevision = pipeline.sourceTextureRevision
            let renderSnapshot: @MainActor () async throws -> ComparisonRenderedSource = {
                guard selectedImageURL == current.url,
                      previewSession.activeImageURL == current.url,
                      pipeline.sourceTextureRevision == expectedSourceRevision else {
                    throw CancellationError()
                }
                pipeline.updateParams(liveSettings)
                guard let cgImage = await pipeline.renderLiveSnapshotCGImageAsync(
                    crop: liveSettings?.crop,
                    exifOrientation: orientation,
                    maxLongEdge: maxLongEdge,
                    isHDR: effectiveIsHDR
                ) else {
                    return try await ComparisonRenderService().renderLiveEdit(
                        imageFile: current,
                        sourceImage: sourceCIImage,
                        settings: liveSettings,
                        renderToken: renderToken,
                        revision: existingRevision,
                        maxPixelSize: maxPixelSize
                    )
                }
                return ComparisonRenderedSource(
                    source: ComparisonSource(
                        revision: existingRevision,
                        representation: .liveEdit(renderToken: renderToken),
                        dynamicRange: dynamicRange
                    ),
                    image: cgImage,
                    rendersRedaction: rendersRedaction
                )
            }
            if interactive {
                developComparison.renderImageInteractive(renderSnapshot)
            } else {
                developComparison.renderImage(immediate: true, renderSnapshot)
            }
            return
        }

        let slowRender: @MainActor () async throws -> ComparisonRenderedSource = {
            try await ComparisonRenderService().renderLiveEdit(
                imageFile: current,
                sourceImage: sourceCIImage,
                settings: liveSettings,
                renderToken: renderToken,
                revision: existingRevision,
                maxPixelSize: maxPixelSize
            )
        }
        if interactive {
            developComparison.renderImageInteractive(slowRender)
        } else {
            developComparison.renderImage(immediate: true, slowRender)
        }
    }

    private func scheduleDevelopVersionComparisonRender(
        current: ImageFile,
        sourceImage: CIImage,
        target: DevelopVersionComparisonTarget
    ) {
        guard let targetValue = resolvedDevelopVersionComparisonTarget(target) else {
            closeDevelopComparison()
            return
        }

        let currentSettings = versionComparisonSettings(
            metadataViewModel.editingMetadata.cameraRaw
        )
        let targetSettings = versionComparisonSettings(targetValue.settings)
        let currentToken = FullScreenImageCache.renderToken(
            settings: currentSettings,
            isEdited: true
        ) ?? "primary-unedited"
        let targetToken = FullScreenImageCache.renderToken(
            settings: targetSettings,
            isEdited: true
        ) ?? "primary-unedited"
        let currentRepresentation: ComparisonRepresentation
        if let activeVersion = activeNamedDevelopVersion {
            currentRepresentation = .namedVersion(
                id: activeVersion.id,
                name: activeVersion.name,
                renderToken: currentToken
            )
        } else {
            currentRepresentation = .primary(renderToken: currentToken)
        }
        let targetRepresentation: ComparisonRepresentation
        switch target {
        case .primary:
            targetRepresentation = .primary(renderToken: targetToken)
        case let .named(id):
            targetRepresentation = .namedVersion(
                id: id,
                name: targetValue.name,
                renderToken: targetToken
            )
        }

        let existingRevision = developVersionRevision
            ?? developComparisonLiveSource?.source.revision
        let existingRightSource = developVersionComparisonRightSource.flatMap { source in
            source.source.representation == targetRepresentation ? source : nil
        }
        let maxPixelSize = min(max(previewWorkingMaxPixelSize, 2_048), 4_096)
        developComparison.renderVersion(target: target) {
            let service = ComparisonRenderService()
            let left = try await service.renderLiveEdit(
                imageFile: current,
                sourceImage: sourceImage,
                settings: currentSettings,
                renderToken: currentToken,
                representation: currentRepresentation,
                revision: existingRevision,
                maxPixelSize: maxPixelSize
            )
            let right: ComparisonRenderedSource
            if let existingRightSource {
                right = existingRightSource
            } else {
                right = try await service.renderLiveEdit(
                    imageFile: current,
                    sourceImage: sourceImage,
                    settings: targetSettings,
                    renderToken: targetToken,
                    representation: targetRepresentation,
                    revision: left.source.revision,
                    maxPixelSize: maxPixelSize
                )
            }
            return .init(live: left, target: right)
        }
    }

    private func resolvedDevelopVersionComparisonTarget(
        _ target: DevelopVersionComparisonTarget
    ) -> (name: String, settings: CameraRawSettings?)? {
        switch target {
        case .primary:
            return (String(localized: "Main Edit"), primaryDevelopSettings)
        case let .named(id):
            guard let version = developVersionCatalog?.versions.first(where: { $0.id == id }) else {
                return nil
            }
            return (version.name, version.snapshot.settings)
        }
    }

    /// Version comparison renders the stored version itself, independent of temporary section
    /// mute/solo controls, while retaining the decoder state required for a faithful RAW preview.
    private func versionComparisonSettings(
        _ settings: CameraRawSettings?
    ) -> CameraRawSettings? {
        let isRawSource = selectedImageURL.map { SupportedImageFormats.isRaw(url: $0) } ?? false
        guard var result = settings else {
            guard isRawSource else { return nil }
            var tonemapOnly = CameraRawSettings()
            tonemapOnly.sourceHasHDRHeadroom = true
            return tonemapOnly
        }
        if let asShot = whiteBalanceSession.asShotNeutral {
            result.asShotNeutralTemperature = Double(asShot.temperature)
            result.asShotNeutralTint = Double(asShot.tint)
        }
        result.sourceHasHDRHeadroom = isRawSource ? true : nil
        return result
    }

    private func updateScopeDuringDrag() {
        performScopeUpdate()
    }

    private func performScopeUpdate() {
        guard let sourceCIImage else { return }
        let settings: CameraRawSettings? = {
            var s = displayedCameraRaw
            if let asShot = whiteBalanceSession.asShotNeutral {
                s?.asShotNeutralTemperature = Double(asShot.temperature)
                s?.asShotNeutralTint = Double(asShot.tint)
            }
            return s
        }()
        let hdr = isHDREnabled
        let orientation = selectedImageOrientation

        interactiveRender.requestScopePublication(
            operation: {
                let maxDim: CGFloat = 360
                let extent = sourceCIImage.extent
                let scale = min(maxDim / extent.width, maxDim / extent.height, 1.0)
                let small = sourceCIImage.transformed(
                    by: CGAffineTransform(scaleX: scale, y: scale)
                )
                // Async: the sync `apply` does a `queue.sync` + `waitUntilCompleted` offscreen
                // render, which blocked the main actor behind any queued interactive render.
                let filtered = await CameraRawApproximation.applyAsync(
                    to: small,
                    settings: settings,
                    exifOrientation: orientation
                )
                guard !Task.isCancelled else { return nil }
                let scopeSource = CameraRawApproximation.applyCrop(
                    to: filtered,
                    originalExtent: small.extent,
                    settings: settings,
                    exifOrientation: orientation
                )
                let cgImage = await Task.detached(priority: .utility) {
                    CameraRawApproximation.ciContext.createCGImage(
                        scopeSource,
                        from: scopeSource.extent,
                        format: .RGBAh,
                        colorSpace: CameraRawApproximation.workingColorSpace
                    )
                }.value
                guard let cgImage else { return nil }
                return DevelopInteractiveRenderCoordinator.ScopeOutput(
                    image: cgImage,
                    isHDR: hdr
                )
            },
            publisher: publishDevelopPreviewToScope
        )
    }

    /// A RAW+JPEG pair's JPEG with Content Credentials has no Primary Develop destination
    /// (embedding would break the credentials; the shared sidecar's crs is the RAW's). Revert
    /// the edit and say why before it's published to the grid or retained for saving.
    private func refusePrimaryDevelopIfNeeded() -> Bool {
        guard developVersionCatalog?.activeVersionID == nil, metadataViewModel.hasChanges,
              let url = selectedImageURL,
              let refusal = metadataViewModel.primaryDevelopRefusal(for: url) else { return false }
        // Revert only the Develop part; keep descriptive edits and the undo history.
        metadataViewModel.revertPrimaryDevelopToPersisted()
        metadataViewModel.saveError = refusal
        refreshAfterPrimaryDevelopRevert()
        workspaceSession.showNotice(refusal)
        return true
    }

    private func refreshAfterPrimaryDevelopRevert() {
        syncCameraRawToImageFile()
        renderPreview()
        syncViewportToMetal()
    }

    @discardableResult
    private func commitEditAdjustments() -> Bool {
        if isMultiImageDevelopEdit {
            let patch = pendingMultiSelectPatch
            let actionName = pendingMultiSelectActionName ?? DevelopUndoActionName.current ?? String(localized: "Global Adjustment")
            pendingMultiSelectPatch = DevelopMultiSelectGlobalPatch()
            pendingMultiSelectActionName = nil
            guard !patch.isEmpty else { return false }
            applyMultiSelectGlobalPatch(patch, actionName: actionName)
            return true
        }
        // The placeholder buffer of a still-loading photo must never reach its sidecar or a
        // named version (see `updateCameraRaw`).
        guard isSelectedImageMetadataReady else { return false }
        guard !refusePrimaryDevelopIfNeeded() else { return false }
        persistenceSession.performPersistence(
            hasChanges: metadataViewModel.hasChanges,
            editsNamedVersion: developVersionCatalog?.activeVersionID != nil,
            publishImageSnapshot: syncCameraRawToImageFile,
            commitPrimary: {
                primaryDevelopSettings = metadataViewModel.editingMetadata.cameraRaw
                // Develop edits persist to the .xmp sidecar during editing — the source file is
                // NEVER rewritten in place by the editor. Embedding XMP into the source on every
                // tweak races with the full-res mmap decode (CGImageSourceCreateWithURL) and
                // crashes; edits bake into a file only on Export. Sidecar wins over embedded crs
                // on reload for RAW and non-RAW sources. Exception: the JPEG of a RAW+JPEG pair
                // keeps its develop embedded (atomic metadata-only replace) — MetadataViewModel
                // routes its commits there because the shared sidecar's crs is the RAW's.
                schedulePrimaryMetadataCommit(mode: .writeToXMPSidecar)
            },
            commitNamedVersion: scheduleActiveDevelopVersionSave
        )
        return true
    }

    /// Commit a develop RESET. Like `commitEditAdjustments` it writes the cleared state to the
    /// sidecar, but for a non-RAW source that still carries embedded `crs` (edited under the old
    /// in-file model, or imported from ACR) it also clears the file's embedded crs in one write
    /// — otherwise the empty sidecar crs would let the embedded edits resurface on reload (the
    /// load merge applies the sidecar's cameraRaw only when it's non-empty). Resets are rare and
    /// user-initiated, so this one-off file write carries negligible decode-race risk. RAW is
    /// never written to the file.
    private func commitDevelopReset() {
        guard isSelectedImageMetadataReady else { return }
        guard !refusePrimaryDevelopIfNeeded() else { return }
        persistenceSession.performPersistence(
            hasChanges: metadataViewModel.hasChanges,
            editsNamedVersion: developVersionCatalog?.activeVersionID != nil,
            publishImageSnapshot: syncCameraRawToImageFile,
            commitPrimary: {
                primaryDevelopSettings = metadataViewModel.editingMetadata.cameraRaw
                let sourceHasEmbeddedCRS: Bool = {
                    guard let url = selectedImageURL, !SupportedImageFormats.isRaw(url: url),
                          let crs = metadataViewModel.embeddedMetadata?.cameraRaw else { return false }
                    return !crs.isEmpty
                }()
                let mode: MetadataWriteMode = sourceHasEmbeddedCRS
                    ? .writeToFileAndXMPSidecar
                    : .writeToXMPSidecar

                schedulePrimaryMetadataCommit(mode: mode)
            },
            commitNamedVersion: scheduleActiveDevelopVersionSave
        )
    }

    /// Bridges the existing serialized MetadataViewModel transaction into the Develop workspace's
    /// request lifetime. The metadata owner still decides whether the transaction fully committed;
    /// this snapshots that result before a later save can replace its mutable presentation state.
    private func schedulePrimaryMetadataCommit(mode: MetadataWriteMode) {
        let committedURL = selectedImageURL
        persistenceSession.schedulePrimaryPersistence { completion in
            metadataViewModel.commitPrimaryDevelopEdits(mode: mode) { result in
                onPendingStatusChanged?()
                switch result {
                case .succeeded:
                    clearResolvedPrimaryTransitionNotice()
                    // A RAW+JPEG pair's JPEG stores its develop in its own file; keep its named
                    // versions bound to the rewritten (metadata-only) revision.
                    if let committedURL, !SupportedImageFormats.isRaw(url: committedURL),
                       PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: committedURL) {
                        Task { await developVersionSession.followMetadataOnlyRewrite(of: committedURL) }
                    }
                    completion(.succeeded)
                case .cancelled(let message):
                    completion(.cancelled(message: message))
                case .failed(let message):
                    // A write-time Content Credentials refusal reverts the buffer; keep the grid
                    // and preview in step with it (a no-op for an ordinary retained failure).
                    if let url = selectedImageURL,
                       let index = browserViewModel.validImageIndex(for: url),
                       browserViewModel.images[index].cameraRawSettings != metadataViewModel.editingMetadata.cameraRaw {
                        refreshAfterPrimaryDevelopRevert()
                    }
                    completion(.failed(message: message))
                }
            }
        }
    }

    private func syncCameraRawToImageFile() {
        guard canEditSingleImage, isSelectedImageMetadataReady,
              let url = selectedImageURL,
              let index = browserViewModel.validImageIndex(for: url) else { return }
        var newSettings = metadataViewModel.editingMetadata.cameraRaw
        // Propagate as-shot WB reference so thumbnail rendering computes the correct WB matrix
        if let asShot = whiteBalanceSession.asShotNeutral {
            newSettings?.asShotNeutralTemperature = Double(asShot.temperature)
            newSettings?.asShotNeutralTint = Double(asShot.tint)
        }
        let oldSettings = browserViewModel.images[index].cameraRawSettings
        guard newSettings != oldSettings else { return }
        browserViewModel.updateImagesInPlace([url]) { image in
            image.cameraRawSettings = newSettings
            image.hasDevelopEdits = newSettings?.hasEffectiveEdits == true
            image.hasCropEdits = newSettings?.crop?.isEffectiveCrop == true
        }
        browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
        // The full-screen cache's edited render was baked under the old settings.
        browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
        // Remember this image so its edited previews get pre-warmed on exit (see disappear handler).
        persistenceSession.recordPublishedSettingsChange(for: url)
    }

    private var usesIncrementalWhiteBalance: Bool {
        // Non-RAW files always use incremental (relative) white balance
        if let url = selectedImageURL, !SupportedImageFormats.isRaw(url: url) {
            return true
        }
        return false
    }

    /// True when the image carries an imported Camera Raw white balance colder than we can
    /// represent. CITemperatureAndTint floors its neutral at 2000 K, but Adobe Camera RAW
    /// allows down to 1500 K. Such values render clamped to 2000 K; this drives a notice so
    /// the user knows the result differs from ACR.
    private var hasUnrepresentableWhiteBalance: Bool {
        whiteBalanceSession.hasUnrepresentableTemperature(
            in: activeCameraRaw,
            usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
        )
    }

    private var asShotTemperatureKelvin: Double {
        whiteBalanceSession.asShotTemperatureKelvin
    }

    private var asShotTintValue: Double {
        whiteBalanceSession.asShotTint
    }

    /// `actionName` titles the Undo/Redo menu items ("Undo Crop"). Without one, a slider commit
    /// supplies its own label (see `DevelopUndoActionName`), else a generic "Adjustment".
    private func updateCameraRaw(actionName: String? = nil, _ update: (inout CameraRawSettings) -> Void) {
        if isMultiImageDevelopEdit {
            let before = multiSelectAnchorSettings
            let after = DevelopSettingsMutation.applying(update, to: before)
            multiSelectAnchorSettings = after
            let delta = DevelopMultiSelectGlobalPatch.diff(from: before, to: after)
            if !delta.isEmpty {
                pendingMultiSelectPatch.merge(delta)
                if let resolvedName = actionName ?? DevelopUndoActionName.current {
                    pendingMultiSelectActionName = resolvedName
                }
            }
            return
        }
        // Until the selected photo's metadata has loaded, the edit buffer is a placeholder (or
        // still the previous photo's) that the load overwrites; an edit — and its Undo entry —
        // recorded against it would be lost or restore the wrong photo's settings.
        guard isSelectedImageMetadataReady else { return }
        let oldSettings = metadataViewModel.editingMetadata.cameraRaw
        let newSettings = DevelopSettingsMutation.applying(update, to: oldSettings)
        metadataViewModel.editingMetadata.cameraRaw = newSettings
        undoHistorySettings = newSettings
        let editsNamedVersion = developVersionCatalog?.activeVersionID != nil
        if editsNamedVersion {
            metadataViewModel.hasChanges = false
        } else {
            metadataViewModel.markChanged()
        }

        persistenceSession.recordMutation(
            before: oldSettings,
            after: newSettings,
            editsNamedVersion: editsNamedVersion,
            actionName: actionName ?? DevelopUndoActionName.current ?? String(localized: "Adjustment"),
            coalescesWithPrevious: EditSliderDoubleClickReset.isActive
        ) { settings, restoresNamedVersion in
            metadataViewModel.editingMetadata.cameraRaw = settings
            undoHistorySettings = settings
            if restoresNamedVersion {
                metadataViewModel.hasChanges = false
            } else {
                metadataViewModel.markChanged()
            }
            // Undo/Redo is a finished edit like a slider release: publish it to the filmstrip
            // and caches and persist it to the sidecar or the active named version.
            commitEditAdjustments()
        }
    }

    private var hslAdjustmentsBinding: Binding<HSLAdjustments> {
        Binding(
            get: { activeCameraRaw?.hslAdjustments ?? HSLAdjustments() },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    cameraRaw.hslAdjustments = newValue.isEmpty ? nil : newValue
                }
            }
        )
    }

    private func toneSliderBinding(_ keyPath: WritableKeyPath<CameraRawSettings, Int?>) -> Binding<Double> {
        Binding(
            get: { Double(activeCameraRaw?[keyPath: keyPath] ?? 0) },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    // Neutral (0) means "no adjustment" — store nil, not 0, so resetting a
                    // slider to centre doesn't read as an edit (and light the edit badge).
                    let rounded = Int(newValue.rounded())
                    cameraRaw[keyPath: keyPath] = rounded == 0 ? nil : rounded
                }
            }
        )
    }

    private func filmSliderBinding(
        _ keyPath: WritableKeyPath<FilmEmulationSettings, Double?>,
        range: ClosedRange<Double> = 0...100
    ) -> Binding<Double> {
        Binding(
            get: {
                activeCameraRaw?.filmEmulation?[keyPath: keyPath] ?? 0
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    var film = cameraRaw.filmEmulation ?? FilmEmulationSettings()
                    let rounded = min(max(newValue.rounded(), range.lowerBound), range.upperBound)
                    film[keyPath: keyPath] = rounded == 0 ? nil : rounded
                    cameraRaw.filmEmulation = film.isEmpty ? nil : film
                }
            }
        )
    }

    private func setFilmValue(
        _ settings: inout CameraRawSettings,
        keyPath: WritableKeyPath<FilmEmulationSettings, Double?>,
        value: Double,
        range: ClosedRange<Double> = 0...100
    ) {
        var film = settings.filmEmulation ?? FilmEmulationSettings()
        let rounded = min(max(value.rounded(), range.lowerBound), range.upperBound)
        film[keyPath: keyPath] = rounded == 0 ? nil : rounded
        settings.filmEmulation = film.isEmpty ? nil : film
    }

    /// Grain particle size. Kept separate from `filmSliderBinding` because it only has an
    /// effect while Grain amount is non-zero, so it defaults to a fine emulsion rather than 0
    /// and never zeroes itself out to nil (that would silently reset it to the default size).
    private var filmGrainCoarsenessBinding: Binding<Double> {
        Binding(
            get: {
                activeCameraRaw?.filmEmulation?.resolvedGrainCoarseness
                    ?? FilmEmulationSettings().resolvedGrainCoarseness
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    var film = cameraRaw.filmEmulation ?? FilmEmulationSettings()
                    film.grainCoarseness = min(max(newValue.rounded(), 0), 100)
                    cameraRaw.filmEmulation = film
                }
            }
        )
    }

    private func setFilmGrainCoarseness(_ settings: inout CameraRawSettings, value: Double) {
        var film = settings.filmEmulation ?? FilmEmulationSettings()
        film.grainCoarseness = min(max(value.rounded(), 0), 100)
        settings.filmEmulation = film
    }

    private var toneCurveBinding: Binding<ToneCurve?> {
        Binding(
            get: { activeCameraRaw?.toneCurve },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Tone Curve")) { cameraRaw in
                    cameraRaw.toneCurve = newValue
                }
            }
        )
    }

    private var rawDecodeProfileBinding: Binding<RAWDecodeProfile?> {
        Binding(
            get: { activeCameraRaw?.rawDecodeProfile },
            set: { newValue in
                let label = newValue?.title ?? String(localized: "Default (\(settingsViewModel.rawDecodeProfile.title))")
                updateCameraRaw(actionName: String(localized: "RAW Decode: \(label)")) { cameraRaw in
                    cameraRaw.rawDecodeProfile = newValue
                }
                commitEditAdjustments()
            }
        )
    }

    private var canShowRAWDecodeOverrideControl: Bool {
        if isMultiImageDevelopEdit {
            return editableSelectedImages.contains { SupportedImageFormats.isRaw(url: $0.url) }
        }
        return isSelectedImageRaw
    }

    private var exposureBinding: Binding<Double> {
        Binding(
            get: { activeCameraRaw?.exposure2012 ?? 0.0 },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    // Neutral (0) means "no adjustment" — store nil so a reset-to-centre
                    // exposure doesn't read as an edit (and light the edit badge).
                    let rounded = (newValue * 100).rounded() / 100
                    cameraRaw.exposure2012 = rounded == 0 ? nil : rounded
                }
            }
        )
    }

    private var anonymizerEnabledBinding: Binding<Bool> {
        Binding(
            get: {
                AnonymizerToggleBehavior.isEnabled(
                    activeCameraRaw?.anonymizer
                )
            },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Anonymizer")) { cameraRaw in
                    AnonymizerToggleBehavior.setEnabled(
                        newValue,
                        settings: &cameraRaw.anonymizer
                    )
                }
                commitEditAdjustments()
            }
        )
    }

    private var anonymizerBlackOutBinding: Binding<Bool> {
        Binding(
            get: { activeCameraRaw?.anonymizer?.blackOut ?? false },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Black Out")) { cameraRaw in
                    if newValue {
                        if cameraRaw.anonymizer == nil { cameraRaw.anonymizer = .redactDefaults() }
                        cameraRaw.anonymizer?.blackOut = true
                    } else {
                        cameraRaw.anonymizer?.blackOut = nil
                        if cameraRaw.anonymizer?.isEmpty == true { cameraRaw.anonymizer = nil }
                    }
                }
                // A Toggle has no "drag end" — every flip is a discrete commit.
                commitEditAdjustments()
            }
        )
    }

    private var whiteBalanceTemperatureBinding: Binding<Double> {
        Binding(
            get: {
                whiteBalanceSession.displayedTemperature(
                    in: activeCameraRaw,
                    usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
                )
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    _ = whiteBalanceSession.setDisplayedTemperature(
                        newValue,
                        usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                        in: &cameraRaw
                    )
                }
            }
        )
    }

    private var whiteBalanceTemperatureLogBinding: Binding<Double> {
        Binding(
            get: {
                let kelvin = whiteBalanceTemperatureBinding.wrappedValue
                return normalizedLogScaleValue(forKelvin: kelvin)
            },
            set: { normalized in
                let kelvin = kelvinValue(forNormalizedLogScale: normalized)
                whiteBalanceTemperatureBinding.wrappedValue = kelvin
            }
        )
    }

    @ViewBuilder
    private var kelvinTemperatureSliderRow: some View {
        EditSliderRow(
            label: String(localized: "Temperature (K)"),
            value: whiteBalanceTemperatureLogBinding,
            range: 0...1,
            step: 0,
            gradientColors: [.blue, .yellow],
            formatter: { "\(Int($0.rounded()))" },
            displayValueTransform: { [self] in kelvinValue(forNormalizedLogScale: $0) },
            displayValueInverse: { [self] in normalizedLogScaleValue(forKelvin: $0) },
            onEditingChanged: { editing in
                interactiveRender.setSliderInteraction(active: editing)
                if !editing {
                    commitEditAdjustments()
                }
            },
            onDragValueChanged: { dragValue in
                var settings = activeCameraRaw ?? CameraRawSettings()
                let kelvin = kelvinValue(forNormalizedLogScale: dragValue)
                settings.whiteBalance = "Custom"
                settings.temperature = Int(kelvin.rounded())
                if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                    pipeline.updateParams(settingsForPipeline(settings))
                    metalSession.requestRedraw()
                }
                if isDevelopComparisonActive {
                    scheduleDevelopComparisonRender(overrideSettings: settings, interactive: true)
                }
            },
            onReset: {
                resetWhiteBalanceTemperature()
                commitEditAdjustments()
            },
            showReset: activeCameraRaw?.temperature != nil,
            resetHelp: String(localized: "Reset to \(Int(asShotTemperatureKelvin))K")
        )
    }

    /// Shared by the HDR label, its accessibility action and the Toggle HDR command, so every
    /// route also moves the gamut warning to the matching export gamut.
    private func toggleHDRMode() {
        guard canMutateSingleImageDevelop || isMultiImageDevelopEdit else { return }
        hdrToggleBinding.wrappedValue.toggle()
        // Auto-switch soft-proof target gamut and display gamut from format settings
        if scopeViewModel.showClippedGamut {
            scopeViewModel.targetGamut = isHDREnabled
                ? settingsViewModel.exportColorGamutHDR
                : settingsViewModel.exportColorGamutSDR
        }
        // Refresh gamut clip pipeline so HDR flag is immediately applied/cleared
        updateGamutClipMode()
    }

    /// Names the user's current Auto Draft shortcut; it is remappable, so never hard-code it.
    private var autoDraftHelp: String {
        guard let chord = KeyboardShortcutProfileRegistry.shared.selectedProfile.chord(for: .autoDraft) else {
            return String(localized: "Auto Draft — face-aware exposure, tone, white balance, and color")
        }
        return String(localized: "Auto Draft (\(chord.displayName)) — face-aware exposure, tone, white balance, and color")
    }

    /// Names the user's current Toggle HDR shortcut; it is remappable, so never hard-code it.
    private var hdrToggleHelp: String {
        guard let chord = KeyboardShortcutProfileRegistry.shared.selectedProfile.chord(for: .toggleHDR) else {
            return String(localized: "Toggle HDR mode")
        }
        return String(localized: "Toggle HDR mode (\(chord.displayName))")
    }

    private func resetWhiteBalanceTemperature() {
        updateCameraRaw { cameraRaw in
            whiteBalanceSession.resetTemperature(
                usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                in: &cameraRaw
            )
        }
    }

    private func normalizedLogScaleValue(forKelvin kelvin: Double) -> Double {
        whiteBalanceSession.normalizedLogScaleValue(forKelvin: kelvin)
    }

    private func kelvinValue(forNormalizedLogScale normalized: Double) -> Double {
        whiteBalanceSession.kelvinValue(forNormalizedLogScale: normalized)
    }

    private var whiteBalanceTintBinding: Binding<Double> {
        Binding(
            get: {
                whiteBalanceSession.displayedTint(
                    in: activeCameraRaw,
                    usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
                )
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    _ = whiteBalanceSession.setDisplayedTint(
                        newValue,
                        usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                        in: &cameraRaw
                    )
                }
            }
        )
    }

    private var cropZoomBinding: Binding<Double> {
        Binding(
            get: { Double(cropZoomScale) },
            set: { cropZoomScale = CGFloat($0) }
        )
    }

    private var cropAngleBinding: Binding<Double> {
        Binding(
            get: { activeCropAngle },
            set: { newValue in
                updateCropAngle(newValue, commit: false)
            }
        )
    }

    /// Crop straightening is rendered by SwiftUI rather than the Metal parameter path.
    /// Keep the transient angle and fitted crop local while dragging so both crop control
    /// surfaces remain responsive without writing metadata at pointer-event frequency.
    private func updateCropAngleDragPreview(_ value: Double) {
        cropSession.updateAngleDragPreview(
            value,
            activeCrop: activeCrop,
            sourceAspectRatio: sourceAspectRatio
        )
    }

    private func resetCropAngle() {
        cropSession.cancelInteraction()
        cropAngleBinding.wrappedValue = 0
    }

    private func toggleCropControls() {
        // Entering needs the photo's own settings: an entry snapshot taken from a still-loading
        // buffer would make Esc "restore" no crop over the photo's saved one.
        guard isSelectedImageMetadataReady || cropSession.isToolActive else { return }
        let entryCrop = metadataViewModel.editingMetadata.cameraRaw?.crop
        let isActive = cropSession.toggleTool()
        if isActive {
            // Esc restores this framing (Camera Raw's Cancel); Done/Return keeps the edit.
            cropSession.captureEntryCrop(entryCrop)
            // An existing crop keeps its shape: the picker follows it instead of reshaping it.
            if isCropEnabled { syncCropAspectRatioToCurrentCrop() }
            // Crop is exclusive with the other image-interaction tools.
            whiteBalanceSession.deactivatePicker()
            maskInteraction.stopBrushPainting()
            if isSelectingAIMask { cancelAIMaskSelection() }
            // Deselect mask and reset edit zoom when entering crop mode
            selectedLayer = .global
            metalPipeline?.updateOverlayParams(geometry: nil, visible: false)
            resetEditZoom()
        }
        if isActive && !isCropEnabled {
            // Showing controls — enable crop if not already active
            resetCropZoom()
            updateCameraRaw(actionName: String(localized: "Crop")) { cameraRaw in
                _ = cropSession.enableCropIfNeeded(in: &cameraRaw)
            }
            if cropAspectRatio != .free {
                applyAspectRatioToCrop(cropAspectRatio)
            }
            commitEditAdjustments()
            // Only a single enable step can be reverted by one undo; an aspect reshape adds another.
            if cropAspectRatio == .free {
                cropSession.recordAutoEnabledCrop(metadataViewModel.editingMetadata.cameraRaw?.crop)
            }
        }
        if !isActive {
            // Reset zoom and unlock image rect when hiding controls
            // The crop editor renders with an identity viewport because its MTKView
            // is framed to the image. The confirmed-crop preview is pane-sized and
            // needs the Metal crop viewport immediately when the tool closes.
            syncViewportToMetal()
            // Crop tool deactivated — push the now-confirmed crop to the clean feed.
            syncCleanFeed()
        }
    }

    /// Selects the aspect preset the current crop already has (Free if none), so entering the
    /// crop tool never snaps an existing crop to the previously chosen ratio.
    private func syncCropAspectRatioToCurrentCrop() {
        // The file's own (display-oriented) dimensions are known before its preview decodes.
        let imageAspect = nativeDisplayPixelSize().flatMap { size in
            size.width > 0 && size.height > 0 ? Double(size.width / size.height) : nil
        } ?? sourceAspectRatio
        cropAspectRatio = CropAspectRatio.matching(activeCrop, imageAspectRatio: imageAspect)
    }

    /// The crop tool was left open while switching photos: once the new photo's own settings
    /// have loaded, take its entry snapshot (so Esc restores its framing) and sync the picker.
    private func captureCropEntryForLoadedPhotoIfNeeded() {
        guard isSelectedImageMetadataReady,
              cropSession.adoptLoadedPhoto(
                crop: metadataViewModel.editingMetadata.cameraRaw?.crop,
                isCropEnabled: isCropEnabled
              ) else { return }
        syncCropAspectRatioToCurrentCrop()
    }

    /// Esc in crop mode: close the tool and restore the crop + straighten captured on entry, as one
    /// undoable step (no undo entry when nothing changed).
    private func cancelCropControls() {
        let currentCrop = metadataViewModel.editingMetadata.cameraRaw?.crop
        if let entry = cropSession.cancelTool(), currentCrop != entry.crop {
            if entry.crop == nil, let autoEnabled = entry.autoEnabledCrop, currentCrop == autoEnabled {
                // Untouched since the tool enabled a full-frame crop: undo that step rather than
                // stacking a second one that leaves a re-enable on the undo stack.
                persistenceSession.undo()
            } else {
                updateCameraRaw(actionName: String(localized: "Cancel Crop")) { cameraRaw in
                    cameraRaw.crop = entry.crop
                }
                commitEditAdjustments()
            }
        }
        syncViewportToMetal()
        syncCleanFeed()
    }

    private func resetCrop() {
        updateCameraRaw(actionName: String(localized: "Reset Crop")) { cameraRaw in
            _ = cropSession.resetCrop(in: &cameraRaw)
        }
        commitEditAdjustments()
        // Reset can be invoked from either crop control surface. Restore the normal
        // pane-sized Metal viewport immediately, just like finishing crop mode.
        syncViewportToMetal()
        // Crop cleared — refresh the clean feed back to the full frame.
        syncCleanFeed()
    }

    private func applyAspectRatioToCrop(_ ratio: CropAspectRatio) {
        // Without the photo's preview the image aspect is only a 3:2 placeholder.
        guard isCropEnabled, isSelectedImageMetadataReady, currentImageSize != nil else { return }
        let targetRatio: Double?
        if ratio == .original {
            targetRatio = sourceAspectRatio > 0 ? sourceAspectRatio : nil
        } else {
            targetRatio = ratio.value
        }
        guard let targetRatio, targetRatio > 0 else { return }

        let current = activeCrop
        // Already that shape (e.g. the picker was just synced to the existing crop on tool
        // entry): reshaping would only add a no-op Undo step and a save.
        if let visible = CropAspectRatio.visibleAspect(of: current, imageAspectRatio: sourceAspectRatio),
           abs(visible / targetRatio - 1) <= 0.01 {
            return
        }
        let resized = current.resizedToActualAspectRatio(
            targetRatio, angleDegrees: activeCropAngle, imageAspectRatio: sourceAspectRatio
        )
        updateCrop(resized, commit: true)
    }

    private func updateCrop(_ crop: NormalizedCropRegion, commit: Bool) {
        updateCameraRaw(actionName: String(localized: "Crop")) { cameraRaw in
            _ = cropSession.updateCrop(
                crop,
                sourceAspectRatio: sourceAspectRatio,
                orientation: selectedImageOrientation,
                commit: commit,
                in: &cameraRaw
            )
        }
        if commit {
            commitEditAdjustments()
        }
    }

    /// A finished crop-tool drag: the reshaped region and the straighten angle (dragging outside
    /// the crop) are applied in one mutation, so one Undo restores both.
    private func applyCropDrag(region: NormalizedCropRegion?, angle: Double?) {
        guard region != nil || angle != nil else { return }
        updateCameraRaw(actionName: angle != nil ? String(localized: "Straighten") : String(localized: "Crop")) { cameraRaw in
            if let region {
                _ = cropSession.updateCrop(
                    region,
                    sourceAspectRatio: sourceAspectRatio,
                    orientation: selectedImageOrientation,
                    commit: false,
                    in: &cameraRaw
                )
            }
            if let angle {
                _ = cropSession.updateCropAngle(
                    angle,
                    sourceAspectRatio: sourceAspectRatio,
                    orientation: selectedImageOrientation,
                    commit: false,
                    in: &cameraRaw
                )
            }
        }
    }

    private func updateCropAngle(_ angle: Double, commit: Bool) {
        updateCameraRaw(actionName: String(localized: "Straighten")) { cameraRaw in
            _ = cropSession.updateCropAngle(
                angle,
                sourceAspectRatio: sourceAspectRatio,
                orientation: selectedImageOrientation,
                commit: commit,
                in: &cameraRaw
            )
        }
        if commit {
            commitEditAdjustments()
        }
    }

    /// - Parameter settingsMutator: Applies the raw drag value to a CameraRawSettings copy
    ///   for direct Metal rendering without triggering SwiftUI observation.
    ///   When nil, the slider falls back to updating the binding directly during drag.
    @ViewBuilder
    private func sliderRow(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        gradientColors: [Color]? = nil,
        formatter: @escaping (Double) -> String,
        visibility: DevelopSlider? = nil,
        settingsMutator: ((inout CameraRawSettings, Double) -> Void)? = nil,
        onSliderEditingChanged: ((Bool) -> Void)? = nil,
        onReset: (() -> Void)? = nil,
        showReset: Bool? = nil
    ) -> some View {
        if visibility.map(settingsViewModel.isDevelopSliderVisible) ?? true {
            EditSliderRow(
                label: label,
                value: value,
                range: range,
                step: step,
                gradientColors: gradientColors,
                formatter: formatter,
                onEditingChanged: { editing in
                    let persistenceIntent = interactiveRender.setSliderInteraction(active: editing)
                    onSliderEditingChanged?(editing)
                    if persistenceIntent == .commit {
                        commitEditAdjustments()
                    }
                },
                onDragValueChanged: settingsMutator.map { mutator in
                    { dragValue in
                        var settings = activeCameraRaw ?? CameraRawSettings()
                        mutator(&settings, dragValue)
                        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                            pipeline.updateParams(settingsForPipeline(settings))
                            metalSession.requestRedraw()
                        }
                        if isDevelopComparisonActive {
                            scheduleDevelopComparisonRender(overrideSettings: settings, interactive: true)
                        }
                    }
                },
                onReset: onReset.map { resetFn in
                    {
                        resetFn()
                        commitEditAdjustments()
                    }
                },
                showReset: showReset
            )
        }
    }

    // MARK: - Global Adjustment Sliders

    @ViewBuilder
    private var globalAdjustmentSliders: some View {
        if canShowRAWDecodeOverrideControl {
            rawDecodeProfileControl
        }
        ForEach(settingsViewModel.developSectionOrder) { section in
            developPanelSection(section)
        }
    }

    @ViewBuilder
    private var rawDecodeProfileControl: some View {
        HStack(spacing: 6) {
            Text("RAW Decode")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Picker("", selection: rawDecodeProfileBinding) {
                Text("Default (\(settingsViewModel.rawDecodeProfile.title))")
                    .tag(RAWDecodeProfile?.none)
                Divider()
                ForEach(RAWDecodeProfile.allCases) { profile in
                    Text(profile.title)
                        .tag(Optional(profile))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .help("Override the RAW decode profile for this photo only. Default follows Settings ▸ RAW.")

            if activeCameraRaw?.rawDecodeProfile != nil {
                Button {
                    rawDecodeProfileBinding.wrappedValue = nil
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Use default RAW decode profile (\(settingsViewModel.rawDecodeProfile.title))")
            }
        }
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func developPanelSection(_ section: DevelopPanelSection) -> some View {
        switch section {
        case .color:
            colorDevelopSection
        case .exposure:
            exposureDevelopSection
        case .detail:
            detailDevelopSection
        case .toneCurve:
            toneCurveDevelopSection
        case .hsl:
            hslDevelopSection
        case .anonymizer:
            anonymizerDevelopSection
        case .filmEmulation:
            filmDevelopSection
        }
    }

    @ViewBuilder
    private var colorDevelopSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            // ── Color ──
            colorSectionHeader
            Divider()

            if usesIncrementalWhiteBalance {
                sliderRow(
                    String(localized: "WB Temp"),
                    value: whiteBalanceTemperatureBinding,
                    range: DevelopWhiteBalanceSessionCoordinator.incrementalTemperatureRange,
                    step: 1,
                    gradientColors: [.blue, .yellow],
                    formatter: signedIntString,
                    settingsMutator: { settings, value in
                        settings.whiteBalance = "Custom"
                        settings.incrementalTemperature = Int(value.rounded())
                    },
                    onReset: {
                        resetWhiteBalanceTemperature()
                    },
                    showReset: activeCameraRaw?.incrementalTemperature != nil
                )
            } else {
                kelvinTemperatureSliderRow
            }

            if hasUnrepresentableWhiteBalance {
                Label(
                    "This image's Adobe Camera Raw white balance is colder than 2000 K, which isn't supported here. It's shown clamped to 2000 K.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            sliderRow(
                String(localized: "Tint"),
                value: whiteBalanceTintBinding,
                range: -150...150,
                step: 1,
                gradientColors: [.green, .pink],
                formatter: signedIntString,
                settingsMutator: { [usesIncrementalWhiteBalance] settings, value in
                    _ = whiteBalanceSession.setDisplayedTint(
                        value,
                        usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                        in: &settings
                    )
                },
                onReset: {
                    updateCameraRaw { cameraRaw in
                        whiteBalanceSession.resetTint(
                            usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                            in: &cameraRaw
                        )
                    }
                },
                showReset: usesIncrementalWhiteBalance
                    ? activeCameraRaw?.incrementalTint != nil
                    : activeCameraRaw?.tint != nil
            )

            sliderRow(String(localized: "Saturation"), value: toneSliderBinding(\.saturation), range: -100...100, step: 1, gradientColors: [.gray, .red], formatter: signedIntString, visibility: .saturation, settingsMutator: { $0.saturation = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.saturation).wrappedValue = 0
            })
            sliderRow(String(localized: "Vibrance"), value: toneSliderBinding(\.vibrance), range: -100...100, step: 1, gradientColors: [.gray, .orange], formatter: signedIntString, visibility: .vibrance, settingsMutator: { $0.vibrance = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.vibrance).wrappedValue = 0
            })
            sliderRow(String(localized: "Density"), value: toneSliderBinding(\.globalDensity), range: -100...100, step: 1, gradientColors: [.white, .black], formatter: signedIntString, visibility: .density, settingsMutator: { $0.globalDensity = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.globalDensity).wrappedValue = 0
            })
        }
    }

    @ViewBuilder
    private var exposureDevelopSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            // ── Exposure ──
            exposureSectionHeader
            Divider()

            sliderRow(
                String(localized: "Exposure"),
                value: exposureBinding,
                range: -5...5,
                step: 0.01,
                formatter: { signedDoubleString($0, precision: 2) },
                settingsMutator: { $0.exposure2012 = ($1 * 100).rounded() / 100 },
                onReset: {
                    exposureBinding.wrappedValue = 0
                }
            )

            sliderRow(String(localized: "Contrast"), value: toneSliderBinding(\.contrast2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .contrast, settingsMutator: { $0.contrast2012 = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.contrast2012).wrappedValue = 0
            })
            sliderRow(String(localized: "Highlights"), value: toneSliderBinding(\.highlights2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .highlights, settingsMutator: { $0.highlights2012 = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.highlights2012).wrappedValue = 0
            })
            sliderRow(String(localized: "Shadows"), value: toneSliderBinding(\.shadows2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .shadows, settingsMutator: { $0.shadows2012 = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.shadows2012).wrappedValue = 0
            })
            sliderRow(String(localized: "Whites"), value: toneSliderBinding(\.whites2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .whites, settingsMutator: { $0.whites2012 = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.whites2012).wrappedValue = 0
            })
            sliderRow(String(localized: "Blacks"), value: toneSliderBinding(\.blacks2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .blacks, settingsMutator: { $0.blacks2012 = Int($1.rounded()) }, onReset: {
                toneSliderBinding(\.blacks2012).wrappedValue = 0
            })
            sliderRow(
                String(localized: "Highlight Recovery"),
                value: toneSliderBinding(\.highlightReconstruction),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))" },
                settingsMutator: {
                    let v = Int($1.rounded())
                    $0.highlightReconstruction = v > 0 ? v : nil
                },
                onReset: {
                    toneSliderBinding(\.highlightReconstruction).wrappedValue = 0
                }
            )
            .help("Reconstructs detail and suppresses clipping color casts in partially clipped highlights before tone mapping")
        }
    }

    @ViewBuilder
    private var detailDevelopSection: some View {
        if settingsViewModel.isDevelopSliderGroupVisible(.detail) {
            VStack(alignment: .leading, spacing: 4) {
                // ── Detail ──
                sectionHeader(String(localized: "Detail"), isMuted: sectionMuteBinding(.detail), hasAdjustments: hasDetailAdjustments, onReset: resetDetailAdjustments)
                    .padding(.top, 2)
                Divider()

                sliderRow(String(localized: "Sharpness"), value: toneSliderBinding(\.sharpness), range: 0...150, step: 1, formatter: { "\(Int($0.rounded()))" }, visibility: .sharpness, settingsMutator: { $0.sharpness = Int($1.rounded()) }, onReset: {
                    toneSliderBinding(\.sharpness).wrappedValue = 0
                })
                sliderRow(String(localized: "Clarity"), value: toneSliderBinding(\.clarity2012), range: -100...100, step: 1, formatter: signedIntString, visibility: .clarity, settingsMutator: { $0.clarity2012 = Int($1.rounded()) }, onReset: {
                    toneSliderBinding(\.clarity2012).wrappedValue = 0
                })
                sliderRow(String(localized: "Dehaze"), value: toneSliderBinding(\.dehaze), range: -100...100, step: 1, formatter: signedIntString, visibility: .dehaze, settingsMutator: { $0.dehaze = Int($1.rounded()) }, onReset: {
                    toneSliderBinding(\.dehaze).wrappedValue = 0
                })
            }
        }
    }

    @ViewBuilder
    private var toneCurveDevelopSection: some View {
        if settingsViewModel.isDevelopSliderVisible(.toneCurve) {
            // ── Tone Curve ──
            CurveEditorView(
                toneCurve: toneCurveBinding,
                isMuted: sectionMuteBinding(.toneCurve),
                onDragCurveChanged: { dragCurve in
                    var settings = activeCameraRaw ?? CameraRawSettings()
                    settings.toneCurve = dragCurve
                    if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                        pipeline.updateParams(settingsForPipeline(settings))
                        metalSession.requestRedraw()
                    }
                    if isDevelopComparisonActive {
                        scheduleDevelopComparisonRender(overrideSettings: settings, interactive: true)
                    }
                },
                onEditingChanged: { editing in
                    interactiveRender.setSliderInteraction(active: editing)
                    if !editing {
                        commitEditAdjustments()
                    }
                },
                onMuteToggled: {
                    renderPreview()
                }
            )
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var hslDevelopSection: some View {
        if settingsViewModel.isDevelopSliderVisible(.hsl) {
            VStack(alignment: .leading, spacing: 4) {
                // ── Hue / Saturation / Density ──
                sectionHeader(String(localized: "Hue / Saturation / Density"), isMuted: sectionMuteBinding(.hsl), hasAdjustments: hasHSLAdjustments, onReset: resetHSLAdjustments)
                    .padding(.top, 2)
                Divider()

                HSLAdjustmentView(
                    adjustments: hslAdjustmentsBinding,
                    onEditingChanged: { editing in
                        interactiveRender.setSliderInteraction(active: editing)
                    },
                    onDragChanged: { adjustments in
                        var settings = activeCameraRaw ?? CameraRawSettings()
                        settings.hslAdjustments = adjustments.isEmpty ? nil : adjustments
                        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
                            pipeline.updateParams(settingsForPipeline(settings))
                            metalSession.requestRedraw()
                        }
                        if isDevelopComparisonActive {
                            scheduleDevelopComparisonRender(overrideSettings: settings, interactive: true)
                        }
                    },
                    onDragEnded: {
                        commitEditAdjustments()
                    }
                )
            }
        }
    }

    @ViewBuilder
    private var filmDevelopSection: some View {
        if settingsViewModel.isDevelopSliderGroupVisible(.film) {
            VStack(alignment: .leading, spacing: 4) {
                // ── Film Emulation ──
                sectionHeader(
                    String(localized: "Film Emulation"),
                    isMuted: sectionMuteBinding(.film),
                    hasAdjustments: hasFilmAdjustments,
                    onReset: resetFilmAdjustments
                )
                .padding(.top, 2)
                Divider()

                sliderRow(
                    String(localized: "Film Grain"),
                    value: filmSliderBinding(\.grain),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .filmGrain,
                    settingsMutator: { setFilmValue(&$0, keyPath: \.grain, value: $1) },
                    onReset: { filmSliderBinding(\.grain).wrappedValue = 0 }
                )
                sliderRow(
                    String(localized: "Grain Size"),
                    value: filmGrainCoarsenessBinding,
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .filmGrainCoarseness,
                    settingsMutator: { setFilmGrainCoarseness(&$0, value: $1) },
                    onReset: { filmGrainCoarsenessBinding.wrappedValue = 35 },
                    showReset: (activeCameraRaw?.filmEmulation?.grainCoarseness).map { $0 != 35 } ?? false
                )
                .disabled((activeCameraRaw?.filmEmulation?.grain ?? 0) <= 0)
                sliderRow(
                    String(localized: "Halation"),
                    value: filmSliderBinding(\.halation),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .halation,
                    settingsMutator: { setFilmValue(&$0, keyPath: \.halation, value: $1) },
                    onReset: { filmSliderBinding(\.halation).wrappedValue = 0 }
                )
                sliderRow(
                    String(localized: "Bloom"),
                    value: filmSliderBinding(\.bloom),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .bloom,
                    settingsMutator: { setFilmValue(&$0, keyPath: \.bloom, value: $1) },
                    onReset: { filmSliderBinding(\.bloom).wrappedValue = 0 }
                )
                sliderRow(
                    String(localized: "Vignette"),
                    value: filmSliderBinding(\.vignette, range: -100...100),
                    range: -100...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .vignette,
                    settingsMutator: { setFilmValue(&$0, keyPath: \.vignette, value: $1, range: -100...100) },
                    onReset: { filmSliderBinding(\.vignette, range: -100...100).wrappedValue = 0 }
                )
                sliderRow(
                    String(localized: "Edge Blur"),
                    value: filmSliderBinding(\.edgeBlur),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))" },
                    visibility: .edgeBlur,
                    settingsMutator: { setFilmValue(&$0, keyPath: \.edgeBlur, value: $1) },
                    onReset: { filmSliderBinding(\.edgeBlur).wrappedValue = 0 }
                )
            }
        }
    }

    @ViewBuilder
    private var anonymizerDevelopSection: some View {
        if settingsViewModel.isDevelopSliderGroupVisible(.privacy) {
            VStack(alignment: .leading, spacing: 4) {
                // ── Anonymizer ──
                HStack(spacing: 6) {
                    Text("Anonymizer")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .onTapGesture(count: 2) {
                            if hasAnonymizerAdjustments { resetAnonymizerAdjustments() }
                        }
                    Toggle("Enable anonymizer", isOn: anonymizerEnabledBinding)
                        .labelsHidden()
                        .controlSize(.mini)
                        .help("Enable the Redact anonymizer at its default settings")
                    Spacer()
                    Button {
                        resetAnonymizerAdjustments()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasAnonymizerAdjustments)
                    .help("Reset anonymizer")
                    .accessibilityLabel("Reset anonymizer")
                }
                .padding(.top, 2)
                Divider()

                if anonymizerEnabledBinding.wrappedValue && !anonymizerBlackOutBinding.wrappedValue {
                    redactAnonymizerControls(.global)
                }

                Toggle("Black out", isOn: anonymizerBlackOutBinding)
                    .toggleStyle(.checkbox)
                    .disabled(!anonymizerEnabledBinding.wrappedValue)
                    .help("Fill this region with solid black instead of the distortion, blur and mosaic layers")
            }
        }
    }

    // MARK: - Redact Anonymizer Controls

    private func redactParameters(_ access: AnonymizerSettingsAccess) -> RedactParameters {
        access.get(activeCameraRaw)?.redactParameters ?? .defaults
    }

    private func redactBinding<Value>(
        _ access: AnonymizerSettingsAccess,
        _ keyPath: WritableKeyPath<RedactParameters, Value>,
        actionName: String? = nil,
        commit: Bool = false
    ) -> Binding<Value> {
        Binding(
            get: { redactParameters(access)[keyPath: keyPath] },
            set: { newValue in
                updateCameraRaw(actionName: actionName) { cameraRaw in
                    access.updateParameters(in: &cameraRaw) { $0[keyPath: keyPath] = newValue }
                }
                if commit { commitEditAdjustments() }
            }
        )
    }

    /// Blur After Mosaic also switches Blur Radius between its two defaults (20 ↔ 40), like
    /// the plugin; customized radii are kept.
    private func redactBlurAfterMosaicBinding(_ access: AnonymizerSettingsAccess) -> Binding<Bool> {
        Binding(
            get: { redactParameters(access).blurAfterMosaic },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Blur After Mosaic")) { cameraRaw in
                    access.updateParameters(in: &cameraRaw) { p in
                        p.blurAfterMosaic = newValue
                        p.blurRadius = RedactDefaults.blurRadiusForOrderChange(
                            p.blurRadius, blurAfterMosaic: newValue
                        )
                    }
                }
                commitEditAdjustments()
            }
        )
    }

    private func redactFrostColorBinding(_ access: AnonymizerSettingsAccess) -> Binding<Color> {
        Binding(
            get: {
                let c = redactParameters(access).frostColor
                return Color(.sRGB, red: c.red, green: c.green, blue: c.blue)
            },
            set: { newValue in
                guard let rgb = NSColor(newValue).usingColorSpace(.sRGB) else { return }
                let color = AnonymizerColor(
                    red: Double(rgb.redComponent),
                    green: Double(rgb.greenComponent),
                    blue: Double(rgb.blueComponent)
                )
                updateCameraRaw(actionName: String(localized: "Frost Colour")) { cameraRaw in
                    access.updateParameters(in: &cameraRaw) { $0.frostColor = color }
                }
                commitEditAdjustments()
            }
        )
    }

    private func redactSlider(
        _ label: String,
        _ access: AnonymizerSettingsAccess,
        _ keyPath: WritableKeyPath<RedactParameters, Double>,
        range: ClosedRange<Double>,
        step: Double,
        defaultValue: Double,
        unit: String = ""
    ) -> some View {
        sliderRow(
            label,
            value: redactBinding(access, keyPath),
            range: range,
            step: step,
            formatter: { value in
                let text = step < 1 ? String(format: "%.1f", value) : "\(Int(value.rounded()))"
                return text + unit
            },
            visibility: .anonymizer,
            settingsMutator: { settings, value in
                access.updateParameters(in: &settings) { $0[keyPath: keyPath] = value }
            },
            onReset: {
                redactBinding(access, keyPath).wrappedValue = defaultValue
            },
            showReset: redactParameters(access)[keyPath: keyPath] != defaultValue
        )
    }

    /// The Redact Anonymizer parameter set (the plugin's still-image dialog): layer switches,
    /// the three layer strengths, mosaic shape, cell/colour noise, desaturation, Blur After
    /// Mosaic, the Frosted Glass finish and the seed. Shown for an enabled, non-Black-Out
    /// anonymizer on the Global layer or a mask.
    @ViewBuilder
    private func redactAnonymizerControls(_ access: AnonymizerSettingsAccess) -> some View {
        let parameters = redactParameters(access)
        HStack(spacing: 10) {
            Text("Layers")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Distortion", isOn: redactBinding(
                access, \.distortionEnabled, actionName: String(localized: "Distortion Layer"), commit: true
            ))
            Toggle("Blur", isOn: redactBinding(
                access, \.blurEnabled, actionName: String(localized: "Blur Layer"), commit: true
            ))
            Toggle("Mosaic", isOn: redactBinding(
                access, \.mosaicEnabled, actionName: String(localized: "Mosaic Layer"), commit: true
            ))
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .help("Switch a layer off to see what the others do. Switch every layer back on before exporting.")

        if parameters.hasNoActiveLayer {
            Label("No layer is on, so this region isn't anonymized.", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }

        if parameters.distortionEnabled {
            redactSlider(
                String(localized: "Distortion"), access, \.distortionAmount,
                range: RedactDefaults.distortionAmountRange, step: 1,
                defaultValue: RedactDefaults.distortionAmount
            )
            redactSlider(
                String(localized: "Distortion Scale"), access, \.distortionScale,
                range: RedactDefaults.distortionScaleRange, step: 1,
                defaultValue: RedactDefaults.distortionScale
            )
        }
        if parameters.blurEnabled {
            redactSlider(
                String(localized: "Blur Radius"), access, \.blurRadius,
                range: RedactDefaults.blurRadiusRange, step: 1,
                defaultValue: parameters.blurAfterMosaic
                    ? RedactDefaults.blurAfterMosaicRadius : RedactDefaults.blurRadius
            )
        }
        if parameters.mosaicEnabled {
            redactSlider(
                String(localized: "Mosaic Size"), access, \.mosaicSize,
                range: RedactDefaults.mosaicSizeRange, step: 1,
                defaultValue: RedactDefaults.mosaicSize
            )
            Picker("Shape", selection: redactBinding(
                access, \.mosaicShape, actionName: String(localized: "Mosaic Shape"), commit: true
            )) {
                Text("Square").tag(AnonymizerMosaicShape.square)
                Text("Triangle").tag(AnonymizerMosaicShape.triangle)
                Text("Hexagon").tag(AnonymizerMosaicShape.hexagon)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            redactSlider(
                String(localized: "Cell Noise"), access, \.cellNoise,
                range: RedactDefaults.noiseRange, step: 0.5,
                defaultValue: RedactDefaults.cellNoise, unit: "%"
            )
            .help("Random brightness offset per mosaic cell, so cells no longer match the source averages")
            redactSlider(
                String(localized: "Colour Noise"), access, \.colorNoise,
                range: RedactDefaults.noiseRange, step: 0.5,
                defaultValue: RedactDefaults.colorNoise, unit: "%"
            )
            .help("Random hue shift per mosaic cell")
        }
        redactSlider(
            String(localized: "Desaturate"), access, \.desaturate,
            range: RedactDefaults.percentRange, step: 1,
            defaultValue: RedactDefaults.desaturate, unit: "%"
        )
        .help("Removes colour, for example to hide skin tone or clothing colour")

        Toggle("Blur after mosaic", isOn: redactBlurAfterMosaicBinding(access))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .help("Distort, then mosaic, then blur: softens the cell edges")
        Toggle("Frosted glass", isOn: redactBinding(
            access, \.frostedGlass, actionName: String(localized: "Frosted Glass"), commit: true
        ))
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .help("Finishes the result as frosted glass: extra blur, a lift toward the frost colour and a still grain")
        if parameters.frostedGlass {
            redactSlider(
                String(localized: "Frost Amount"), access, \.frostAmount,
                range: RedactDefaults.percentRange, step: 1,
                defaultValue: RedactDefaults.frostAmount, unit: "%"
            )
            ColorPicker("Frost colour", selection: redactFrostColorBinding(access), supportsOpacity: false)
                .controlSize(.small)
        }

        HStack(spacing: 6) {
            Text("Seed \(parameters.seed)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            Button("Randomize") {
                let seed = RedactDefaults.randomSeed()
                updateCameraRaw(actionName: String(localized: "Randomize Seed")) { cameraRaw in
                    access.updateParameters(in: &cameraRaw) { $0.seed = seed }
                }
                commitEditAdjustments()
            }
            .controlSize(.small)
            .help("Pick a new random distortion and noise pattern")
        }
    }

    // MARK: - Section Headers

    private func sectionMuteBinding(_ section: DevelopSectionMute) -> Binding<Bool> {
        Binding(
            get: { sectionMutes.isMuted(section) },
            set: { sectionMutes.setMuted($0, for: section) }
        )
    }

    private func sectionHeader(
        _ title: String,
        isMuted: Binding<Bool>,
        hasAdjustments: Bool = false,
        onReset: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .onTapGesture(count: 2) {
                    if hasAdjustments { onReset?() }
                }
            Spacer()
            Button {
                isMuted.wrappedValue.toggle()
                renderPreview()
            } label: {
                Image(systemName: isMuted.wrappedValue ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(isMuted.wrappedValue ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(isMuted.wrappedValue ? "Show \(title.lowercased())" : "Hide \(title.lowercased())")
            .accessibilityLabel(isMuted.wrappedValue ? "Show \(title.lowercased())" : "Hide \(title.lowercased())")
            if let onReset {
                Button {
                    onReset()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!hasAdjustments)
                .help("Reset \(title.lowercased())")
                .accessibilityLabel("Reset \(title.lowercased())")
            }
        }
    }

    /// Color section header — like `sectionHeader(String(localized: "Color"), …)` but with the white-balance
    /// eyedropper toggle next to the title (Camera Raw places the WB tool atop the panel).
    private var colorSectionHeader: some View {
        HStack(spacing: 6) {
            Text("Color")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .onTapGesture(count: 2) {
                    if hasColorAdjustments { resetColorAdjustments() }
                }
            Button {
                toggleWhiteBalancePicker()
            } label: {
                Image(systemName: "eyedropper.halffull")
                    .font(.system(size: 11))
                    .foregroundStyle(whiteBalanceSession.isPickerActive ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canEditGlobalLayer || metalPipeline?.hasSourceTexture != true)
            .help("Set white balance from the image — click a neutral grey, or drag to average an area")
            .accessibilityLabel("Set white balance from the image")
            Spacer()
            Button {
                sectionMutes.toggle(.color)
                renderPreview()
            } label: {
                Image(systemName: sectionMutes.isMuted(.color) ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(sectionMutes.isMuted(.color) ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(sectionMutes.isMuted(.color) ? "Show color" : "Hide color")
            .accessibilityLabel(sectionMutes.isMuted(.color) ? "Show color" : "Hide color")
            Button {
                resetColorAdjustments()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!hasColorAdjustments)
            .help("Reset color")
            .accessibilityLabel("Reset color")
        }
    }

    private func toggleWhiteBalancePicker() {
        let isActive = whiteBalanceSession.togglePicker()
        // Picking samples the full-frame preview; the crop tool reframes the layout, so
        // close it first to keep the screen→image mapping the simple fitted viewport.
        if isActive, showCropControls {
            toggleCropControls()
        }
    }

    private var whiteBalanceDragRectangleBinding: Binding<CGRect?> {
        Binding(
            get: { whiteBalanceSession.dragRectangle },
            set: { whiteBalanceSession.dragRectangle = $0 }
        )
    }

    /// Map a preview-pane rectangle to source pixels, average it, and solve for the WB
    /// temperature/tint that neutralises that colour. Sampling + solve run off-main; the
    /// resulting values are applied back on the main actor.
    /// Map a preview-pane rectangle to a region of `sourceCIImage` (the pre-WB source the
    /// shader samples). Pane → viewport UV (`uv = origin + norm·size`, matching the shader),
    /// then UV (top-left origin) → CIImage extent (bottom-left origin) with a Y flip.
    private func sourceRegion(
        forPaneRect rect: CGRect, paneSize: CGSize,
        viewportOrigin vpOrigin: SIMD2<Float>, viewportSize vpSize: SIMD2<Float>,
        rotationDegrees: Double
    ) -> CGRect? {
        guard let source = sourceCIImage else { return nil }
        return whiteBalanceSession.sourceRegion(
            forPaneRect: rect,
            paneSize: paneSize,
            viewportOrigin: vpOrigin,
            viewportSize: vpSize,
            rotationRadians: rotationDegrees * .pi / 180,
            sourceExtent: source.extent
        )
    }

    /// Synchronous averaged-colour probe for the eyedropper's live readout (debug HUD).
    /// Returns the same linear value that would be fed to the solver for this pane rect.
    private func probeLinearRGB(
        forPaneRect rect: CGRect, paneSize: CGSize,
        viewportOrigin vpOrigin: SIMD2<Float>, viewportSize vpSize: SIMD2<Float>,
        rotationDegrees: Double = 0
    ) -> SIMD3<Float>? {
        guard let source = sourceCIImage,
              let region = sourceRegion(forPaneRect: rect, paneSize: paneSize,
                                        viewportOrigin: vpOrigin, viewportSize: vpSize,
                                        rotationDegrees: rotationDegrees) else { return nil }
        return Self.averageLinearRGB(of: source, in: region)
    }

    private func performWhiteBalancePick(
        inPaneRect rect: CGRect, paneSize: CGSize,
        viewportOrigin vpOrigin: SIMD2<Float>, viewportSize vpSize: SIMD2<Float>,
        rotationDegrees: Double = 0
    ) {
        guard let source = sourceCIImage, let pipeline = metalPipeline, pipeline.hasSourceTexture,
              let region = sourceRegion(forPaneRect: rect, paneSize: paneSize,
                                        viewportOrigin: vpOrigin, viewportSize: vpSize,
                                        rotationDegrees: rotationDegrees),
              let request = whiteBalanceSession.beginPickRequest() else { return }

        Task {
            let solved = await Task.detached(priority: .userInitiated) { () -> (temperature: Double, tint: Double)? in
                guard let rgb = Self.averageLinearRGB(of: source, in: region) else { return nil }
                return pipeline.solveWhiteBalance(forNeutralLinearRGB: rgb)
            }.value
            guard let solved,
                  whiteBalanceSession.consumePickResult(
                    requestID: request.id,
                    imageURL: request.imageURL
                  ) else { return }
            applyPickedWhiteBalance(temperatureKelvin: solved.temperature, tint: solved.tint)
        }
    }

    private func applyPickedWhiteBalance(temperatureKelvin: Double, tint: Double) {
        var persistenceIntent = DevelopWhiteBalancePersistenceIntent.previewOnly
        updateCameraRaw(actionName: String(localized: "White Balance")) { cameraRaw in
            persistenceIntent = whiteBalanceSession.applyPickedWhiteBalance(
                temperatureKelvin: temperatureKelvin,
                tint: tint,
                usesIncrementalWhiteBalance: usesIncrementalWhiteBalance,
                in: &cameraRaw
            )
        }
        if persistenceIntent == .commit {
            commitEditAdjustments()
        }
    }

    private var canRunAutoDraft: Bool {
        canEditSingleImage
            && isSelectedImageMetadataReady
            && sourceCIImage != nil
            && !isDecodingFullResolution
            && !isDevelopVersionTransitioning
            && !isRunningAutoDraft
    }

    private func cancelAutoDevelopDraft() {
        autoDraftTask?.cancel()
        autoDraftTask = nil
        autoDraftRequestID = nil
        isRunningAutoDraft = false
    }

    private func runAutoDevelopDraft(options: AutoDevelopDraftOptions) {
        guard canRunAutoDraft,
              let imageURL = selectedImageURL,
              let source = sourceCIImage else { return }

        cancelAutoDevelopDraft()
        let requestID = UUID()
        autoDraftRequestID = requestID
        isRunningAutoDraft = true

        let usesIncremental = usesIncrementalWhiteBalance
        let isRawSource = SupportedImageFormats.isRaw(url: imageURL) && !isEditingEmbeddedRAWPreview
        let context = AutoDevelopSourceContext(
            usesIncrementalWhiteBalance: usesIncremental,
            asShotNeutralTemperature: asShotTemperatureKelvin,
            asShotNeutralTint: asShotTintValue,
            sourceHasHDRHeadroom: isRawSource,
            exifOrientation: selectedImageOrientation
        )
        let existingSettings = metadataViewModel.editingMetadata.cameraRaw
        let vlmAdvisor: AutoDevelopVLMAdvisor = options.mode == .advanced
            ? AutoDevelopVLMAdvisor.live(backend: AutoDevelopVLMAdvisor.resolveConfiguredVisionBackend())
            : .disabled

        autoDraftTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> AutoDevelopDraftResult? in
                guard !Task.isCancelled else { return nil }
                return await AutoDevelopDraftService().generateDraftAsync(
                    for: source,
                    context: context,
                    existingSettings: existingSettings,
                    options: options,
                    vlmAdvisor: vlmAdvisor
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled,
                  autoDraftRequestID == requestID,
                  selectedImageURL == imageURL else { return }

            autoDraftTask = nil
            autoDraftRequestID = nil
            isRunningAutoDraft = false

            guard let result else {
                workspaceSession.showNotice(String(localized: "Could not compute auto draft"))
                return
            }

            updateCameraRaw(actionName: options.actionName) { cameraRaw in
                cameraRaw = result.applying(
                    to: cameraRaw,
                    options: options,
                    usesIncrementalWhiteBalance: usesIncremental
                )
            }
            renderPreview()
            guard commitEditAdjustments() else { return }
            workspaceSession.showNotice(result.diagnostics.summaryNotice)
        }
    }

    /// Average a region of a linear extended-sRGB CIImage to a single colour, returned in
    /// the same working space the WB matrix operates in.
    nonisolated private static func averageLinearRGB(of image: CIImage, in region: CGRect) -> SIMD3<Float>? {
        let clipped = region.intersection(image.extent)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1,
              let filter = CIFilter(name: "CIAreaAverage") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgRect: clipped), forKey: kCIInputExtentKey)
        guard let output = filter.outputImage else { return nil }
        var pixel = [Float](repeating: 0, count: 4)
        CameraRawApproximation.ciContext.render(
            output, toBitmap: &pixel, rowBytes: 16,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBAf, colorSpace: CameraRawApproximation.workingColorSpace
        )
        return SIMD3<Float>(pixel[0], pixel[1], pixel[2])
    }

    private var exposureSectionHeader: some View {
        HStack(spacing: 6) {
            Text("Exposure")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .onTapGesture(count: 2) {
                    if hasExposureAdjustments { resetExposureAdjustments() }
                }
            Spacer()
            Button {
                sectionMutes.toggle(.exposure)
                renderPreview()
            } label: {
                Image(systemName: sectionMutes.isMuted(.exposure) ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(sectionMutes.isMuted(.exposure) ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(sectionMutes.isMuted(.exposure) ? "Show exposure adjustments" : "Hide exposure adjustments")
            .accessibilityLabel(sectionMutes.isMuted(.exposure) ? "Show exposure adjustments" : "Hide exposure adjustments")
            Button {
                resetExposureAdjustments()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!hasExposureAdjustments)
            .help("Reset exposure")
            .accessibilityLabel("Reset exposure")
            Text("HDR")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHDREnabled ? Color.orange : Color.secondary.opacity(0.5))
                .underline(isHoveringHDR)
                .onHover { hovering in
                    isHoveringHDR = hovering
                }
                .onTapGesture {
                    toggleHDRMode()
                }
                .help(hdrToggleHelp)
                .accessibilityLabel("HDR")
                .accessibilityValue(isHDREnabled ? "On" : "Off")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    toggleHDRMode()
                }
        }
        .padding(.top, 2)
    }

    // MARK: - Mask UI

    /// The editing layer chain shown as a horizontal strip of cards — input (leftmost) to
    /// output (rightmost). Each card is a muted thumbnail with a type icon; cards select on
    /// tap, drag to reorder (the global node included), and expose mute/invert/delete via a
    /// context menu and the action row below.
    private var maskSelectorBar: some View {
        let order = resolvedLayerOrder
        return VStack(alignment: .leading, spacing: 4) {
            VStack(spacing: 3) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(order, id: \.self) { ref in
                            layerCard(ref)
                        }
                        addLayerButton
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 1)
                }
                .scrollPosition($layerStripScrollPosition)
                .onScrollGeometryChange(for: LayerStripScrollMetrics.self) { geometry in
                    LayerStripScrollMetrics(
                        contentOffsetX: geometry.contentOffset.x - geometry.contentInsets.leading,
                        contentWidth: geometry.contentSize.width,
                        containerWidth: geometry.containerSize.width
                    )
                } action: { _, newValue in
                    layerStripScrollMetrics = newValue
                }
                .overlay(alignment: .topLeading) {
                    if layerStripScrollMetrics.canScrollLeft {
                        layerStripScrollEdgeButton(direction: .left)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if layerStripScrollMetrics.canScrollRight {
                        layerStripScrollEdgeButton(direction: .right)
                    }
                }

                if layerStripScrollMetrics.hasOverflow {
                    layerStripHorizontalIndicator
                }
            }
            if DevelopLayerLimits.exceedsMaskLimit(metadataViewModel.editingMetadata.cameraRaw) {
                Label(
                    "Only the first \(DevelopLayerLimits.maxEnabledMasks) enabled mask/adjustment layers render. Disable or delete layers to see the rest.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
            if DevelopLayerLimits.exceedsWatermarkLimit(metadataViewModel.editingMetadata.cameraRaw) {
                Label(
                    "Only the first \(DevelopLayerLimits.maxEnabledWatermarks) enabled watermark layers render. Disable or delete watermarks to see the rest.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let id = selectedMaskID {
                maskActionRow(id)
            } else if let id = selectedWatermarkID {
                watermarkActionRow(id)
            }
        }
    }

    /// Resolves the selected mask's effective spatial shape (following `linkedMaskID`).
    private var selectedMaskResolvedShape: MaskAdjustment? {
        guard let id = selectedMaskID,
              let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
              let mask = masks.first(where: { $0.id == id }) else { return nil }
        return mask.resolvedMaskShape(in: masks)
    }

    /// Whether the currently-selected layer is a freeform brush mask (and not an AI mask).
    private var selectedMaskIsBrush: Bool {
        guard let shape = selectedMaskResolvedShape else { return false }
        return shape.brush != nil && shape.aiMask == nil
    }

    /// Whether the selected mask is a persisted Vision/SAM subject/object matte.
    private var selectedMaskIsAI: Bool {
        selectedMaskResolvedShape?.aiMask != nil
    }

    /// Whether the selected mask is an ACR-compatible linear gradient.
    private var selectedMaskIsLinearGradient: Bool {
        guard let shape = selectedMaskResolvedShape else { return false }
        return shape.linearGradient != nil && shape.brush == nil && shape.aiMask == nil
    }

    /// Secondary Global layers share the adjustment payload with masks, but cover the complete
    /// frame and therefore have no geometry toolbar, outline, invert, or matte affordance.
    private var selectedMaskIsFullFrame: Bool {
        guard let id = selectedMaskID else { return false }
        return metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .first(where: { $0.id == id })?.isFullFrame == true
    }

    private func aiMaskToolbar(id: UUID?) -> some View {
        let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []
        let resolvedShape = id.flatMap { maskID in
            masks.first(where: { $0.id == maskID })?.resolvedMaskShape(in: masks)
        }
        let shapeID = resolvedShape?.id ?? id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let id {
                    maskMattePreviewIcon(systemName: LayerKind.aiMask.systemImage, maskID: id)
                } else {
                    Image(systemName: LayerKind.aiMask.systemImage)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                Text("AI Mask").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button(aiMaskSelection.isRefining ? "Done" : isSelectingAIMask ? "Cancel" : "Select Again") {
                    if isSelectingAIMask {
                        cancelAIMaskSelection()
                    } else if aiMaskTarget.isOneClick {
                        performOneClickAIMask(target: aiMaskTarget, replacing: shapeID)
                    } else {
                        startAIMaskSelection(replacing: shapeID)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isGeneratingAIMask)
            }

            HStack(spacing: 4) {
                ForEach(AIMaskTarget.oneClickCases, id: \.self) { oneClick in
                    let isActive = resolvedShape?.aiMask?.resolvedTarget == oneClick
                        && !isSelectingAIMask
                    Button {
                        performOneClickAIMask(target: oneClick, replacing: shapeID)
                    } label: {
                        Text(oneClick.title)
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(isActive ? .accentColor : nil)
                    .controlSize(.small)
                    .disabled(isGeneratingAIMask)
                    .help(oneClickAIMaskHelp(for: oneClick))
                }
            }

            HStack(spacing: 4) {
                ForEach(AIMaskTarget.interactiveCases, id: \.self) { interactive in
                    let isActive = (isSelectingAIMask && !aiMaskSelection.isRefining && aiMaskTarget == interactive)
                        || (!isSelectingAIMask && resolvedShape?.aiMask?.resolvedTarget == interactive)
                    Button {
                        startAIMaskSelection(replacing: shapeID, target: interactive)
                    } label: {
                        Text(interactive.title)
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(isActive ? .accentColor : nil)
                    .controlSize(.small)
                    .disabled(isGeneratingAIMask)
                    .help(interactive == .object
                          ? (aiMaskModels.isInstalled(.object)
                             ? "Click or drag a box around any object (SAM 2.1 Large)"
                             : "Click a foreground object (Apple Vision)")
                          : "Click a person to mask them")
                }
            }

            if let shapeID, !isSelectingAIMask || aiMaskSelection.isRefining {
                if resolvedShape?.aiMask?.resolvedTarget.isOneClick != true {
                    aiMaskPointModeButtons(id: shapeID)
                }
                let hasBrushEdits = resolvedShape?.brush?.strokes.isEmpty == false
                HStack(spacing: 6) {
                    Button {
                        if isSelectingAIMask { cancelAIMaskSelection() }
                        maskInteraction.toggleBrushPainting()
                        if isBrushPainting { whiteBalanceSession.deactivatePicker() }
                        syncMaskOverlayTarget()
                    } label: {
                        Label(
                            isBrushPainting ? "Done Brushing" : "Refine with Brush",
                            systemImage: "paintbrush.pointed"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isBrushPainting ? .accentColor : .gray)
                    .controlSize(.small)
                    .help("Paint Add/Erase brush strokes directly onto this AI mask (shortcut: B)")

                    if hasBrushEdits {
                        Button("Clear Brush") {
                            clearMaskBrushStrokes(shapeID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Remove brush refinements and keep the AI matte")
                    }
                }
            }

            let usesSAMForActiveMask = AIMaskEngine.effective(
                for: aiMaskTarget,
                hasPromptBox: resolvedShape?.aiMask?.promptBox != nil
            ) == .sam21
            if usesSAMForActiveMask, !aiMaskTarget.isOneClick, aiMaskTarget != .face {
                Picker("Size", selection: Binding(
                    get: { aiMaskSelection.selectionSize },
                    set: { applyAIMaskSelectionSize($0, to: shapeID) }
                )) {
                    ForEach(AIMaskSelectionSize.allCases, id: \.self) { size in
                        Text(size.title).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isGeneratingAIMask)
                .help("SAM proposes a part, a larger part and the whole of what you click. Auto keeps its best guess; Small, Medium and Large pick by area.")
            }

            if let shapeID,
               let index = masks.firstIndex(where: { $0.id == shapeID }),
               let aiMask = masks[index].aiMask {
                sliderRow(
                    String(localized: "Black point"),
                    value: aiMaskBlackPointBinding(index),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))%" },
                    settingsMutator: { settings, value in
                        setAIMaskBlackPoint(value, index: index, settings: &settings)
                    },
                    onReset: {
                        aiMaskBlackPointBinding(index).wrappedValue = 0
                    }
                )

                sliderRow(
                    String(localized: "White point"),
                    value: aiMaskWhitePointBinding(index),
                    range: 0...100,
                    step: 1,
                    formatter: { "\(Int($0.rounded()))%" },
                    settingsMutator: { settings, value in
                        setAIMaskWhitePoint(value, index: index, settings: &settings)
                    },
                    onReset: {
                        aiMaskWhitePointBinding(index).wrappedValue = 100
                    },
                    showReset: aiMask.resolvedWhitePoint < 0.999999
                )

                sliderRow(
                    String(localized: "Blur"),
                    value: aiMaskBlurBinding(index),
                    range: 0...2,
                    step: 0.05,
                    formatter: { $0.formatted(.number.precision(.fractionLength(2)).grouping(.never)) + "%" },
                    settingsMutator: { settings, value in
                        setAIMaskBlur(value, index: index, settings: &settings)
                    },
                    onReset: {
                        aiMaskBlurBinding(index).wrappedValue = 0
                    }
                )
            }

            Text(aiMaskModelStatusCaption)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)

            if let downloadableKind = aiMaskDownloadableModelKindForActiveTarget {
                if case .downloading = aiMaskModels.state(for: downloadableKind) {
                    EmptyView()
                } else {
                    Button {
                        aiMaskModels.download(downloadableKind)
                    } label: {
                        Label(
                            "Download \(downloadableKind.modelTitle) (\(downloadableKind.downloadSizeText))",
                            systemImage: "arrow.down.circle"
                        )
                        .font(.system(size: 10, weight: .medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var aiMaskDownloadableModelKindForActiveTarget: AIMaskModelKind? {
        switch aiMaskTarget {
        case .subject, .background:
            return aiMaskModels.isInstalled(.subject) ? nil : .subject
        case .sky:
            return aiMaskModels.isInstalled(.sky) ? nil : .sky
        case .object, .automatic:
            return aiMaskModels.isInstalled(.object) ? nil : .object
        case .person, .face:
            return nil
        }
    }

    private func oneClickAIMaskHelp(for target: AIMaskTarget) -> String {
        switch target {
        case .subject:
            return aiMaskModels.isInstalled(.subject)
                ? String(localized: "Select the main subject in one click (BiRefNet Lite 1024)")
                : String(localized: "Select the main subject in one click (Apple Vision)")
        case .background:
            return aiMaskModels.isInstalled(.subject)
                ? String(localized: "Select the background in one click (BiRefNet Lite 1024)")
                : String(localized: "Select the background in one click (Apple Vision)")
        case .sky:
            return aiMaskModels.isInstalled(.sky)
                ? String(localized: "Select the sky in one click (SkySeg + Guided Filter)")
                : String(localized: "Click to download the Sky model and enable one-click Sky masking")
        default:
            return target.title
        }
    }

    private var aiMaskModelStatusCaption: String {
        if let downloadableKind = aiMaskDownloadableModelKindForActiveTarget,
           case .downloading = aiMaskModels.state(for: downloadableKind) {
            return String(localized: "Downloading \(downloadableKind.modelTitle)…")
        }
        switch aiMaskTarget {
        case .subject, .background:
            return aiMaskModels.isInstalled(.subject)
                ? String(localized: "Using BiRefNet Lite 1024 for high-resolution subject and hair edges.")
                : String(localized: "Using Apple Vision. Download BiRefNet Lite for finer hair and edges.")
        case .sky:
            return aiMaskModels.isInstalled(.sky)
                ? String(localized: "Using SkySeg with Oklab color-guided edge refinement.")
                : String(localized: "Download SkySeg to enable one-click Sky masking.")
        case .object, .automatic:
            return aiMaskModels.isInstalled(.object)
                ? String(localized: "Using SAM 2.1 Large with color-guided edges. Click or drag a box around any object.")
                : String(localized: "Using Apple Vision. Download SAM 2.1 Large for click and drag-box object selection.")
        case .person:
            return String(localized: "Using Apple Vision's dedicated person-instance model.")
        case .face:
            return String(localized: "Using Vision face detection to isolate the clicked face.")
        }
    }

    /// Add/Subtract extend an AI mask with more clicks. Masks made before clicks were recorded
    /// have no recipe to replay, so they must be reselected first.
    private func aiMaskPointModeButtons(id: UUID) -> some View {
        let canRefine = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .first(where: { $0.id == id })?.aiMask?.canRefineWithPoints == true
        let activeMode = aiMaskSelection.refiningMaskID == id ? aiMaskSelection.pointMode : nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
            ForEach([AIMaskPointMode.add, .subtract], id: \.self) { mode in
                Button {
                    if activeMode == mode {
                        cancelAIMaskSelection()
                    } else {
                        startAIMaskRefinement(of: id, mode: mode)
                    }
                } label: {
                    Label(
                        mode == .add ? "Add" : "Subtract",
                        systemImage: mode == .add ? "plus.circle" : "minus.circle"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(activeMode == mode ? .accentColor : nil)
                .controlSize(.small)
                .help(mode == .add
                      ? "Click more of the subject, or another subject, to add it to this mask. Option-click subtracts."
                      : "Click a region to remove it from this mask. Shift-click adds.")
                .accessibilityIdentifier(mode == .add ? "aiMask.points.add" : "aiMask.points.subtract")
            }
            }
            .disabled(!canRefine || isGeneratingAIMask)

            if !canRefine {
                Text("Use Select Again to enable Add and Subtract on this mask.")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func aiMaskBlackPointBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      masks.indices.contains(index) else { return 0 }
                return (masks[index].aiMask?.resolvedBlackPoint ?? 0) * 100
            },
            set: { value in
                updateCameraRaw { settings in
                    setAIMaskBlackPoint(value, index: index, settings: &settings)
                }
            }
        )
    }

    private func aiMaskWhitePointBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      masks.indices.contains(index) else { return 100 }
                return (masks[index].aiMask?.resolvedWhitePoint ?? 1) * 100
            },
            set: { value in
                updateCameraRaw { settings in
                    setAIMaskWhitePoint(value, index: index, settings: &settings)
                }
            }
        )
    }

    private func aiMaskBlurBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      masks.indices.contains(index) else { return 0 }
                return (masks[index].aiMask?.resolvedBlurRadius ?? 0) * 100
            },
            set: { value in
                updateCameraRaw { settings in
                    setAIMaskBlur(value, index: index, settings: &settings)
                }
            }
        )
    }

    private func setAIMaskBlackPoint(
        _ value: Double, index: Int, settings: inout CameraRawSettings
    ) {
        guard let masks = settings.localAdjustments, index < masks.count,
              var aiMask = masks[index].aiMask else { return }
        let maximum = max(0, aiMask.resolvedWhitePoint - 0.01)
        let normalized = min(max(value / 100, 0), maximum)
        aiMask.blackPoint = normalized <= 0.000001 ? nil : normalized
        settings.localAdjustments?[index].aiMask = aiMask
    }

    private func setAIMaskWhitePoint(
        _ value: Double, index: Int, settings: inout CameraRawSettings
    ) {
        guard let masks = settings.localAdjustments, index < masks.count,
              var aiMask = masks[index].aiMask else { return }
        let minimum = min(1, aiMask.resolvedBlackPoint + 0.01)
        let normalized = min(max(value / 100, minimum), 1)
        aiMask.whitePoint = normalized >= 0.999999 ? nil : normalized
        settings.localAdjustments?[index].aiMask = aiMask
    }

    private func setAIMaskBlur(
        _ value: Double, index: Int, settings: inout CameraRawSettings
    ) {
        guard let masks = settings.localAdjustments, index < masks.count,
              var aiMask = masks[index].aiMask else { return }
        let normalized = min(max(value / 100, 0), 0.02)
        aiMask.blurRadius = normalized <= 0.000001 ? nil : normalized
        settings.localAdjustments?[index].aiMask = aiMask
    }

    /// Brush-settings toolbar, shown while the brush tool is active or a brush mask is selected.
    /// The "Paint" toggle mirrors the bare-`B` shortcut so the tool is discoverable without it;
    /// the sliders describe what's about to be painted (already-painted strokes keep their own).
    private var brushToolbar: some View {
        @Bindable var maskInteraction = maskInteraction

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if selectedMaskIsBrush, let id = selectedMaskID {
                    maskMattePreviewIcon(systemName: "paintbrush.pointed", maskID: id)
                } else {
                    Image(systemName: "paintbrush.pointed")
                        .frame(width: 20, height: 20)
                }
                Text("Brush").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button {
                    maskInteraction.toggleBrushPainting()
                    if isBrushPainting { whiteBalanceSession.deactivatePicker() }
                    syncMaskOverlayTarget()
                } label: {
                    Text(isBrushPainting ? "Painting" : "Paint")
                        .frame(minWidth: 54)
                }
                .buttonStyle(.borderedProminent)
                .tint(isBrushPainting ? .accentColor : .gray)
                .controlSize(.small)
                .help("Toggle the paint tool (shortcut: B)")
            }
            Picker("", selection: $maskInteraction.brushErase) {
                Text("Add").tag(false)
                Text("Erase").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Switch between Add and Erase brush mode (shortcut: X)")
            brushSlider(String(localized: "Size", comment: "Brush setting"), value: $maskInteraction.brushRadius, range: DevelopMaskInteractionCoordinator.brushRadiusRange)
            brushSlider(String(localized: "Hardness", comment: "Brush setting"), value: $maskInteraction.brushHardness, range: 0...1)
            brushSlider(String(localized: "Flow", comment: "Brush setting"), value: $maskInteraction.brushFlow, range: 0.05...1)
            if let shape = selectedMaskResolvedShape, shape.brush?.strokes.isEmpty == false {
                HStack {
                    Spacer()
                    Button("Clear Strokes") {
                        clearMaskBrushStrokes(shape.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Erase all painted brush strokes while keeping layer adjustments")
                }
            }
            Text(isBrushPainting ? "Drag to paint · [ ] size · Shift+[ ] hardness · X add/erase · Shift-click line · B exit."
                                 : "Turn on Paint (or press B), then drag on the image.")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func linkedMaskBanner(maskID: UUID, sourceMask: MaskAdjustment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("Linked to \(sourceMask.name)")
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
            Spacer()
            Button("Source") {
                selectedLayer = .mask(sourceMask.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Select the linked source mask")
            Button("Unlink") {
                unlinkMask(maskID)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Detach into an independent copy of this mask")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func linearGradientMaskToolbar(index: Int, id: UUID) -> some View {
        let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []
        let shape = masks.indices.contains(index) ? masks[index].resolvedMaskShape(in: masks) : nil
        let shapeID = shape?.id ?? id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                maskMattePreviewIcon(systemName: LayerKind.linearGradient.systemImage, maskID: id)
                Text("Linear Gradient").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button {
                    flipLinearGradient(shapeID)
                } label: {
                    Label("Flip", systemImage: "arrow.up.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Swap the 100% and 0% ends of the gradient")
            }
            Text("Drag the outer handles to rotate or widen the transition (hold Shift to snap 15°). Drag the center pin to move.")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func luminanceRangeSection(index: Int) -> some View {
        let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []
        if masks.indices.contains(index) {
            let current = masks[index].luminanceRange?.clamped() ?? LuminanceRangeMask()
            let isActive = !current.isFullRange
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            luminanceRangeExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(luminanceRangeExpanded ? 90 : 0))
                                .frame(width: 10)
                            Text("Luminance Range")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                            if !luminanceRangeExpanded && isActive {
                                Text("\(Int((current.minLuminance * 100).rounded()))–\(Int((current.maxLuminance * 100).rounded()))%")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(luminanceRangeExpanded ? "Collapse luminance range" : "Expand luminance range")
                    .accessibilityLabel("Luminance Range")
                    .accessibilityValue(luminanceRangeExpanded ? "Expanded" : "Collapsed")

                    if isActive {
                        maskMattePreviewIcon(systemName: "circle.lefthalf.filled", maskID: masks[index].id)
                        Button("Reset") {
                            updateCameraRaw(actionName: String(localized: "Reset Luminance Range")) { cameraRaw in
                                cameraRaw.localAdjustments?[index].luminanceRange = nil
                            }
                            commitEditAdjustments()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor)
                    }
                }
                if luminanceRangeExpanded {
                    sliderRow(
                        String(localized: "Shadows"),
                        value: Binding(
                            get: { current.minLuminance * 100 },
                            set: { value in
                                updateCameraRaw(actionName: String(localized: "Luminance Range")) { cameraRaw in
                                    var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                    range.minLuminance = min(max(value / 100, 0), range.maxLuminance)
                                    cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                }
                            }
                        ),
                        range: 0...100,
                        step: 1,
                        formatter: { "\(Int($0.rounded()))%" },
                        settingsMutator: { settings, value in
                            var range = settings.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                            range.minLuminance = min(max(value / 100, 0), range.maxLuminance)
                            settings.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                        },
                        onReset: {
                            updateCameraRaw(actionName: String(localized: "Reset Luminance Min")) { cameraRaw in
                                var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                range.minLuminance = 0
                                cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                            }
                            commitEditAdjustments()
                        },
                        showReset: current.minLuminance > 0.005
                    )
                    sliderRow(
                        String(localized: "Highlights"),
                        value: Binding(
                            get: { current.maxLuminance * 100 },
                            set: { value in
                                updateCameraRaw(actionName: String(localized: "Luminance Range")) { cameraRaw in
                                    var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                    range.maxLuminance = max(min(value / 100, 1), range.minLuminance)
                                    cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                }
                            }
                        ),
                        range: 0...100,
                        step: 1,
                        formatter: { "\(Int($0.rounded()))%" },
                        settingsMutator: { settings, value in
                            var range = settings.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                            range.maxLuminance = max(min(value / 100, 1), range.minLuminance)
                            settings.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                        },
                        onReset: {
                            updateCameraRaw(actionName: String(localized: "Reset Luminance Max")) { cameraRaw in
                                var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                range.maxLuminance = 1
                                cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                            }
                            commitEditAdjustments()
                        },
                        showReset: current.maxLuminance < 0.995
                    )
                    Group {
                        sliderRow(
                            String(localized: "Smoothness"),
                            value: Binding(
                                get: { ((current.featherLow + current.featherHigh) * 0.5) * 200 },
                                set: { value in
                                    updateCameraRaw(actionName: String(localized: "Luminance Feather")) { cameraRaw in
                                        var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                        let f = min(max(value / 200, 0), 0.5)
                                        range.featherLow = f
                                        range.featherHigh = f
                                        cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                    }
                                }
                            ),
                            range: 0...100,
                            step: 1,
                            formatter: { "\(Int($0.rounded()))%" },
                            settingsMutator: { settings, value in
                                var range = settings.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                let f = min(max(value / 200, 0), 0.5)
                                range.featherLow = f
                                range.featherHigh = f
                                settings.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                            },
                            onReset: {
                                updateCameraRaw(actionName: String(localized: "Reset Luminance Smoothness")) { cameraRaw in
                                    var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                    range.featherLow = 0.1
                                    range.featherHigh = 0.1
                                    cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                }
                                commitEditAdjustments()
                            },
                            showReset: isActive && abs(((current.featherLow + current.featherHigh) * 0.5) - 0.1) > 0.005
                        )
                        sliderRow(
                            String(localized: "Feather"),
                            value: Binding(
                                get: { current.spatialFeather * 100 },
                                set: { value in
                                    updateCameraRaw(actionName: String(localized: "Luminance Spatial Feather")) { cameraRaw in
                                        var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                        range.spatialFeather = min(max(value / 100, 0), 1)
                                        cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                    }
                                }
                            ),
                            range: 0...100,
                            step: 1,
                            formatter: { "\(Int($0.rounded()))%" },
                            settingsMutator: { settings, value in
                                var range = settings.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                range.spatialFeather = min(max(value / 100, 0), 1)
                                settings.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                            },
                            onReset: {
                                updateCameraRaw(actionName: String(localized: "Reset Luminance Feather")) { cameraRaw in
                                    var range = cameraRaw.localAdjustments?[index].luminanceRange ?? LuminanceRangeMask()
                                    range.spatialFeather = 0
                                    cameraRaw.localAdjustments?[index].luminanceRange = range.isFullRange ? nil : range.clamped()
                                }
                                commitEditAdjustments()
                            },
                            showReset: isActive && current.spatialFeather > 0.005
                        )
                    }
                    .disabled(!isActive)
                    .opacity(isActive ? 1 : 0.45)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Shared controls for the ACR-compatible ellipse and Photo Agent's rounded-rectangle
    /// extension. At 100% corners the two renderings are identical; lowering the value keeps
    /// the CircularGradient fallback for ACR while Photo Agent renders the extended shape.
    private func analyticMaskToolbar(index: Int, id: UUID) -> some View {
        let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []
        let shape = index < masks.count ? masks[index].resolvedMaskShape(in: masks) : nil
        let shapeIndex = shape.flatMap { resolved in
            masks.firstIndex(where: { $0.id == resolved.id })
        } ?? index
        let geometry = shape?.geometry ?? EllipseMaskGeometry()
        let kind: LayerKind = geometry.isStandardEllipse ? .ellipseMask : .rectangleMask
        let title = geometry.isStandardEllipse ? String(localized: "Ellipse Mask") : String(localized: "Rectangle Mask")

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                maskMattePreviewIcon(systemName: kind.systemImage, maskID: id)
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer()
            }

            sliderRow(
                String(localized: "Corner radius"),
                value: maskCornerRadiusBinding(shapeIndex),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))%" },
                settingsMutator: { settings, value in
                    guard let count = settings.localAdjustments?.count, shapeIndex < count else { return }
                    let normalized = min(max(value / 100, 0), 1)
                    settings.localAdjustments?[shapeIndex].geometry.cornerRadius =
                        normalized >= 0.999999 ? nil : normalized
                    // Like the Metal preview, the AppKit outline intentionally reads a
                    // transient geometry while a high-frequency slider drag bypasses the
                    // observed model. Keep both previews on the same live value.
                    dragMaskGeometry = settings.localAdjustments?[shapeIndex].geometry
                },
                onSliderEditingChanged: { editing in
                    if !editing {
                        // EditSlider commits its final value to the binding before sending
                        // the editing-ended callback, so the model is authoritative again.
                        dragMaskGeometry = nil
                    }
                },
                onReset: {
                    maskCornerRadiusBinding(shapeIndex).wrappedValue = 100
                },
                showReset: maskCornerRadiusBinding(shapeIndex).wrappedValue < 99.5
            )

            sliderRow(
                String(localized: "Feather"),
                value: maskGeometryBinding(shapeIndex, \.feather),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))" },
                settingsMutator: { settings, value in
                    guard let count = settings.localAdjustments?.count, shapeIndex < count else { return }
                    settings.localAdjustments?[shapeIndex].geometry.feather = value.rounded()
                    // Keep the AppKit mask overlay's feather guides in sync with the
                    // Metal preview during high-frequency slider drags.
                    dragMaskGeometry = settings.localAdjustments?[shapeIndex].geometry
                },
                onSliderEditingChanged: { editing in
                    if !editing {
                        dragMaskGeometry = nil
                    }
                },
                onReset: {
                    maskGeometryBinding(shapeIndex, \.feather).wrappedValue = 50
                },
                showReset: abs(maskGeometryBinding(shapeIndex, \.feather).wrappedValue - 50) > 0.5
            )

            Text("100% is the ACR ellipse; lower values are a Photo Agent extension.")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Shared hover affordance for every mask type. Future mask tools can opt into the same
    /// matte behavior by using this icon rather than owning preview state themselves.
    private func maskMattePreviewIcon(systemName: String, maskID: UUID) -> some View {
        Image(systemName: systemName)
            .foregroundStyle(maskMattePreviewMaskID == maskID ? Color.primary : Color.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
            .onHover { isHovering in
                setMaskMattePreview(maskID: maskID, visible: isHovering)
            }
            .help("Hover to preview the mask matte")
    }

    private func brushSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10))
                .frame(width: 58, alignment: .leading)
            Slider(value: value, in: range)
                .accessibilityLabel("Brush \(label)")
                .accessibilityValue(String(format: "%.0f%%", value.wrappedValue / range.upperBound * 100))
            Text(String(format: "%.0f%%", value.wrappedValue / range.upperBound * 100))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }

    /// Resolved processing order of the current edit (defaults to `[.global]` when there are
    /// no settings yet), driving both the card strip and the render pipeline.
    private var resolvedLayerOrder: [LayerRef] {
        (metadataViewModel.editingMetadata.cameraRaw ?? CameraRawSettings()).resolvedLayerOrder()
    }

    /// UUID of the selected mask, or nil when Global is selected / the mask was deleted.
    private var selectedMaskID: UUID? {
        if case .mask(let id) = selectedLayer,
           metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.contains(where: { $0.id == id }) == true {
            return id
        }
        return nil
    }

    /// UUID of the selected watermark layer, or nil when a different layer is selected / the
    /// layer was deleted.
    private var selectedWatermarkID: UUID? {
        if case .watermark(let id) = selectedLayer,
           metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.contains(where: { $0.id == id }) == true {
            return id
        }
        return nil
    }

    private var addLayerButton: some View {
        let atLimit = !canAddMaskLayer
        return Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            GridRow {
                addLayerTile(kind: .ellipseMask, tint: .blue, help: String(localized: "Add ellipse mask (J)"), atMaskLimit: atLimit) {
                    addNewMask()
                }
                addLayerTile(kind: .linearGradient, tint: .blue, help: String(localized: "Add linear gradient mask (G)"), atMaskLimit: atLimit) {
                    addNewLinearGradientMask()
                }
                addLayerTile(kind: .brushMask, tint: .blue, help: String(localized: "Add brush mask (B)"), atMaskLimit: atLimit) {
                    guard addNewBrushMask() != nil else { return }
                    maskInteraction.beginBrushPainting()
                    whiteBalanceSession.deactivatePicker()
                    syncMaskOverlayTarget()
                }
                addLayerTile(
                    kind: .aiMask, tint: .blue, help: String(localized: "Select a person or object with AI"), atMaskLimit: atLimit
                ) {
                    startAIMaskSelection()
                }
            }
            GridRow {
                addGlobalLayerTile(atMaskLimit: atLimit)
                addLayerTile(kind: .colorTransform, tint: .green, help: String(localized: "Add LUT or CST layer"), atMaskLimit: atLimit) {
                    addNewColorTransformLayer()
                }
                addLayerTile(kind: .watermark, tint: .yellow, help: String(localized: "Add watermark layer"),
                             atMaskLimit: !canAddWatermarkLayer,
                             limitMessage: DevelopLayerLimits.watermarkLimitReachedMessage) {
                    addNewWatermarkLayer()
                }
                Color.clear
                    .frame(width: 26, height: 26)
            }
        }
        .frame(width: 116, height: 56)
    }

    /// Six launchers occupy a compact 3×2 slot. Every launcher uses the same dashed-square
    /// treatment; a quiet background tint groups local, global, and overlay layer types.
    private func addLayerTile(
        kind: LayerKind,
        tint: Color,
        help: String,
        atMaskLimit: Bool = false,
        limitMessage: String = DevelopLayerLimits.limitReachedMessage,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: kind.systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(tint.opacity(hoveredAddLayerKind == kind ? 0.22 : 0.1))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [2]))
                        .foregroundStyle(.secondary)
                )
                // The whole frame is the hit area, not just the (stroked) border + icon pixels.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(atMaskLimit)
        .onHover { hoveredAddLayerKind = $0 ? kind : nil }
        .help(atMaskLimit ? limitMessage : help)
        .accessibilityLabel(help)
    }

    private func addGlobalLayerTile(atMaskLimit: Bool) -> some View {
        Button {
            addNewGlobalLayer()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.green.opacity(
                            hoveredAddLayerKind == .secondaryGlobal ? 0.22 : 0.1
                        ))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [2]))
                        .foregroundStyle(.secondary)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(atMaskLimit)
        .onHover { hoveredAddLayerKind = $0 ? .secondaryGlobal : nil }
        .help(atMaskLimit ? DevelopLayerLimits.limitReachedMessage : String(localized: "Add Global adjustment layer"))
        .accessibilityLabel("Add Global adjustment layer")
    }

    private enum LayerStripScrollDirection {
        case left
        case right
    }

    @ViewBuilder
    private func layerStripScrollEdgeButton(direction: LayerStripScrollDirection) -> some View {
        let isLeft = direction == .left
        Button {
            let step = max(120, layerStripScrollMetrics.containerWidth * 0.7)
            let nextX: CGFloat = isLeft
                ? max(0, layerStripScrollMetrics.contentOffsetX - step)
                : min(layerStripScrollMetrics.maxOffsetX, layerStripScrollMetrics.contentOffsetX + step)
            withAnimation(.easeInOut(duration: 0.2)) {
                layerStripScrollPosition.scrollTo(x: nextX)
            }
        } label: {
            ZStack(alignment: isLeft ? .leading : .trailing) {
                LinearGradient(
                    colors: [
                        Color(nsColor: .underPageBackgroundColor),
                        Color(nsColor: .underPageBackgroundColor).opacity(0.85),
                        Color(nsColor: .underPageBackgroundColor).opacity(0)
                    ],
                    startPoint: isLeft ? .leading : .trailing,
                    endPoint: isLeft ? .trailing : .leading
                )

                Image(systemName: isLeft ? "chevron.left" : "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 18, height: 28)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
                    .padding(isLeft ? .leading : .trailing, 2)
            }
            .frame(width: 28, height: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isLeft ? "Scroll layers left" : "Scroll layers right to see more layers and add controls")
        .accessibilityLabel(isLeft ? "Scroll layers left" : "Scroll layers right")
    }

    private var layerStripHorizontalIndicator: some View {
        GeometryReader { proxy in
            let trackWidth = max(1, proxy.size.width)
            let thumbWidth = max(24, trackWidth * layerStripScrollMetrics.thumbWidthFraction)
            let travel = max(0, trackWidth - thumbWidth)
            let offsetX = travel * layerStripScrollMetrics.scrollProgress

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: thumbWidth)
                    .offset(x: offsetX)
            }
        }
        .frame(height: 3)
        .padding(.horizontal, 1)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func layerCard(_ ref: LayerRef) -> some View {
        let mask = maskFor(ref)
        let watermark = watermarkFor(ref)
        let isSelected = ref == selectedLayer
        let isDeletable = ref != .global
        let showsHoverDelete = hoveredLayer == ref && isDeletable && draggingLayer == nil
        let muted = mask.map { !$0.enabled } ?? watermark.map { !$0.enabled } ?? false
        let allMasks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []
        let resolvedKind: LayerKind = {
            if let mask {
                if mask.colorTransform != nil || mask.isFullFrame { return mask.layerKind }
                return mask.resolvedMaskShape(in: allMasks).layerKind
            }
            return watermark?.layerKind ?? .global
        }()
        let kind: LayerKind = resolvedKind

        VStack(spacing: 3) {
            ZStack {
                Group {
                    if let img = previewSession.layerCardThumbnail ?? sourceImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Color.secondary.opacity(0.25))
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .saturation(0)
                .brightness(hoveredLayer == ref ? 0.18 : -0.05)
                .opacity(muted ? 0.3 : 0.6)

                Image(systemName: kind.systemImage)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
            }
            .frame(width: 56, height: 56)
            .overlay(alignment: .bottomTrailing) {
                if let watermark, watermarkStore.isAssetMissing(watermark.libraryAssetID) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.7), radius: 1)
                        .padding(3)
                        .help("Missing watermark — its image was deleted from the library or hasn't synced yet")
                        .accessibilityLabel("Missing watermark")
                }
            }
            .overlay(alignment: .bottomLeading) {
                if mask?.linkedMaskID != nil {
                    Image(systemName: "link")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .shadow(color: .black.opacity(0.8), radius: 1)
                        .padding(3)
                }
            }
            .overlay(alignment: .topLeading) {
                if mask?.inverted == true {
                    Image(systemName: "circle.righthalf.filled")
                        .font(.system(size: 9))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: 1)
                        .padding(3)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showsHoverDelete {
                    Button {
                        deleteLayer(ref)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Color.black.opacity(0.72), in: Circle())
                            .overlay(
                                Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.75)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(3)
                    .help("Delete \(layerName(ref, mask: mask))")
                    .accessibilityLabel("Delete \(layerName(ref, mask: mask))")
                } else if muted {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.red)
                        .shadow(color: .black.opacity(0.7), radius: 1)
                        .padding(3)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(dropTargetLayer == ref && draggingLayer != ref ? Color.accentColor.opacity(0.7) : .clear, lineWidth: 2)
            )

            Text(layerName(ref, mask: mask))
                .font(.system(size: 9))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .frame(width: 60)
                .onTapGesture(count: 2) {
                    beginLayerRename(ref)
                }
        }
        .contentShape(Rectangle())
        .opacity(draggingLayer == ref ? 0.4 : 1)
        .onHover { isHovering in
            if isHovering {
                hoveredLayer = ref
                if draggingLayer != nil, NSEvent.pressedMouseButtons == 0 {
                    draggingLayer = nil
                    dropTargetLayer = nil
                }
            } else if hoveredLayer == ref {
                hoveredLayer = nil
            }
        }
        .onTapGesture { selectedLayer = ref }
        .onDrag {
            draggingLayer = ref
            return NSItemProvider(object: layerRefString(ref) as NSString)
        }
        .onDrop(
            of: [.text],
            isTargeted: Binding(
                get: { dropTargetLayer == ref },
                set: { dropTargetLayer = $0 ? ref : (dropTargetLayer == ref ? nil : dropTargetLayer) }
            )
        ) { providers in
            guard let provider = providers.first,
                  provider.canLoadObject(ofClass: NSString.self) else {
                draggingLayer = nil
                dropTargetLayer = nil
                return false
            }
            let fallbackDragged = draggingLayer
            draggingLayer = nil
            dropTargetLayer = nil
            _ = provider.loadObject(ofClass: NSString.self) { item, _ in
                let token = (item as? String) ?? (item as? NSString as String?)
                Task { @MainActor in
                    let dragged = token.flatMap(LayerRef.init(token:)) ?? fallbackDragged
                    guard let dragged else { return }
                    dropLayer(dragged, onto: ref)
                }
            }
            return true
        }
        .contextMenu {
            if let mask {
                Button("Rename…") { beginLayerRename(ref) }
                Button(mask.enabled ? "Mute" : "Enable") { toggleMaskEnabled(mask.id) }
                if !mask.isFullFrame {
                    Button(mask.inverted ? "Normal (inside mask)" : "Invert (outside mask)") {
                        toggleMaskInverted(mask.id)
                    }
                }
                Divider()
                Button("Duplicate") { duplicateMask(mask.id, invert: false) }
                    .disabled(!canAddMaskLayer)
                if !mask.isFullFrame {
                    Button("Duplicate & Invert") { duplicateMask(mask.id, invert: true) }
                        .disabled(!canAddMaskLayer)
                    Button("Link to New Layer") { linkMaskToNewLayer(mask.id, invert: false) }
                        .disabled(!canAddMaskLayer)
                    Button("Link & Invert to New Layer") { linkMaskToNewLayer(mask.id, invert: true) }
                        .disabled(!canAddMaskLayer)
                    let linkCandidates = (metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? [])
                        .filter { $0.id != mask.id && !$0.isFullFrame && $0.linkedMaskID != mask.id }
                    if !linkCandidates.isEmpty {
                        Menu("Link to Existing Mask") {
                            ForEach(linkCandidates) { candidate in
                                Button(candidate.name) {
                                    setLinkedMask(mask.id, targetID: candidate.id)
                                }
                            }
                        }
                    }
                    if mask.linkedMaskID != nil {
                        Button("Unlink Mask") { unlinkMask(mask.id) }
                    }
                }
                if mask.hasAdjustments && mask.colorTransform == nil {
                    Divider()
                    Button("Reset Adjustments") { resetMaskAdjustments(mask.id) }
                }
                Divider()
                Button("Delete", role: .destructive) {
                    deleteLayer(ref)
                }
            } else if let watermark {
                Button("Rename…") { beginLayerRename(ref) }
                Button(watermark.enabled ? "Mute" : "Enable") { toggleWatermarkEnabled(watermark.id) }
                Divider()
                Button("Delete", role: .destructive) {
                    deleteLayer(ref)
                }
            }
        }
        .help(layerName(ref, mask: mask))
        // One selectable button per layer for VoiceOver (tap selects; the context menu holds
        // rename/mute/invert/delete).
        .accessibilityElement(children: .combine)
        .accessibilityLabel(muted ? String(localized: "\(layerName(ref, mask: mask)), muted") : layerName(ref, mask: mask))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectedLayer = ref }
    }

    /// Mute / invert / delete controls for the selected mask, shown beneath the strip.
    @ViewBuilder
    private func maskActionRow(_ id: UUID) -> some View {
        if let mask = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.first(where: { $0.id == id }) {
            HStack(spacing: 4) {
                if !mask.isFullFrame {
                    Button {
                        toggleMaskInverted(id)
                    } label: {
                        Image(systemName: "circle.dashed.inset.filled")
                            .font(.system(size: 11))
                            .foregroundStyle(mask.inverted ? Color.accentColor : Color.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(mask.inverted ? "Invert mask — currently applies outside the mask" : "Invert mask — currently applies inside the mask")
                    .accessibilityLabel(mask.inverted ? "Mask Inverted" : "Invert Mask")
                }

                Button {
                    toggleMaskEnabled(id)
                } label: {
                    Image(systemName: mask.enabled ? "eye" : "eye.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(mask.enabled ? Color.secondary : Color.red)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(mask.enabled ? "Mute mask effect" : "Enable mask effect")
                .accessibilityLabel(mask.enabled ? "Mute Mask" : "Enable Mask")

                if !mask.isFullFrame {
                    Button {
                        showsMaskOutlines.toggle()
                        if !showsMaskOutlines {
                            metalPipeline?.updateOverlayParams(geometry: nil, visible: false)
                        }
                    } label: {
                        Image(systemName: "circle.dashed")
                            .font(.system(size: 11))
                            .foregroundStyle(showsMaskOutlines ? Color.secondary : Color.red)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(showsMaskOutlines ? "Hide all mask outlines" : "Show mask outlines")
                    .accessibilityLabel(showsMaskOutlines ? "Hide Mask Outlines" : "Show Mask Outlines")

                    Button {
                        maskInteraction.cycleOverlayDisplayMode()
                        syncMaskOverlayTarget()
                    } label: {
                        Image(systemName: maskInteraction.overlayDisplayMode == .matte
                              ? "circle.lefthalf.filled"
                              : "square.on.square.dashed")
                            .font(.system(size: 11))
                            .foregroundStyle(maskInteraction.overlayDisplayMode == .auto
                                             ? Color.secondary
                                             : (maskInteraction.overlayDisplayMode == .redTint ? Color.red : Color.accentColor))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(maskInteraction.overlayDisplayMode == .auto
                          ? "Show mask overlay (O: red tint, Shift+O: cycle matte)"
                          : maskInteraction.overlayDisplayMode == .redTint
                            ? "Overlay: Red tint — click to switch to B&W matte"
                            : "Overlay: B&W matte — click to turn off")
                    .accessibilityLabel("Cycle Mask Overlay")
                }

                Button {
                    duplicateMask(id, invert: false)
                } label: {
                    Image(systemName: "plus.square.on.square")
                        .font(.system(size: 11))
                        .foregroundStyle(canAddMaskLayer ? Color.secondary : Color.secondary.opacity(0.35))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!canAddMaskLayer)
                .help("Duplicate mask layer")
                .accessibilityLabel("Duplicate Mask")

                if mask.hasAdjustments && mask.colorTransform == nil {
                    Button {
                        resetMaskAdjustments(id)
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Reset mask adjustments (keeps mask shape)")
                    .accessibilityLabel("Reset Mask Adjustments")
                }

                Spacer()

                Button {
                    deleteSelectedMask()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Delete mask")
                .accessibilityLabel("Delete Mask")
            }
            .padding(.horizontal, 2)
        }
    }

    private func maskFor(_ ref: LayerRef) -> MaskAdjustment? {
        guard case .mask(let id) = ref else { return nil }
        return metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.first { $0.id == id }
    }

    private func watermarkFor(_ ref: LayerRef) -> WatermarkLayer? {
        guard case .watermark(let id) = ref else { return nil }
        return metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.first { $0.id == id }
    }

    private func layerName(_ ref: LayerRef, mask: MaskAdjustment?) -> String {
        switch ref {
        case .global:    return String(localized: "Global", comment: "The global (whole-image) adjustment layer")
        case .mask:      return mask?.name ?? String(localized: "Mask")
        case .watermark: return watermarkFor(ref)?.name ?? String(localized: "Watermark")
        }
    }

    private func beginLayerRename(_ ref: LayerRef) {
        layerSession.beginRename(ref, in: metadataViewModel.editingMetadata.cameraRaw)
    }

    private func cancelLayerRename() {
        layerSession.cancelRename()
    }

    private func commitLayerRename() {
        guard var settings = metadataViewModel.editingMetadata.cameraRaw else {
            layerSession.cancelRename()
            return
        }
        guard layerSession.commitRename(in: &settings) == .commit else { return }
        updateCameraRaw(actionName: String(localized: "Rename Layer")) { $0 = settings }
        commitEditAdjustments()
    }

    private func layerRefString(_ ref: LayerRef) -> String {
        ref.token
    }

    /// Reorders the layer chain so `dragged` takes `target`'s slot. A single `updateCameraRaw`
    /// keeps it to one undo step.
    private func dropLayer(_ dragged: LayerRef, onto target: LayerRef) {
        guard var settings = metadataViewModel.editingMetadata.cameraRaw,
              layerSession.reorder(dragged, onto: target, in: &settings) == .commit else {
            return
        }
        updateCameraRaw(actionName: String(localized: "Reorder Layers")) { $0 = settings }
        commitEditAdjustments()
    }

    private func toggleMaskInverted(_ id: UUID) {
        updateCameraRaw(actionName: String(localized: "Invert Mask")) { cameraRaw in
            guard let i = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == id }) else { return }
            cameraRaw.localAdjustments?[i].inverted.toggle()
        }
        commitEditAdjustments()
    }

    private func toggleMaskEnabled(_ id: UUID) {
        updateCameraRaw(actionName: String(localized: "Toggle Layer")) { cameraRaw in
            guard let i = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == id }) else { return }
            cameraRaw.localAdjustments?[i].enabled.toggle()
        }
        commitEditAdjustments()
    }

    @ViewBuilder
    private var colorTransformLayerControls: some View {
        if let idx = selectedColorTransformIndex,
           let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
           masks.indices.contains(idx),
           let transform = masks[idx].colorTransform {
            Text("Color Transform")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Divider()

            Picker("Mode", selection: colorTransformModeBinding(idx)) {
                ForEach(ColorTransformMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if transform.mode == .lut {
                HStack(spacing: 8) {
                    Image(systemName: "cube.transparent")
                        .foregroundStyle(transform.hasLUT ? Color.accentColor : Color.secondary)
                    Text(transform.lutName ?? String(localized: "No LUT selected"))
                        .font(.system(size: 10))
                        .foregroundStyle(transform.hasLUT ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(transform.hasLUT ? "Replace…" : "Choose…") {
                        beginColorLUTImport(for: masks[idx].id)
                    }
                    .controlSize(.small)
                }
                Text("IRIDAS/Resolve 3D .cube files from 2³ through 65³ are supported.")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            } else {
                Picker("Input", selection: colorTransformSpaceBinding(idx, \.inputSpace)) {
                    ForEach(ColorTransformSpace.allCases, id: \.self) { space in
                        Text(space.title).tag(space)
                    }
                }
                Picker("Output", selection: colorTransformSpaceBinding(idx, \.outputSpace)) {
                    ForEach(ColorTransformSpace.allCases, id: \.self) { space in
                        Text(space.title).tag(space)
                    }
                }
                HStack {
                    Spacer()
                    Button {
                        updateCameraRaw(actionName: String(localized: "Color Transform")) { cameraRaw in
                            guard let transform = cameraRaw.localAdjustments?[idx].colorTransform
                            else { return }
                            cameraRaw.localAdjustments?[idx].colorTransform?.inputSpace =
                                transform.outputSpace
                            cameraRaw.localAdjustments?[idx].colorTransform?.outputSpace =
                                transform.inputSpace
                        }
                        commitEditAdjustments()
                    } label: {
                        Label("Swap", systemImage: "arrow.up.arrow.down")
                    }
                    .controlSize(.small)
                }
                Text("CST currently operates between linear RGB primaries inside the editor’s linear pipeline.")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }

            sliderRow(
                String(localized: "Opacity"),
                value: maskAmountBinding(idx),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))%" },
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].amount = min(max(value / 100, 0), 1)
                },
                onReset: { maskAmountBinding(idx).wrappedValue = 100 },
                showReset: maskAmountBinding(idx).wrappedValue < 99.5
            )
        }
    }

    private func colorTransformModeBinding(_ index: Int) -> Binding<ColorTransformMode> {
        Binding(
            get: {
                metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?[index]
                    .colorTransform?.mode ?? .lut
            },
            set: { mode in
                updateCameraRaw(actionName: String(localized: "Color Transform Mode")) { cameraRaw in
                    cameraRaw.localAdjustments?[index].colorTransform?.mode = mode
                }
                commitEditAdjustments()
            }
        )
    }

    private func colorTransformSpaceBinding(
        _ index: Int,
        _ keyPath: WritableKeyPath<ColorTransformSettings, ColorTransformSpace>
    ) -> Binding<ColorTransformSpace> {
        Binding(
            get: {
                guard let transform = metadataViewModel.editingMetadata.cameraRaw?
                    .localAdjustments?[index].colorTransform else { return .linearSRGB }
                return transform[keyPath: keyPath]
            },
            set: { space in
                updateCameraRaw(actionName: String(localized: "Color Space")) { cameraRaw in
                    guard var transform = cameraRaw.localAdjustments?[index].colorTransform
                    else { return }
                    transform[keyPath: keyPath] = space
                    cameraRaw.localAdjustments?[index].colorTransform = transform
                }
                commitEditAdjustments()
            }
        )
    }

    @ViewBuilder
    private var maskAdjustmentSliders: some View {
        if let idx = selectedMaskIndex,
           let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
           idx < masks.count {

            Text(masks[idx].isFullFrame ? "Global Adjustments" : "Mask Adjustments")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Divider()

            // Per-mask opacity (the mask's overall strength). Only mask layers have this — the
            // Global layer is always fully applied.
            sliderRow(
                String(localized: "Opacity"),
                value: maskAmountBinding(idx),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))%" },
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].amount = min(max(value / 100, 0), 1)
                },
                onReset: { maskAmountBinding(idx).wrappedValue = 100 },
                // The default is 100%, not 0: show the reset arrow only when lowered.
                showReset: maskAmountBinding(idx).wrappedValue < 99.5
            )

            sliderRow(
                String(localized: "Temperature"),
                value: maskDoubleBinding(idx, \.temperature),
                range: -100...100,
                step: 1,
                gradientColors: [.blue, .yellow],
                formatter: signedIntString,
                settingsMutator: { settings, value in
                    let rounded = value.rounded()
                    settings.localAdjustments?[idx].temperature = rounded == 0 ? nil : rounded
                },
                onReset: {
                    maskDoubleBinding(idx, \.temperature).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Tint"),
                value: maskDoubleBinding(idx, \.tint),
                range: -100...100,
                step: 1,
                gradientColors: [.green, .pink],
                formatter: signedIntString,
                settingsMutator: { settings, value in
                    let rounded = value.rounded()
                    settings.localAdjustments?[idx].tint = rounded == 0 ? nil : rounded
                },
                onReset: {
                    maskDoubleBinding(idx, \.tint).wrappedValue = 0
                }
            )

            sliderRow(
                String(localized: "Exposure"),
                value: maskDoubleBinding(idx, \.exposure),
                range: -6...6,
                step: 0.01,
                formatter: { signedDoubleString($0, precision: 2) },
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].exposure = abs(value) < 0.001 ? nil : (value * 100).rounded() / 100
                },
                onReset: {
                    maskDoubleBinding(idx, \.exposure).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Contrast"),
                value: maskIntBinding(idx, \.contrast),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .contrast,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].contrast = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.contrast).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Highlights"),
                value: maskIntBinding(idx, \.highlights),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .highlights,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].highlights = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.highlights).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Shadows"),
                value: maskIntBinding(idx, \.shadows),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .shadows,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].shadows = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.shadows).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Whites"),
                value: maskIntBinding(idx, \.whites),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .whites,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].whites = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.whites).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Blacks"),
                value: maskIntBinding(idx, \.blacks),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .blacks,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].blacks = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.blacks).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Saturation"),
                value: maskIntBinding(idx, \.saturation),
                range: -100...100,
                step: 1,
                gradientColors: [.gray, .red],
                formatter: signedIntString,
                visibility: .saturation,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].saturation = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.saturation).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Vibrance"),
                value: maskIntBinding(idx, \.vibrance),
                range: -100...100,
                step: 1,
                gradientColors: [.gray, .orange],
                formatter: signedIntString,
                visibility: .vibrance,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].vibrance = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.vibrance).wrappedValue = 0
                }
            )
            sliderRow(
                String(localized: "Dehaze"),
                value: maskIntBinding(idx, \.dehaze),
                range: -100...100,
                step: 1,
                formatter: signedIntString,
                visibility: .dehaze,
                settingsMutator: { settings, value in
                    settings.localAdjustments?[idx].dehaze = Int(value.rounded()) == 0 ? nil : Int(value.rounded())
                },
                onReset: {
                    maskIntBinding(idx, \.dehaze).wrappedValue = 0
                }
            )
            if settingsViewModel.isDevelopSliderGroupVisible(.privacy) {
                // ── Anonymizer ──
                HStack(spacing: 6) {
                    Text("Anonymizer")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Toggle("Enable anonymizer", isOn: maskAnonymizerEnabledBinding(idx))
                        .labelsHidden()
                        .controlSize(.mini)
                        .help("Enable the Redact anonymizer at its default settings")
                    Spacer()
                }
                .padding(.top, 2)
                Divider()

                if maskAnonymizerEnabledBinding(idx).wrappedValue
                    && !maskAnonymizerBlackOutBinding(idx).wrappedValue {
                    redactAnonymizerControls(.mask(idx))
                }

                Toggle("Black out", isOn: maskAnonymizerBlackOutBinding(idx))
                    .toggleStyle(.checkbox)
                    .disabled(!maskAnonymizerEnabledBinding(idx).wrappedValue)
                    .help("Fill this mask with solid black instead of the distortion, blur and mosaic layers")
            }
        }
    }

    /// Watermark layer's control panel: which library image, size (px/% × width/height),
    /// margin (px/%), and opacity. No color/tonal controls (a watermark layer doesn't have
    /// any) and no invert (not a meaningful concept here).
    @ViewBuilder
    private var watermarkLayerControls: some View {
        if let idx = selectedWatermarkIndex,
           let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
           idx < layers.count {

            Text("Watermark")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Divider()

            let library = watermarkStore.allAssets()
            let assetID = layers[idx].libraryAssetID
            let assetIsMissing = watermarkStore.isAssetMissing(assetID)
            if assetIsMissing {
                Label("Missing watermark — this image was deleted from the library or hasn't synced yet. It won't appear in the preview or exports until you pick another image.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if library.isEmpty {
                Label("No watermarks in your library yet — import a PNG from Settings \u{2192} Watermarks.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Image", selection: watermarkAssetIDBinding(idx)) {
                    // Placeholder row so the picker has a selection to show for a layer whose
                    // asset is gone, instead of rendering blank.
                    if !library.contains(where: { $0.id == assetID }) {
                        Text("Missing Watermark").tag(Optional(assetID))
                    }
                    ForEach(library) { asset in
                        Text(watermarkStore.isAssetMissing(asset.id) ? "\(asset.name) (missing image)" : asset.name)
                            .tag(Optional(asset.id))
                    }
                }
                .labelsHidden()
            }

            Text("Size")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Divider()

            HStack(spacing: 8) {
                Picker("", selection: watermarkSizeUnitBinding(idx)) {
                    Text("px").tag(WatermarkSizeUnit.pixel)
                    Text("%").tag(WatermarkSizeUnit.percent)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 70)

                Picker("", selection: watermarkSizeDimensionBinding(idx)) {
                    Text("Width").tag(WatermarkDimension.width)
                    Text("Height").tag(WatermarkDimension.height)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            let assetAspectValue = assetAspect(forWatermarkAssetID: layers[idx].libraryAssetID)
            let sizeIsPercent = watermarkSizeUnitBinding(idx).wrappedValue == .percent
            sliderRow(
                String(localized: "Size"),
                value: watermarkSizeValueBinding(idx),
                range: WatermarkGeometry.sizeRange(for: sizeIsPercent ? .percent : .pixel),
                step: 1,
                formatter: { sizeIsPercent ? "\(Int($0.rounded()))%" : "\(Int($0.rounded()))px" },
                settingsMutator: { settings, value in
                    settings.watermarkLayers?[idx].geometry.sizeValue = value
                    // Re-clamp live too, so the position visibly moves inward while dragging
                    // the size slider, not just once the drag ends.
                    if let g = settings.watermarkLayers?[idx].geometry {
                        let reclamped = watermarkGeometryClampingOwnPosition(g, assetAspect: assetAspectValue)
                        settings.watermarkLayers?[idx].geometry = reclamped
                        // The overlay (footprint outline + dashed margin line) reads from
                        // SwiftUI state, which this live-drag path otherwise bypasses entirely
                        // (by design, to avoid a full body re-evaluation per mouse pixel) — feed
                        // it through the same override the position-handle drag already uses,
                        // so the overlay tracks the live resize instead of only updating on release.
                        dragWatermarkGeometry = reclamped
                    }
                },
                onReset: {
                    watermarkSizeValueBinding(idx).wrappedValue = watermarkDefaultPlacement(idx).sizeValue
                },
                showReset: abs(
                    watermarkSizeValueBinding(idx).wrappedValue - watermarkDefaultPlacement(idx).sizeValue
                ) > 0.5
            )

            Text("Margin")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Divider()
            Text("Restricts how close to the image edge the watermark can be dragged.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("", selection: watermarkMarginUnitBinding(idx)) {
                Text("px").tag(WatermarkMarginUnit.pixel)
                Text("%").tag(WatermarkMarginUnit.percent)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 70)

            let marginIsPercent = watermarkMarginUnitBinding(idx).wrappedValue == .percent
            sliderRow(
                String(localized: "Margin"),
                value: watermarkMarginValueBinding(idx),
                range: WatermarkGeometry.marginRange(for: marginIsPercent ? .percent : .pixel),
                step: 1,
                formatter: { marginIsPercent ? "\(Int($0.rounded()))%" : "\(Int($0.rounded()))px" },
                settingsMutator: { settings, value in
                    settings.watermarkLayers?[idx].geometry.marginValue = value
                    // Re-clamp live too, so the position visibly moves inward while dragging
                    // the margin slider, not just once the drag ends.
                    if let g = settings.watermarkLayers?[idx].geometry {
                        let reclamped = watermarkGeometryClampingOwnPosition(g, assetAspect: assetAspectValue)
                        settings.watermarkLayers?[idx].geometry = reclamped
                        // Feed the overlay (dashed margin line + footprint outline) through the
                        // same live-override state the position-handle drag uses — see the Size
                        // slider's identical comment above.
                        dragWatermarkGeometry = reclamped
                    }
                },
                onReset: {
                    watermarkMarginValueBinding(idx).wrappedValue = watermarkDefaultPlacement(idx).marginValue
                },
                showReset: abs(
                    watermarkMarginValueBinding(idx).wrappedValue - watermarkDefaultPlacement(idx).marginValue
                ) > 0.5
            )

            Text("Opacity")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Divider()

            sliderRow(
                String(localized: "Opacity"),
                value: watermarkOpacityBinding(idx),
                range: 0...100,
                step: 1,
                formatter: { "\(Int($0.rounded()))%" },
                settingsMutator: { settings, value in
                    settings.watermarkLayers?[idx].opacity = min(max(value / 100, 0), 1)
                },
                onReset: {
                    watermarkOpacityBinding(idx).wrappedValue = 100
                },
                showReset: watermarkOpacityBinding(idx).wrappedValue < 99.5
            )
        }
    }

    private func maskGeometryBinding(_ maskIndex: Int, _ keyPath: WritableKeyPath<EllipseMaskGeometry, Double>) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return 50 }
                return masks[maskIndex].geometry[keyPath: keyPath]
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    cameraRaw.localAdjustments?[maskIndex].geometry[keyPath: keyPath] = newValue
                }
            }
        )
    }

    /// UI uses 0...100 while the persisted Photo Agent extension is normalized 0...1.
    /// Writing the ellipse endpoint as nil avoids adding custom metadata to untouched ACR masks.
    private func maskCornerRadiusBinding(_ maskIndex: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return 100 }
                return masks[maskIndex].geometry.normalizedCornerRadius * 100
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    let normalized = min(max(newValue / 100, 0), 1)
                    cameraRaw.localAdjustments?[maskIndex].geometry.cornerRadius =
                        normalized >= 0.999999 ? nil : normalized
                }
            }
        )
    }

    /// Live array index of the selected mask in `localAdjustments`, or nil when Global is
    /// selected (or the selected mask was deleted). Resolved by UUID every access so it stays
    /// correct after reordering — callers index `localAdjustments` with the current value.
    private var selectedMaskIndex: Int? {
        guard case .mask(let id) = selectedLayer else { return nil }
        return metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?.firstIndex { $0.id == id }
    }

    private var selectedColorTransformIndex: Int? {
        guard let index = selectedMaskIndex,
              metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?[index]
                .colorTransform != nil else { return nil }
        return index
    }

    /// Live array index of the selected watermark layer in `watermarkLayers`, mirroring
    /// `selectedMaskIndex`.
    private var selectedWatermarkIndex: Int? {
        guard case .watermark(let id) = selectedLayer else { return nil }
        return metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.firstIndex { $0.id == id }
    }

    // MARK: - Watermark bindings

    /// Re-clamps a (sensor-frame) watermark geometry's position into the margin-inset safe
    /// area implied by its OWN (possibly just-changed) size/margin fields — used whenever
    /// size or margin changes so the watermark visibly moves inward immediately instead of
    /// only correcting the next time the position handle is dragged. No-op if the display
    /// image size isn't known yet.
    private func watermarkGeometryClampingOwnPosition(_ geometry: WatermarkGeometry, assetAspect: Double) -> WatermarkGeometry {
        let cropFrame = metadataViewModel.editingMetadata.cameraRaw?.crop?.isEffectiveCrop == true
        return layerGeometryInteraction.watermarkClampingOwnPosition(
            geometry,
            assetAspect: assetAspect,
            usesCropFrame: cropFrame,
            projection: layerGeometryProjection
        )
    }

    /// Applies `mutate` to the selected watermark layer's geometry, then re-clamps its
    /// position — the shared commit path for every size/margin/unit control, so adjusting any
    /// of them keeps the watermark visibly in bounds rather than deferring the correction to
    /// the next drag.
    private func updateWatermarkGeometry(_ index: Int, _ mutate: (inout WatermarkGeometry) -> Void) {
        guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers, index < layers.count else { return }
        let assetAspectValue = assetAspect(forWatermarkAssetID: layers[index].libraryAssetID)
        updateCameraRaw { cameraRaw in
            guard let ls = cameraRaw.watermarkLayers, index < ls.count else { return }
            mutate(&cameraRaw.watermarkLayers![index].geometry)
            cameraRaw.watermarkLayers![index].geometry = watermarkGeometryClampingOwnPosition(
                cameraRaw.watermarkLayers![index].geometry, assetAspect: assetAspectValue
            )
        }
    }

    /// The size and margin a reset returns to: the layer's asset Default Placement (Settings ▸
    /// Watermarks), as used when the layer was added, expressed in the layer's current units.
    private func watermarkDefaultPlacement(_ index: Int) -> WatermarkGeometry {
        guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
              layers.indices.contains(index) else { return WatermarkGeometry() }
        let layer = layers[index]
        var defaults = WatermarkGeometry()
        defaults.sizeDimension = layer.geometry.sizeDimension
        if let asset = WatermarkStore.shared.asset(byID: layer.libraryAssetID) {
            if asset.defaultSizeDimension == layer.geometry.sizeDimension {
                defaults.sizeUnit = asset.defaultSizeUnit
                defaults.sizeValue = asset.defaultSizeValue
            }
            defaults.marginUnit = asset.defaultMarginUnit
            defaults.marginValue = asset.defaultMarginValue
        }
        let reference = watermarkUnitReferenceSize
        return defaults
            .convertingSizeUnit(to: layer.geometry.sizeUnit, imageWidth: reference.width, imageHeight: reference.height)
            .convertingMarginUnit(to: layer.geometry.marginUnit, imageWidth: reference.width, imageHeight: reference.height)
    }

    /// The frame a watermark's px/% values are measured against — the crop frame when a crop
    /// is in effect, else the display image — so a unit switch keeps the rendered size.
    /// Falls back to the nominal library frame before the image size is known.
    private var watermarkUnitReferenceSize: CGSize {
        let projection = layerGeometryProjection
        guard projection.displayImageSize.width > 0, projection.displayImageSize.height > 0 else {
            let nominal = WatermarkGeometry.nominalReferenceImageSize
            return CGSize(width: nominal.width, height: nominal.height)
        }
        let usesCropFrame = metadataViewModel.editingMetadata.cameraRaw?.crop?.isEffectiveCrop == true
        return usesCropFrame
            ? layerGeometryInteraction.watermarkCropImageSize(projection: projection)
            : projection.displayImageSize
    }

    private func watermarkSizeValueBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return 0 }
                return layers[index].geometry.sizeValue
            },
            set: { newValue in
                updateWatermarkGeometry(index) { $0.sizeValue = newValue }
                // The committed value now matches — drop the live-drag overlay override so it
                // reads straight from cameraRaw again (mirrors the position-handle drag's own
                // onCommit clearing dragWatermarkGeometry).
                dragWatermarkGeometry = nil
            }
        )
    }

    private func watermarkMarginValueBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return 0 }
                return layers[index].geometry.marginValue
            },
            set: { newValue in
                updateWatermarkGeometry(index) { $0.marginValue = newValue }
                dragWatermarkGeometry = nil
            }
        )
    }

    private func watermarkSizeDimensionBinding(_ index: Int) -> Binding<WatermarkDimension> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return .width }
                return layers[index].geometry.sizeDimension
            },
            set: { newValue in
                updateWatermarkGeometry(index) { $0.sizeDimension = newValue }
                commitEditAdjustments()
            }
        )
    }

    private func watermarkSizeUnitBinding(_ index: Int) -> Binding<WatermarkSizeUnit> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return .percent }
                return layers[index].geometry.sizeUnit
            },
            set: { newValue in
                let reference = watermarkUnitReferenceSize
                updateWatermarkGeometry(index) {
                    $0 = $0.convertingSizeUnit(
                        to: newValue, imageWidth: reference.width, imageHeight: reference.height
                    )
                }
                commitEditAdjustments()
            }
        )
    }

    private func watermarkMarginUnitBinding(_ index: Int) -> Binding<WatermarkMarginUnit> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return .percent }
                return layers[index].geometry.marginUnit
            },
            set: { newValue in
                let reference = watermarkUnitReferenceSize
                updateWatermarkGeometry(index) {
                    $0 = $0.convertingMarginUnit(
                        to: newValue, imageWidth: reference.width, imageHeight: reference.height
                    )
                }
                commitEditAdjustments()
            }
        )
    }

    /// Per-layer opacity (0–1) as a 0–100 slider value.
    private func watermarkOpacityBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return 100 }
                return layers[index].opacity * 100
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let layers = cameraRaw.watermarkLayers, index < layers.count else { return }
                    cameraRaw.watermarkLayers?[index].opacity = min(max(newValue / 100, 0), 1)
                }
            }
        )
    }

    private func watermarkAssetIDBinding(_ index: Int) -> Binding<UUID?> {
        Binding(
            get: {
                guard let layers = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers,
                      index < layers.count else { return nil }
                return layers[index].libraryAssetID
            },
            set: { newValue in
                guard let newValue else { return }
                updateCameraRaw(actionName: String(localized: "Watermark Image")) { cameraRaw in
                    guard let layers = cameraRaw.watermarkLayers, index < layers.count else { return }
                    cameraRaw.watermarkLayers?[index].libraryAssetID = newValue
                }
                commitEditAdjustments()
            }
        )
    }

    /// Per-mask opacity (`amount`, 0–1) as a 0–100 slider value. `amount` is non-optional and
    /// defaults to 1.0 (fully applied).
    private func maskAmountBinding(_ maskIndex: Int) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return 100 }
                return masks[maskIndex].amount * 100
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    cameraRaw.localAdjustments?[maskIndex].amount = min(max(newValue / 100, 0), 1)
                }
            }
        )
    }

    private func maskDoubleBinding(_ maskIndex: Int, _ keyPath: WritableKeyPath<MaskAdjustment, Double?>) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return 0 }
                return masks[maskIndex][keyPath: keyPath] ?? 0
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    cameraRaw.localAdjustments?[maskIndex][keyPath: keyPath] = abs(newValue) < 0.001 ? nil : newValue
                }
            }
        )
    }

    private func maskIntBinding(_ maskIndex: Int, _ keyPath: WritableKeyPath<MaskAdjustment, Int?>) -> Binding<Double> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return 0 }
                return Double(masks[maskIndex][keyPath: keyPath] ?? 0)
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    let intVal = Int(newValue.rounded())
                    cameraRaw.localAdjustments?[maskIndex][keyPath: keyPath] = intVal == 0 ? nil : intVal
                }
            }
        )
    }

    private func maskAnonymizerEnabledBinding(_ maskIndex: Int) -> Binding<Bool> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return false }
                return AnonymizerToggleBehavior.isEnabled(masks[maskIndex].anonymizer)
            },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Anonymizer")) { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    var anonymizer = masks[maskIndex].anonymizer
                    AnonymizerToggleBehavior.setEnabled(newValue, settings: &anonymizer)
                    cameraRaw.localAdjustments?[maskIndex].anonymizer = anonymizer
                }
                if newValue,
                   let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                   maskIndex < masks.count, masks[maskIndex].brush != nil {
                    maskInteraction.brushFlow = 1.0
                }
                commitEditAdjustments()
            }
        )
    }

    private func maskAnonymizerBlackOutBinding(_ maskIndex: Int) -> Binding<Bool> {
        Binding(
            get: {
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      maskIndex < masks.count else { return false }
                return masks[maskIndex].anonymizer?.blackOut ?? false
            },
            set: { newValue in
                updateCameraRaw(actionName: String(localized: "Black Out")) { cameraRaw in
                    guard let masks = cameraRaw.localAdjustments, maskIndex < masks.count else { return }
                    if newValue {
                        if cameraRaw.localAdjustments?[maskIndex].anonymizer == nil {
                            cameraRaw.localAdjustments?[maskIndex].anonymizer = .redactDefaults()
                        }
                        cameraRaw.localAdjustments?[maskIndex].anonymizer?.blackOut = true
                    } else {
                        cameraRaw.localAdjustments?[maskIndex].anonymizer?.blackOut = nil
                        if cameraRaw.localAdjustments?[maskIndex].anonymizer?.isEmpty == true {
                            cameraRaw.localAdjustments?[maskIndex].anonymizer = nil
                        }
                    }
                }
                // A Toggle has no "drag end" — every flip is a discrete commit.
                commitEditAdjustments()
            }
        )
    }

    /// The pipeline renders at most `DevelopLayerLimits.maxEnabledMasks` enabled local layers.
    private var canAddMaskLayer: Bool {
        DevelopLayerLimits.canAddMask(to: metadataViewModel.editingMetadata.cameraRaw)
    }

    /// Gate for every new local layer; explains the limit instead of adding a layer that would
    /// silently not render in preview or export.
    private func ensureCanAddMaskLayer() -> Bool {
        guard canAddMaskLayer else {
            workspaceSession.showNotice(DevelopLayerLimits.limitReachedMessage)
            return false
        }
        return true
    }

    /// Returns the lowest unused `"<base> N"` name among existing local layers so deleting
    /// `"Mask 1"` never creates duplicate `"Mask 2"` cards.
    private func nextUniqueMaskName(base: String) -> String {
        let existingNames = Set((metadataViewModel.editingMetadata.cameraRaw?.localAdjustments ?? []).map(\.name))
        var n = 1
        while existingNames.contains("\(base) \(n)") {
            n += 1
        }
        return "\(base) \(n)"
    }

    private func addNewMask(center: CGPoint? = nil, cornerRadius: Double? = nil) {
        guard ensureCanAddMaskLayer() else { return }
        var geo = EllipseMaskGeometry()
        geo.cornerRadius = cornerRadius
        if let center {
            geo.centerX = Double(center.x)
            geo.centerY = Double(center.y)
        }
        // Make the mask a circle by compensating for image aspect ratio
        if let size = currentImageSize, size.height > 0 {
            geo.radiusY = geo.radiusX * size.width / size.height
        }
        // The default geometry is authored in the display frame; storage is sensor-frame.
        geo = maskGeometryForSensor(geo)
        let baseName = geo.isStandardEllipse ? String(localized: "Mask") : String(localized: "Rectangle", comment: "Default name for a rectangle mask")
        let newMask = MaskAdjustment(name: nextUniqueMaskName(base: baseName), geometry: geo)
        updateCameraRaw(actionName: String(localized: "Add Mask")) { cameraRaw in
            if cameraRaw.localAdjustments == nil {
                cameraRaw.localAdjustments = []
            }
            cameraRaw.localAdjustments?.append(newMask)
            // Only extend an explicit order; a nil order means "canonical" and the resolver
            // appends new masks at the end automatically.
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.mask(newMask.id))
            }
        }
        selectedLayer = .mask(newMask.id)
        commitEditAdjustments()
    }

    private func addNewLinearGradientMask() {
        guard ensureCanAddMaskLayer() else { return }
        let displayGradient = LinearGradientMaskGeometry(startX: 0.5, startY: 0.2, endX: 0.5, endY: 0.65)
        let sensorGradient = linearGradientGeometryForSensor(displayGradient)
        let newMask = MaskAdjustment(
            name: nextUniqueMaskName(base: String(localized: "Gradient", comment: "Default name for a linear gradient mask")),
            linearGradient: sensorGradient
        )
        updateCameraRaw(actionName: String(localized: "Add Linear Gradient")) { cameraRaw in
            if cameraRaw.localAdjustments == nil { cameraRaw.localAdjustments = [] }
            cameraRaw.localAdjustments?.append(newMask)
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.mask(newMask.id))
            }
        }
        selectedLayer = .mask(newMask.id)
        commitEditAdjustments()
    }

    private func flipLinearGradient(_ maskID: UUID) {
        updateCameraRaw(actionName: String(localized: "Flip Gradient")) { cameraRaw in
            guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == maskID }),
                  let grad = cameraRaw.localAdjustments?[idx].linearGradient else { return }
            cameraRaw.localAdjustments?[idx].linearGradient = LinearGradientMaskGeometry(
                startX: grad.endX, startY: grad.endY, endX: grad.startX, endY: grad.startY
            )
        }
        commitEditAdjustments()
    }

    private func duplicateMask(_ id: UUID, invert: Bool) {
        guard ensureCanAddMaskLayer(),
              let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
              let source = masks.first(where: { $0.id == id }) else { return }
        var copy = source
        copy.id = UUID()
        copy.enabled = true
        if invert {
            copy.inverted.toggle()
            copy.resetAdjustments()
            copy.name = nextUniqueMaskName(base: String(localized: "\(source.name) Inverted"))
        } else {
            copy.name = nextUniqueMaskName(base: String(localized: "\(source.name) Copy"))
        }
        updateCameraRaw(actionName: invert ? String(localized: "Duplicate & Invert Mask") : String(localized: "Duplicate Mask")) { cameraRaw in
            cameraRaw.localAdjustments?.append(copy)
            if var order = cameraRaw.layerOrder {
                if let sourcePos = order.firstIndex(of: .mask(id)) {
                    order.insert(.mask(copy.id), at: sourcePos + 1)
                } else {
                    order.append(.mask(copy.id))
                }
                cameraRaw.layerOrder = order
            }
        }
        selectedLayer = .mask(copy.id)
        commitEditAdjustments()
    }

    private func linkMaskToNewLayer(_ sourceID: UUID, invert: Bool) {
        guard ensureCanAddMaskLayer(),
              let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
              let source = masks.first(where: { $0.id == sourceID }),
              !source.isFullFrame else { return }
        let rootSource = source.resolvedMaskShape(in: masks)
        var linked = MaskAdjustment(
            name: nextUniqueMaskName(base: invert ? String(localized: "\(rootSource.name) Inv Link") : String(localized: "\(rootSource.name) Link")),
            inverted: invert ? !source.inverted : source.inverted,
            linkedMaskID: rootSource.id
        )
        linked.enabled = true
        updateCameraRaw(actionName: invert ? String(localized: "Link & Invert Mask") : String(localized: "Link Mask")) { cameraRaw in
            cameraRaw.localAdjustments?.append(linked)
            if var order = cameraRaw.layerOrder {
                if let sourcePos = order.firstIndex(of: .mask(sourceID)) {
                    order.insert(.mask(linked.id), at: sourcePos + 1)
                } else {
                    order.append(.mask(linked.id))
                }
                cameraRaw.layerOrder = order
            }
        }
        selectedLayer = .mask(linked.id)
        commitEditAdjustments()
    }

    private func setLinkedMask(_ maskID: UUID, targetID: UUID) {
        guard maskID != targetID else { return }
        updateCameraRaw(actionName: String(localized: "Link Mask")) { cameraRaw in
            guard let masks = cameraRaw.localAdjustments,
                  let idx = masks.firstIndex(where: { $0.id == maskID }),
                  let target = masks.first(where: { $0.id == targetID }),
                  !target.isFullFrame else { return }
            let root = target.resolvedMaskShape(in: masks)
            guard root.id != maskID else { return }
            cameraRaw.localAdjustments?[idx].linkedMaskID = root.id
        }
        commitEditAdjustments()
    }

    private func unlinkMask(_ maskID: UUID) {
        updateCameraRaw(actionName: String(localized: "Unlink Mask")) { cameraRaw in
            guard let masks = cameraRaw.localAdjustments,
                  let idx = masks.firstIndex(where: { $0.id == maskID }) else { return }
            let resolved = masks[idx].resolvedMaskShape(in: masks)
            cameraRaw.localAdjustments?[idx].geometry = resolved.geometry
            cameraRaw.localAdjustments?[idx].linearGradient = resolved.linearGradient
            cameraRaw.localAdjustments?[idx].brush = resolved.brush
            cameraRaw.localAdjustments?[idx].aiMask = resolved.aiMask
            cameraRaw.localAdjustments?[idx].linkedMaskID = nil
        }
        commitEditAdjustments()
    }

    private func resetMaskAdjustments(_ maskID: UUID) {
        updateCameraRaw(actionName: String(localized: "Reset Mask Adjustments")) { cameraRaw in
            guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == maskID }) else { return }
            cameraRaw.localAdjustments?[idx].resetAdjustments()
        }
        commitEditAdjustments()
    }

    private func clearMaskBrushStrokes(_ maskID: UUID) {
        updateCameraRaw(actionName: String(localized: "Clear Brush Strokes")) { cameraRaw in
            guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == maskID }) else { return }
            if cameraRaw.localAdjustments?[idx].aiMask != nil {
                cameraRaw.localAdjustments?[idx].brush = nil
            } else {
                cameraRaw.localAdjustments?[idx].brush = BrushMaskGeometry(strokes: [])
            }
        }
        commitEditAdjustments()
    }

    /// Adds a reorderable full-frame adjustment node while leaving the permanent primary Global
    /// node untouched. The oversized zero-feather ellipse is an Adobe Camera Raw fallback;
    /// Photo Agent uses `fullFrame` for exact edge-to-edge coverage independent of aspect ratio.
    private func addNewGlobalLayer() {
        guard ensureCanAddMaskLayer() else { return }
        let existingCount = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .filter(\.isFullFrame).count ?? 0
        var fallbackGeometry = EllipseMaskGeometry()
        fallbackGeometry.centerX = 0.5
        fallbackGeometry.centerY = 0.5
        fallbackGeometry.radiusX = 2
        fallbackGeometry.radiusY = 2
        fallbackGeometry.feather = 0
        let newLayer = MaskAdjustment(
            name: String(localized: "Global \(existingCount + 2)", comment: "Default name for an extra global adjustment layer"),
            geometry: fallbackGeometry,
            fullFrame: true
        )
        updateCameraRaw(actionName: String(localized: "Add Global Layer")) { cameraRaw in
            if cameraRaw.localAdjustments == nil {
                cameraRaw.localAdjustments = []
            }
            cameraRaw.localAdjustments?.append(newLayer)
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.mask(newLayer.id))
            }
        }
        selectedLayer = .mask(newLayer.id)
        commitEditAdjustments()
    }

    private func addNewColorTransformLayer() {
        guard ensureCanAddMaskLayer() else { return }
        let existingCount = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .filter { $0.colorTransform != nil }.count ?? 0
        var fallbackGeometry = EllipseMaskGeometry()
        fallbackGeometry.centerX = 0.5
        fallbackGeometry.centerY = 0.5
        fallbackGeometry.radiusX = 2
        fallbackGeometry.radiusY = 2
        fallbackGeometry.feather = 0
        let newLayer = MaskAdjustment(
            name: String(localized: "Color Transform \(existingCount + 1)"),
            geometry: fallbackGeometry,
            fullFrame: true,
            colorTransform: ColorTransformSettings()
        )
        updateCameraRaw(actionName: String(localized: "Add Color Transform")) { cameraRaw in
            if cameraRaw.localAdjustments == nil {
                cameraRaw.localAdjustments = []
            }
            cameraRaw.localAdjustments?.append(newLayer)
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.mask(newLayer.id))
            }
        }
        selectedLayer = .mask(newLayer.id)
        commitEditAdjustments()
    }

    private func beginColorLUTImport(for layerID: UUID) {
        colorLUTImport.requestImport(for: layerID)
    }

    private func importColorLUT(_ result: Result<[URL], any Error>) {
        colorLUTImport.acceptSelection(
            result,
            load: { url, requestID in
                try await ColorLUTImportService.shared.loadLUT(
                    from: url,
                    requestID: requestID
                )
            },
            parse: { try await CubeLUTParser.parseOffMain($0) }
        ) { intent in
            updateCameraRaw(actionName: String(localized: "Import LUT")) { cameraRaw in
                guard let index = cameraRaw.localAdjustments?
                    .firstIndex(where: { $0.id == intent.layerID }),
                      var transform = cameraRaw.localAdjustments?[index].colorTransform
                else { return }
                transform.mode = .lut
                transform.lutName = intent.displayName
                transform.lutData = intent.data
                cameraRaw.localAdjustments?[index].colorTransform = transform
            }
            commitEditAdjustments()
        }
    }

    // MARK: - AI subject/object mask

    private static let aiMaskBoxDragThreshold: CGFloat = 10

    private func startAIMaskSelection(replacing maskID: UUID? = nil, target overrideTarget: AIMaskTarget? = nil) {
        guard canEditSingleImage, sourceCIImage != nil, !isGeneratingAIMask else { return }
        if maskID == nil { guard ensureCanAddMaskLayer() else { return } }
        clearMaskMattePreview()
        maskInteraction.beginExclusiveSelection()
        whiteBalanceSession.deactivatePicker()
        let nextTarget: AIMaskTarget? = overrideTarget ?? (aiMaskTarget.isOneClick ? .object : nil)
        guard aiMaskSelection.beginSelection(
            replacing: maskID,
            resetsTarget: maskID == nil && nextTarget == nil,
            target: nextTarget
        ) else { return }
        let delay: Duration = (maskID == nil && overrideTarget == nil) ? .milliseconds(250) : .zero
        prewarmAIMaskSelection(delay: delay)
        syncMaskOverlayTarget()
    }

    private func performOneClickAIMask(target: AIMaskTarget, replacing maskID: UUID? = nil) {
        guard target.isOneClick, canEditSingleImage,
              let source = sourceCIImage,
              let imageURL = selectedImageURL,
              !isGeneratingAIMask else { return }
        // Avoid showing a missing-model alert while the Sky model is already downloading;
        // the hovering download overlay is already showing live progress.
        if target == .sky, case .downloading = aiMaskModels.state(for: .sky) {
            return
        }
        if maskID == nil { guard ensureCanAddMaskLayer() else { return } }
        clearMaskMattePreview()
        maskInteraction.beginExclusiveSelection()
        whiteBalanceSession.deactivatePicker()
        syncMaskOverlayTarget()
        let actionName = String(localized: "Select \(target.title) Mask")
        aiMaskSelection.generateOneClick(
            target: target,
            replacing: maskID,
            from: source,
            sourceOrientation: selectedImageOrientation,
            imageURL: imageURL
        ) { generated, replacementID in
            installGeneratedAIMask(generated, replacing: replacementID, actionName: actionName)
        }
    }

    private func startAIMaskRefinement(of maskID: UUID, mode: AIMaskPointMode) {
        guard canEditSingleImage, sourceCIImage != nil, !isGeneratingAIMask else { return }
        clearMaskMattePreview()
        maskInteraction.beginExclusiveSelection()
        whiteBalanceSession.deactivatePicker()
        guard aiMaskSelection.beginRefinement(of: maskID, mode: mode) else { return }
        prewarmAIMaskSelection(delay: .zero)
        syncMaskOverlayTarget()
    }

    private func prewarmAIMaskSelection(delay: Duration = .zero) {
        guard let source = sourceCIImage, let imageURL = selectedImageURL else { return }
        aiMaskSelection.prewarm(source, imageURL: imageURL, delay: delay)
    }

    private func cancelAIMaskSelection() {
        aiMaskSelection.cancelSelection()
        NSCursor.arrow.set()
    }

    /// The direction of a refinement click: the active mode, overridden by Option (subtract) or
    /// Shift (add) as in Photoshop and Lightroom.
    private func aiMaskClickIsPositive() -> Bool {
        let flags = NSEvent.modifierFlags
        if flags.contains(.option) { return false }
        if flags.contains(.shift) { return true }
        return aiMaskSelection.pointMode == .add
    }

    private func aiMaskSourcePoint(
        forPanePoint panePoint: CGPoint,
        paneSize: CGSize,
        viewportOrigin: SIMD2<Float>,
        viewportSize: SIMD2<Float>
    ) -> CGPoint? {
        guard let displayedUV = layerGeometryInteraction.displayUV(
            forPanePoint: panePoint,
            paneSize: paneSize,
            viewport: DevelopPreviewViewport(origin: viewportOrigin, size: viewportSize)
        ) else { return nil }
        return layerGeometryInteraction.sourcePointForAIMask(
            fromDisplayedUV: displayedUV,
            projection: layerGeometryProjection
        )
    }

    private func aiMaskPromptBox(
        from startPane: CGPoint,
        to endPane: CGPoint,
        paneSize: CGSize,
        viewportOrigin: SIMD2<Float>,
        viewportSize: SIMD2<Float>
    ) -> AIMaskPromptBox? {
        guard paneSize.width > 0, paneSize.height > 0,
              viewportSize.x > 0, viewportSize.y > 0 else { return nil }
        func clampedSourcePoint(_ panePoint: CGPoint) -> CGPoint {
            let uvX = Double(viewportOrigin.x)
                + Double(panePoint.x / paneSize.width) * Double(viewportSize.x)
            let uvY = Double(viewportOrigin.y)
                + Double(panePoint.y / paneSize.height) * Double(viewportSize.y)
            let clampedUV = CGPoint(x: min(max(uvX, 0), 1), y: min(max(uvY, 0), 1))
            return layerGeometryInteraction.sourcePointForAIMask(
                fromDisplayedUV: clampedUV,
                projection: layerGeometryProjection
            )
        }
        let corners = [
            clampedSourcePoint(CGPoint(x: startPane.x, y: startPane.y)),
            clampedSourcePoint(CGPoint(x: endPane.x, y: startPane.y)),
            clampedSourcePoint(CGPoint(x: startPane.x, y: endPane.y)),
            clampedSourcePoint(CGPoint(x: endPane.x, y: endPane.y)),
        ]
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        let rect = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        return AIMaskPromptBox(rect: rect)
    }

    private func isBoxDrag(start: CGPoint, current: CGPoint) -> Bool {
        guard !aiMaskSelection.isRefining,
              AIMaskEngine.effective(for: aiMaskTarget, hasPromptBox: true) == .sam21,
              aiMaskTarget != .person, aiMaskTarget != .face else { return false }
        return hypot(current.x - start.x, current.y - start.y) >= Self.aiMaskBoxDragThreshold
    }

    /// The prompt a pick at `panePoint` would send: a new selection's single click, or a refined
    /// mask's recorded recipe (points and optional box) plus this click.
    private func aiMaskPrompt(
        panePoint: CGPoint,
        paneSize: CGSize,
        viewportOrigin: SIMD2<Float>,
        viewportSize: SIMD2<Float>
    ) -> (points: [AIMaskPromptPoint], box: AIMaskPromptBox?, isPositive: Bool)? {
        guard let sourcePoint = aiMaskSourcePoint(
            forPanePoint: panePoint,
            paneSize: paneSize,
            viewportOrigin: viewportOrigin,
            viewportSize: viewportSize
        ) else { return nil }
        guard let refiningID = aiMaskSelection.refiningMaskID else {
            return ([AIMaskPromptPoint(x: sourcePoint.x, y: sourcePoint.y, isPositive: true)], nil, true)
        }
        guard let existing = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .first(where: { $0.id == refiningID })?.aiMask,
              existing.canRefineWithPoints else { return nil }
        let isPositive = aiMaskClickIsPositive()
        let points = existing.promptPoints(inDisplayOrientation: selectedImageOrientation)
            + [AIMaskPromptPoint(x: sourcePoint.x, y: sourcePoint.y, isPositive: isPositive)]
        let box = existing.promptBox(inDisplayOrientation: selectedImageOrientation)
        return (points, box, isPositive)
    }

    /// While the pointer is down, previews either a drag-box prompt or a point prompt (SAM only).
    private func previewAIMaskDrag(
        start: CGPoint,
        current: CGPoint,
        paneSize: CGSize,
        viewportOrigin: SIMD2<Float>,
        viewportSize: SIMD2<Float>
    ) {
        guard isSelectingAIMask, !isGeneratingAIMask,
              let source = sourceCIImage,
              let imageURL = selectedImageURL else {
            aiMaskSelection.clearPreview()
            return
        }
        if isBoxDrag(start: start, current: current) {
            let paneRect = CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y)
            )
            aiMaskSelection.dragBoxPaneRect = paneRect
            if let promptBox = aiMaskPromptBox(
                from: start, to: current, paneSize: paneSize,
                viewportOrigin: viewportOrigin, viewportSize: viewportSize
            ) {
                aiMaskSelection.updatePreview(from: source, points: [], box: promptBox, imageURL: imageURL)
            }
            return
        }
        aiMaskSelection.dragBoxPaneRect = nil
        guard let prompt = aiMaskPrompt(
            panePoint: current,
            paneSize: paneSize,
            viewportOrigin: viewportOrigin,
            viewportSize: viewportSize
        ),
              prompt.points.count <= AIMaskPromptPoint.maximumCount
        else {
            aiMaskSelection.clearPreview()
            return
        }
        aiMaskSelection.updatePreview(
            from: source,
            points: prompt.points,
            box: prompt.box,
            imageURL: imageURL
        )
    }

    private func performAIMaskDragEnd(
        start: CGPoint,
        end: CGPoint,
        paneSize: CGSize,
        viewportOrigin: SIMD2<Float>,
        viewportSize: SIMD2<Float>
    ) {
        guard isSelectingAIMask, !isGeneratingAIMask,
              let source = sourceCIImage,
              let imageURL = selectedImageURL
        else { return }
        aiMaskSelection.dragBoxPaneRect = nil

        if isBoxDrag(start: start, current: end),
           let promptBox = aiMaskPromptBox(
               from: start, to: end, paneSize: paneSize,
               viewportOrigin: viewportOrigin, viewportSize: viewportSize
           ) {
            aiMaskSelection.generate(
                from: source,
                points: [],
                box: promptBox,
                sourceOrientation: selectedImageOrientation,
                imageURL: imageURL
            ) { generated, replacementID in
                installGeneratedAIMask(generated, replacing: replacementID)
            }
            return
        }

        guard let prompt = aiMaskPrompt(
            panePoint: end,
            paneSize: paneSize,
            viewportOrigin: viewportOrigin,
            viewportSize: viewportSize
        ) else {
            aiMaskSelection.clearPreview()
            if aiMaskSelection.isRefining { cancelAIMaskSelection() }
            return
        }
        guard prompt.points.count <= AIMaskPromptPoint.maximumCount else {
            aiMaskSelection.clearPreview()
            aiMaskError = String(localized: "This mask has reached the limit of \(AIMaskPromptPoint.maximumCount) points.")
            return
        }

        let isRefining = aiMaskSelection.isRefining
        let isPositive = prompt.isPositive
        aiMaskSelection.generate(
            from: source,
            points: prompt.points,
            box: prompt.box,
            sourceOrientation: selectedImageOrientation,
            imageURL: imageURL
        ) { generated, replacementID in
            if isRefining {
                installGeneratedAIMask(
                    generated,
                    replacing: replacementID,
                    actionName: isPositive ? String(localized: "Add to AI Mask") : String(localized: "Subtract from AI Mask")
                )
            } else {
                installGeneratedAIMask(generated, replacing: replacementID)
            }
        }
    }

    /// Size changes rebuild the selected mask from its recorded points/box; a mask without a
    /// recipe keeps the choice for its next Select Again.
    private func applyAIMaskSelectionSize(_ size: AIMaskSelectionSize, to maskID: UUID?) {
        aiMaskSelection.adoptSelectionSize(size)
        guard let maskID,
              let source = sourceCIImage,
              let imageURL = selectedImageURL,
              let existing = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
                .first(where: { $0.id == maskID })?.aiMask,
              existing.canRefineWithPoints,
              existing.resolvedSelectionSize != size
        else { return }
        aiMaskSelection.regenerate(
            replacing: maskID,
            from: source,
            points: existing.promptPoints(inDisplayOrientation: selectedImageOrientation),
            box: existing.promptBox(inDisplayOrientation: selectedImageOrientation),
            sourceOrientation: selectedImageOrientation,
            imageURL: imageURL
        ) { generated, replacementID in
            installGeneratedAIMask(generated, replacing: replacementID, actionName: String(localized: "Change AI Mask Size"))
        }
    }

    private func defaultMaskName(for target: AIMaskTarget) -> String {
        switch target {
        case .subject: return String(localized: "Subject Mask")
        case .background: return String(localized: "Background Mask")
        case .sky: return String(localized: "Sky Mask")
        case .person: return String(localized: "Person Mask")
        case .object: return String(localized: "Object Mask")
        case .face: return String(localized: "Face Mask")
        case .automatic: return String(localized: "AI Mask")
        }
    }

    private func installGeneratedAIMask(
        _ generated: GeneratedAIMask,
        replacing replacementID: UUID?,
        actionName: String = String(localized: "Add AI Mask")
    ) {
        let targetID: UUID
        if let replacementID,
           metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
            .contains(where: { $0.id == replacementID }) == true {
            updateCameraRaw(actionName: actionName) { cameraRaw in
                guard let index = cameraRaw.localAdjustments?
                    .firstIndex(where: { $0.id == replacementID }) else { return }
                let previousRefinements = cameraRaw.localAdjustments?[index].aiMask
                var replacement = generated.raster
                replacement.blackPoint = previousRefinements?.blackPoint
                replacement.whitePoint = previousRefinements?.whitePoint
                replacement.blurRadius = previousRefinements?.blurRadius
                // Preserve brush refinements on Add/Subtract/Size tweaks; clear them only on a
                // full replacement.
                let isInPlaceRefinement = actionName == String(localized: "Add to AI Mask")
                    || actionName == String(localized: "Subtract from AI Mask")
                    || actionName == String(localized: "Change AI Mask Size")
                    || actionName == String(localized: "Remove AI Mask Point")
                if !isInPlaceRefinement {
                    cameraRaw.localAdjustments?[index].brush = nil
                }
                cameraRaw.localAdjustments?[index].aiMask = replacement
            }
            targetID = replacementID
        } else {
            let baseName = defaultMaskName(for: generated.raster.resolvedTarget)
            let newMask = MaskAdjustment(name: nextUniqueMaskName(base: baseName), aiMask: generated.raster)
            updateCameraRaw(actionName: actionName) { cameraRaw in
                if cameraRaw.localAdjustments == nil { cameraRaw.localAdjustments = [] }
                cameraRaw.localAdjustments?.append(newMask)
                if cameraRaw.layerOrder != nil {
                    cameraRaw.layerOrder?.append(.mask(newMask.id))
                }
            }
            targetID = newMask.id
        }

        // Keep selection on a linked mask whose shared shape was updated.
        let keepSelectedLinkedMask: Bool = {
            guard let replacementID,
                  case .mask(let selectedID) = selectedLayer,
                  selectedID != replacementID,
                  let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                  let selectedMask = masks.first(where: { $0.id == selectedID }) else { return false }
            return selectedMask.resolvedMaskShape(in: masks).id == replacementID
        }()
        if !keepSelectedLinkedMask {
            selectedLayer = .mask(targetID)
        }
        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
            metalSession.requestRedraw()
        }
        syncMaskOverlayTarget()
        commitEditAdjustments()
    }

    // MARK: - Watermark layers

    /// The pipeline composites at most `DevelopLayerLimits.maxEnabledWatermarks` watermarks.
    private var canAddWatermarkLayer: Bool {
        DevelopLayerLimits.canAddWatermark(to: metadataViewModel.editingMetadata.cameraRaw)
    }

    /// Adds a new watermark layer using the first (alphabetically) library asset, defaulting
    /// to the bottom-right corner of the margin-inset safe area per spec. If the library is
    /// empty, prompts the user to import one from Settings instead of adding a layer with no
    /// image to show.
    private func addNewWatermarkLayer() {
        guard canAddWatermarkLayer else {
            workspaceSession.showNotice(DevelopLayerLimits.watermarkLimitReachedMessage)
            return
        }
        guard let defaultAsset = WatermarkStore.shared.allAssets().first else {
            showWatermarkLibraryEmptyAlert = true
            return
        }
        let existingCount = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.count ?? 0
        var geo = WatermarkGeometry()   // defaults to the bottom-right corner
        // Use this asset's own remembered size/margin (Settings ▸ Watermarks ▸ Default
        // Placement) rather than the bare app-wide default (20% width / 10% margin).
        geo.sizeDimension = defaultAsset.defaultSizeDimension
        geo.sizeUnit = defaultAsset.defaultSizeUnit
        geo.sizeValue = defaultAsset.defaultSizeValue
        geo.marginUnit = defaultAsset.defaultMarginUnit
        geo.marginValue = defaultAsset.defaultMarginValue
        if let size = currentImageSize, size.width > 0, size.height > 0 {
            geo = geo.clamped(assetAspect: defaultAsset.aspectRatio, imageWidth: size.width, imageHeight: size.height)
        }
        geo = watermarkGeometryForSensor(geo)
        let newLayer = WatermarkLayer(name: String(localized: "Watermark \(existingCount + 1)"), libraryAssetID: defaultAsset.id, geometry: geo)
        updateCameraRaw(actionName: String(localized: "Add Watermark")) { cameraRaw in
            if cameraRaw.watermarkLayers == nil { cameraRaw.watermarkLayers = [] }
            cameraRaw.watermarkLayers?.append(newLayer)
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.watermark(newLayer.id))
            }
        }
        selectedLayer = .watermark(newLayer.id)
        commitEditAdjustments()
    }

    /// A library change (delete, sync arrival, storage-route switch) can change what an
    /// existing watermark layer renders even though the layer itself is untouched; re-upload
    /// the params so the pipeline re-resolves its (revision-keyed) watermark textures.
    private func refreshPreviewAfterWatermarkLibraryChange() {
        guard metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.isEmpty == false,
              let pipeline = metalPipeline, pipeline.hasSourceTexture else { return }
        pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
        metalSession.requestRedraw()
    }

    private func deleteSelectedWatermark() {
        guard case .watermark = selectedLayer,
              var settings = metadataViewModel.editingMetadata.cameraRaw,
              layerSession.deleteSelectedLayer(in: &settings) == .commit else { return }
        updateCameraRaw(actionName: String(localized: "Delete Watermark")) { $0 = settings }
        commitEditAdjustments()
    }

    private func toggleWatermarkEnabled(_ id: UUID) {
        updateCameraRaw(actionName: String(localized: "Toggle Watermark")) { cameraRaw in
            guard let i = cameraRaw.watermarkLayers?.firstIndex(where: { $0.id == id }) else { return }
            cameraRaw.watermarkLayers?[i].enabled.toggle()
        }
        commitEditAdjustments()
    }

    /// Mute / delete controls for the selected watermark layer, shown beneath the strip —
    /// mirrors `maskActionRow` but omits invert (not a meaningful concept for a watermark).
    @ViewBuilder
    private func watermarkActionRow(_ id: UUID) -> some View {
        if let layer = metadataViewModel.editingMetadata.cameraRaw?.watermarkLayers?.first(where: { $0.id == id }) {
            HStack(spacing: 4) {
                Button {
                    toggleWatermarkEnabled(id)
                } label: {
                    Image(systemName: layer.enabled ? "eye" : "eye.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(layer.enabled ? Color.secondary : Color.red)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(layer.enabled ? "Mute watermark effect" : "Enable watermark effect")
                .accessibilityLabel(layer.enabled ? "Mute Watermark" : "Enable Watermark")

                Spacer()

                Button {
                    deleteSelectedWatermark()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Delete watermark layer")
                .accessibilityLabel("Delete Watermark")
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Brush paint tool

    /// Creates an empty freeform brush mask, selects it, and returns its id. Called lazily on the
    /// first paint gesture when no brush mask is selected (like `addNewMask` for ellipses).
    private func addNewBrushMask() -> UUID? {
        guard ensureCanAddMaskLayer() else { return nil }
        let newMask = MaskAdjustment(name: nextUniqueMaskName(base: String(localized: "Brush", comment: "Default name for a brush mask")), brush: BrushMaskGeometry(strokes: []))
        updateCameraRaw(actionName: String(localized: "Add Mask")) { cameraRaw in
            if cameraRaw.localAdjustments == nil { cameraRaw.localAdjustments = [] }
            cameraRaw.localAdjustments?.append(newMask)
            if cameraRaw.layerOrder != nil {
                cameraRaw.layerOrder?.append(.mask(newMask.id))
            }
        }
        selectedLayer = .mask(newMask.id)
        return newMask.id
    }

    /// The GPU alpha-array slice index for a raster (brush or AI+brush) mask, delegating to
    /// `MetalEditPipeline.collectMaskAlphaSources` so linked masks and AI+brush layers always
    /// match `updateParams` verbatim.
    private func brushSliceIndex(forMaskID id: UUID) -> Int? {
        guard let allMasks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
              let mask = allMasks.first(where: { $0.id == id }) else { return nil }
        let activeMasks = Array(allMasks.filter { $0.enabled }.prefix(DevelopLayerLimits.maxEnabledMasks))
        let (_, sliceByShapeID) = MetalEditPipeline.collectMaskAlphaSources(
            for: activeMasks,
            allMasks: allMasks
        )
        let shape = mask.resolvedMaskShape(in: allMasks)
        return sliceByShapeID[shape.id]
    }

    /// Maps a display-frame stroke to the sensor (XMP) frame for storage — the inverse of the
    /// EXIF-orientation transform the render path applies.
    private func brushStrokeForSensor(_ stroke: BrushStroke) -> BrushStroke {
        layerGeometryInteraction.brushStrokeForSensor(
            stroke,
            projection: layerGeometryProjection
        )
    }

    /// Resolves which mask ID owns the brush strokes for the current paint gesture (the selected
    /// brush or AI mask, or its linked source mask if linked).
    private func resolveActiveBrushShapeMaskID() -> UUID? {
        guard let id = selectedMaskID,
              let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
              let selected = masks.first(where: { $0.id == id }) else { return nil }
        let shape = selected.resolvedMaskShape(in: masks)
        if shape.brush != nil || shape.aiMask != nil {
            return shape.id
        }
        return nil
    }

    /// `onStrokeBegan`: resolve the target brush or AI mask (creating a fresh brush mask if none
    /// is selected), auto-enable if muted, ensure its GPU alpha slice is allocated, and snapshot
    /// the pre-stroke slice so live painting matches the final commit pixel-for-pixel.
    private func ensureBrushTarget() -> Int? {
        let targetID: UUID
        if let resolvedID = resolveActiveBrushShapeMaskID() {
            targetID = resolvedID
        } else {
            guard let newID = addNewBrushMask() else { return nil }
            targetID = newID
        }
        // Auto-unmute the selected mask (and source if needed) so painting never silently fails.
        if let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments {
            let needsEnableSelected = selectedMaskID.flatMap { sid in
                masks.first(where: { $0.id == sid })?.enabled == false ? sid : nil
            }
            let needsEnableTarget = masks.first(where: { $0.id == targetID })?.enabled == false ? targetID : nil
            if needsEnableSelected != nil || needsEnableTarget != nil {
                updateCameraRaw(actionName: String(localized: "Enable Mask")) { cameraRaw in
                    if let sid = needsEnableSelected,
                       let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == sid }) {
                        cameraRaw.localAdjustments?[idx].enabled = true
                    }
                    if let tid = needsEnableTarget,
                       let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == tid }) {
                        cameraRaw.localAdjustments?[idx].enabled = true
                    }
                }
            }
        }
        // Rebuild params so a freshly-created mask's alpha slice is allocated before live
        // stamping, and turn on the coverage overlay for this mask.
        metalPipeline?.maskOverlayMaskID = selectedMaskID ?? targetID
        metalPipeline?.maskOverlayModeOverride = maskInteraction.overlayDisplayMode.rawValue
        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
        }
        guard let slice = brushSliceIndex(forMaskID: selectedMaskID ?? targetID) else { return nil }
        metalPipeline?.beginLiveBrushStroke(layer: slice)
        return slice
    }

    /// Drives the ACR-style red mask-coverage overlay and persistent `O` overlay toggle.
    private func syncMaskOverlayTarget() {
        guard let pipeline = metalPipeline else { return }
        let mode = maskInteraction.overlayDisplayMode
        pipeline.maskOverlayModeOverride = mode.rawValue
        if mode != .auto {
            pipeline.maskOverlayMaskID = selectedMaskID
        } else {
            pipeline.maskOverlayMaskID = (isBrushPainting || selectedMaskIsBrush || selectedMaskIsAI)
                ? selectedMaskID : nil
        }
        if pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
            metalSession.requestRedraw()
        }
    }

    /// Replaces the edited image with the selected mask's black/white coverage while its tool
    /// icon is hovered. The pipeline keeps this preview editor-local; its clean-feed mirror still
    /// receives the ordinary settings and therefore never shows the temporary matte.
    private func setMaskMattePreview(maskID: UUID, visible: Bool) {
        guard maskInteraction.setMattePreview(maskID: maskID, visible: visible) else { return }
        let nextID = maskInteraction.mattePreviewMaskID
        guard let pipeline = metalPipeline else { return }
        pipeline.maskMattePreviewMaskID = nextID
        if pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
            metalSession.requestRedraw()
        }
    }

    private func clearMaskMattePreview() {
        let clearedCoordinatorPreview = maskInteraction.clearMattePreview()
        guard clearedCoordinatorPreview || metalPipeline?.maskMattePreviewMaskID != nil else { return }
        guard let pipeline = metalPipeline else { return }
        pipeline.maskMattePreviewMaskID = nil
        if pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
            metalSession.requestRedraw()
        }
    }

    /// `onStrokeChanged`: stamp the incremental dabs straight into the GPU alpha slice for
    /// immediate feedback (the dabs are already display-frame, matching the display-oriented
    /// alpha texture), then request a redraw. Transient — the model isn't touched until commit.
    private func liveBrushStamp(_ stroke: BrushStroke, layer: Int) {
        guard let pipeline = metalPipeline, pipeline.hasSourceTexture else { return }
        pipeline.stampBrushStroke(stroke, layer: layer)
        metalSession.requestRedraw()
    }

    /// `onStrokeEnded`: append the finished gesture to the resolved brush/AI mask as ONE undo
    /// entry, end the live stroke snapshot, and rebuild the authoritative alpha from the model.
    private func commitBrushStroke(_ stroke: BrushStroke) {
        metalPipeline?.endLiveBrushStroke()
        guard let id = resolveActiveBrushShapeMaskID() ?? selectedMaskID else { return }
        let sensorStroke = brushStrokeForSensor(stroke)
        updateCameraRaw(actionName: String(localized: "Brush Stroke")) { cameraRaw in
            guard let idx = cameraRaw.localAdjustments?.firstIndex(where: { $0.id == id }) else { return }
            if cameraRaw.localAdjustments?[idx].brush == nil {
                cameraRaw.localAdjustments?[idx].brush = BrushMaskGeometry(strokes: [])
            }
            cameraRaw.localAdjustments?[idx].brush?.strokes.append(sensorStroke)
        }
        if let pipeline = metalPipeline, pipeline.hasSourceTexture {
            pipeline.updateParams(settingsForPipeline(metadataViewModel.editingMetadata.cameraRaw))
            metalSession.requestRedraw()
        }
        commitEditAdjustments()
    }

    /// The paint overlay, parameterised by the region's viewport so it works in both the normal-fit
    /// and crop-applied preview layouts.
    @ViewBuilder
    private func brushOverlay(viewportOrigin: SIMD2<Float>, viewportSize: SIMD2<Float>, viewSize: CGSize) -> some View {
        if isBrushPainting, !isShowingBefore, canEditSingleImage, let imgSize = currentImageSize {
            BrushMaskOverlayRepresentable(
                viewportOrigin: viewportOrigin,
                viewportSize: viewportSize,
                viewSize: viewSize,
                imageSize: imgSize,
                straightenAngle: isCropEnabled && !showCropControls ? displayCropAngle : 0,
                straightenPivot: straightenPivot,
                activeMaskID: selectedMaskID,
                radius: brushRadius,
                hardness: brushHardness,
                flow: brushFlow,
                erase: brushErase,
                onStrokeBegan: { ensureBrushTarget() },
                onStrokeChanged: { stroke, layer in liveBrushStamp(stroke, layer: layer) },
                onStrokeEnded: { stroke in commitBrushStroke(stroke) },
                onBrushSettingsChanged: { radius, hardness in
                    maskInteraction.brushRadius = radius
                    maskInteraction.brushHardness = hardness
                }
            )
            .frame(width: viewSize.width, height: viewSize.height)
        }
    }

    @ViewBuilder
    private func aiMaskModelDownloadOverlay(
        _ banner: AIMaskModelManager.DownloadOverlayBanner
    ) -> some View {
        HStack(spacing: 12) {
            switch banner.kind {
            case .downloading(let kinds, let fraction, let isPreparing):
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(banner.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(isPreparing ? "Preparing…" : "\(Int((fraction * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: min(max(fraction, 0), 1))
                        .progressViewStyle(.linear)
                        .controlSize(.small)

                    Text(banner.subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Button("Cancel") {
                    aiMaskModels.cancelOverlayDownloads(kinds)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

            case .ready:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)

                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(banner.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    aiMaskModels.dismissDownloadOverlay()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")

            case .failed(let kinds, _):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(banner.subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Button("Try Again") {
                    aiMaskModels.retryOverlayDownloads(kinds)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    aiMaskModels.dismissDownloadOverlay()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.24), radius: 14, y: 4)
        .onHover { hovering in
            if hovering {
                NSCursor.arrow.set()
            }
        }
    }

    @ViewBuilder
    private func aiMaskSelectionOverlay(
        viewportOrigin: SIMD2<Float>, viewportSize: SIMD2<Float>, viewSize: CGSize
    ) -> some View {
        if isSelectingAIMask, !isShowingBefore, canEditSingleImage {
            AIMaskPickOverlay(
                isEnabled: !isGeneratingAIMask,
                onDrag: { start, current in
                    previewAIMaskDrag(
                        start: start,
                        current: current,
                        paneSize: viewSize,
                        viewportOrigin: viewportOrigin,
                        viewportSize: viewportSize
                    )
                },
                onPick: { start, end in
                    performAIMaskDragEnd(
                        start: start,
                        end: end,
                        paneSize: viewSize,
                        viewportOrigin: viewportOrigin,
                        viewportSize: viewportSize
                    )
                }
            )
            .frame(width: viewSize.width, height: viewSize.height)
            .background {
                aiMaskPreviewOverlay(
                    viewportOrigin: viewportOrigin,
                    viewportSize: viewportSize,
                    viewSize: viewSize
                )
                .allowsHitTesting(false)
            }
            .overlay {
                if let boxRect = aiMaskSelection.dragBoxPaneRect {
                    ZStack {
                        Rectangle()
                            .stroke(.black.opacity(0.6), lineWidth: 2.5)
                        Rectangle()
                            .stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    }
                    .frame(width: max(boxRect.width, 1), height: max(boxRect.height, 1))
                    .position(x: boxRect.midX, y: boxRect.midY)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                aiMaskPointMarkers(
                    viewportOrigin: viewportOrigin,
                    viewportSize: viewportSize,
                    viewSize: viewSize
                )
            }
            .overlay(alignment: .top) {
                Label(
                    isGeneratingAIMask ? String(localized: "Finding selection…") : aiMaskSelectionPrompt,
                    systemImage: isGeneratingAIMask ? "sparkles" : "viewfinder"
                )
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 12)
                .allowsHitTesting(false)
            }
        } else if isGeneratingAIMask, !isShowingBefore, canEditSingleImage {
            Color.clear
                .frame(width: viewSize.width, height: viewSize.height)
                .allowsHitTesting(false)
                .overlay(alignment: .top) {
                    Label(
                        "Generating \(aiMaskTarget.title.lowercased()) mask…",
                        systemImage: "sparkles"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 12)
                }
        }
    }

    private var aiMaskSelectionPrompt: String {
        let supportsBox = AIMaskEngine.effective(for: aiMaskTarget, hasPromptBox: true) == .sam21
            && aiMaskTarget != .person && aiMaskTarget != .face
        guard aiMaskSelection.isRefining else {
            if aiMaskTarget == .person {
                return String(localized: "Click a person to select")
            }
            return supportsBox
                ? String(localized: "Click or drag a box around an object")
                : String(localized: "Click a person or object")
        }
        return aiMaskSelection.pointMode == .add
            ? String(localized: "Click to add to the mask · Option-click to subtract")
            : String(localized: "Click to subtract from the mask · Shift-click to add")
    }

    /// Where a top-left normalized point of the (unstraightened) source lands in the pane.
    private func aiMaskPanePoint(
        forSourcePoint point: CGPoint,
        viewportOrigin: SIMD2<Float>, viewportSize: SIMD2<Float>, viewSize: CGSize
    ) -> CGPoint {
        let uv = layerGeometryInteraction.displayedUVForAIMask(
            fromSourcePoint: point,
            projection: layerGeometryProjection
        )
        return CGPoint(
            x: (uv.x - CGFloat(viewportOrigin.x)) / CGFloat(viewportSize.x) * viewSize.width,
            y: (uv.y - CGFloat(viewportOrigin.y)) / CGFloat(viewportSize.y) * viewSize.height
        )
    }

    /// The live drag preview, drawn over the photo with the same straighten/crop/zoom mapping as
    /// the point markers. The mapping is affine, so three points define it.
    @ViewBuilder
    private func aiMaskPreviewOverlay(
        viewportOrigin: SIMD2<Float>, viewportSize: SIMD2<Float>, viewSize: CGSize
    ) -> some View {
        if let preview = aiMaskSelection.preview, viewportSize.x > 0, viewportSize.y > 0 {
            let map = { (point: CGPoint) in
                aiMaskPanePoint(
                    forSourcePoint: point,
                    viewportOrigin: viewportOrigin,
                    viewportSize: viewportSize,
                    viewSize: viewSize
                )
            }
            let origin = map(.zero)
            let xAxis = map(CGPoint(x: 1, y: 0))
            let yAxis = map(CGPoint(x: 0, y: 1))
            let width = CGFloat(preview.image.width)
            let height = CGFloat(preview.image.height)
            Canvas { context, _ in
                context.concatenate(CGAffineTransform(
                    a: (xAxis.x - origin.x) / width,
                    b: (xAxis.y - origin.y) / width,
                    c: (yAxis.x - origin.x) / height,
                    d: (yAxis.y - origin.y) / height,
                    tx: origin.x,
                    ty: origin.y
                ))
                context.draw(
                    Image(decorative: preview.image, scale: 1),
                    in: CGRect(x: 0, y: 0, width: width, height: height)
                )
            }
            .frame(width: viewSize.width, height: viewSize.height)
        }
    }

    /// Green + / red − markers at the clicks of the mask being refined, or of the live preview.
    /// Existing markers can be removed via right-click (or tap when removable) to clean up a
    /// stray refinement click without restarting from scratch.
    @ViewBuilder
    private func aiMaskPointMarkers(
        viewportOrigin: SIMD2<Float>, viewportSize: SIMD2<Float>, viewSize: CGSize
    ) -> some View {
        let refiningID = aiMaskSelection.refiningMaskID
        let refiningMask = refiningID.flatMap { id in
            metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
                .first(where: { $0.id == id })?.aiMask
        }
        let points: [AIMaskPromptPoint]? = aiMaskSelection.preview?.points
            ?? refiningMask.map { $0.promptPoints(inDisplayOrientation: selectedImageOrientation) }
        let hasBox = refiningMask?.promptBox != nil
        if let points, viewportSize.x > 0, viewportSize.y > 0 {
            let canRemove = refiningID != nil && aiMaskSelection.preview == nil && !isGeneratingAIMask
            ZStack {
                ForEach(Array(points.enumerated()), id: \.offset) { idx, point in
                    let remainingAfterRemoval = points.enumerated().compactMap { $0.offset == idx ? nil : $0.element }
                    let removable = canRemove && (hasBox || remainingAfterRemoval.first?.isPositive == true)
                    Image(systemName: point.isPositive ? "plus.circle.fill" : "minus.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white, point.isPositive ? Color.green : Color.red)
                        .shadow(radius: 1.5)
                        .contentShape(Circle())
                        .allowsHitTesting(removable)
                        .contextMenu {
                            if removable, let maskID = refiningID {
                                Button("Remove Point", role: .destructive) {
                                    removeAIMaskPromptPoint(at: idx, from: maskID)
                                }
                            }
                        }
                        .help(removable ? "Right-click to remove this point" : "")
                        .position(aiMaskPanePoint(
                            forSourcePoint: CGPoint(x: point.x, y: point.y),
                            viewportOrigin: viewportOrigin,
                            viewportSize: viewportSize,
                            viewSize: viewSize
                        ))
                }
            }
            .frame(width: viewSize.width, height: viewSize.height)
        }
    }

    private func removeAIMaskPromptPoint(at index: Int, from maskID: UUID) {
        guard !isGeneratingAIMask,
              let source = sourceCIImage,
              let imageURL = selectedImageURL,
              let existing = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments?
                .first(where: { $0.id == maskID })?.aiMask else { return }
        var points = existing.promptPoints(inDisplayOrientation: selectedImageOrientation)
        let box = existing.promptBox(inDisplayOrientation: selectedImageOrientation)
        guard points.indices.contains(index) else { return }
        points.remove(at: index)
        guard box != nil || points.first?.isPositive == true else { return }
        aiMaskSelection.regenerate(
            replacing: maskID,
            from: source,
            points: points,
            box: box,
            sourceOrientation: selectedImageOrientation,
            imageURL: imageURL
        ) { generated, replacementID in
            installGeneratedAIMask(generated, replacing: replacementID, actionName: String(localized: "Remove AI Mask Point"))
        }
    }

    private func deleteSelectedMask() {
        guard case .mask = selectedLayer,
              var settings = metadataViewModel.editingMetadata.cameraRaw,
              layerSession.deleteSelectedLayer(in: &settings) == .commit else { return }
        updateCameraRaw(actionName: String(localized: "Delete Mask")) { $0 = settings }
        commitEditAdjustments()
    }

    private func deleteLayer(_ ref: LayerRef) {
        let actionName: String
        switch ref {
        case .global:
            return
        case .mask:
            actionName = String(localized: "Delete Mask")
        case .watermark:
            actionName = String(localized: "Delete Watermark")
        }
        guard var settings = metadataViewModel.editingMetadata.cameraRaw,
              layerSession.deleteLayer(ref, in: &settings) == .commit else { return }
        updateCameraRaw(actionName: actionName) { $0 = settings }
        commitEditAdjustments()
    }

    /// Remove or Reset Selected Edit Layer (default Control-Option-Delete; Forward Delete when
    /// unbound) treats every selected node as something that can be "closed": local nodes are
    /// removed, while the permanent Global node has only its own adjustments reset.
    private func removeOrResetSelectedEditLayer() {
        switch selectedLayer {
        case .global:
            resetGlobalLayerAdjustments()
        case .mask:
            deleteSelectedMask()
        case .watermark:
            deleteSelectedWatermark()
        }
    }

    private func resetGlobalLayerAdjustments() {
        guard let current = metadataViewModel.editingMetadata.cameraRaw else {
            showCopyPasteFeedback(String(localized: "Global layer is already reset"))
            return
        }
        var reset = current
        GlobalLayerResetBehavior.reset(&reset, isRaw: isSelectedImageRaw)
        guard reset != current else {
            showCopyPasteFeedback(String(localized: "Global layer is already reset"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Global")) { cameraRaw in
            GlobalLayerResetBehavior.reset(&cameraRaw, isRaw: isSelectedImageRaw)
        }
        commitEditAdjustments()
        showCopyPasteFeedback(String(localized: "Global layer reset"))
    }

    private var isSelectedImageRaw: Bool {
        guard let url = selectedImageURL else { return false }
        return SupportedImageFormats.isRaw(url: url)
    }

    private var hasColorAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return hasColorAdjustments(in: activeCameraRaw)
                || editableSelectedImages.contains { hasColorAdjustments(in: $0.cameraRawSettings) }
        }
        return hasColorAdjustments(in: activeCameraRaw)
    }

    private func hasColorAdjustments(in cameraRaw: CameraRawSettings?) -> Bool {
        guard let cameraRaw else { return false }
        return cameraRaw.temperature != nil
            || cameraRaw.tint != nil
            || cameraRaw.incrementalTemperature != nil
            || cameraRaw.incrementalTint != nil
            || cameraRaw.saturation != nil
            || cameraRaw.vibrance != nil
            || cameraRaw.globalDensity != nil
    }

    private var hasExposureAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return hasExposureAdjustments(in: activeCameraRaw)
                || editableSelectedImages.contains { hasExposureAdjustments(in: $0.cameraRawSettings) }
        }
        return hasExposureAdjustments(in: activeCameraRaw)
    }

    private func hasExposureAdjustments(in cameraRaw: CameraRawSettings?) -> Bool {
        guard let cameraRaw else { return false }
        return cameraRaw.exposure2012 != nil
            || cameraRaw.contrast2012 != nil
            || cameraRaw.highlights2012 != nil
            || cameraRaw.shadows2012 != nil
            || cameraRaw.whites2012 != nil
            || cameraRaw.blacks2012 != nil
            || cameraRaw.highlightReconstruction != nil
    }

    private var hasDetailAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return hasDetailAdjustments(in: activeCameraRaw)
                || editableSelectedImages.contains { hasDetailAdjustments(in: $0.cameraRawSettings) }
        }
        return hasDetailAdjustments(in: activeCameraRaw)
    }

    private func hasDetailAdjustments(in cameraRaw: CameraRawSettings?) -> Bool {
        guard let cameraRaw else { return false }
        return cameraRaw.sharpness != nil
            || cameraRaw.clarity2012 != nil
            || cameraRaw.dehaze != nil
    }

    private var hasHSLAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return !(activeCameraRaw?.hslAdjustments?.isEmpty ?? true)
                || editableSelectedImages.contains { !($0.cameraRawSettings?.hslAdjustments?.isEmpty ?? true) }
        }
        return !(activeCameraRaw?.hslAdjustments?.isEmpty ?? true)
    }

    private var hasAnonymizerAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return !(activeCameraRaw?.anonymizer?.isEmpty ?? true)
                || editableSelectedImages.contains { !($0.cameraRawSettings?.anonymizer?.isEmpty ?? true) }
        }
        return !(activeCameraRaw?.anonymizer?.isEmpty ?? true)
    }

    private var hasFilmAdjustments: Bool {
        if isMultiImageDevelopEdit {
            return !(activeCameraRaw?.filmEmulation?.isEmpty ?? true)
                || editableSelectedImages.contains { !($0.cameraRawSettings?.filmEmulation?.isEmpty ?? true) }
        }
        return !(activeCameraRaw?.filmEmulation?.isEmpty ?? true)
    }

    private func resetColorAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetColor, actionName: String(localized: "Reset Color"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Color")) { cameraRaw in
            cameraRaw.whiteBalance = isSelectedImageRaw ? "As Shot" : nil
            cameraRaw.temperature = nil
            cameraRaw.tint = nil
            cameraRaw.incrementalTemperature = nil
            cameraRaw.incrementalTint = nil
            cameraRaw.saturation = nil
            cameraRaw.vibrance = nil
            cameraRaw.globalDensity = nil
        }
        commitEditAdjustments()
    }

    private func resetExposureAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetExposure, actionName: String(localized: "Reset Exposure"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Exposure")) { cameraRaw in
            cameraRaw.exposure2012 = nil
            cameraRaw.contrast2012 = nil
            cameraRaw.highlights2012 = nil
            cameraRaw.shadows2012 = nil
            cameraRaw.whites2012 = nil
            cameraRaw.blacks2012 = nil
            cameraRaw.highlightReconstruction = nil
        }
        commitEditAdjustments()
    }

    private func resetDetailAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetDetail, actionName: String(localized: "Reset Detail"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Detail")) { cameraRaw in
            cameraRaw.sharpness = nil
            cameraRaw.clarity2012 = nil
            cameraRaw.dehaze = nil
        }
        commitEditAdjustments()
    }

    private func resetHSLAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetHSL, actionName: String(localized: "Reset HSL"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset HSL")) { cameraRaw in
            cameraRaw.hslAdjustments = nil
        }
        commitEditAdjustments()
    }

    private func resetAnonymizerAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetAnonymizer, actionName: String(localized: "Reset Anonymizer"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Anonymizer")) { cameraRaw in
            cameraRaw.anonymizer = nil
        }
        commitEditAdjustments()
    }

    private func resetFilmAdjustments() {
        if isMultiImageDevelopEdit {
            applyMultiSelectGlobalPatch(.resetFilm, actionName: String(localized: "Reset Film"))
            return
        }
        updateCameraRaw(actionName: String(localized: "Reset Film")) { cameraRaw in
            cameraRaw.filmEmulation = nil
        }
        commitEditAdjustments()
    }

    // MARK: - Multi-Image Global Editing

    private var multiSelectGlobalHeader: some View {
        let count = editableSelectedImages.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Global Layer · \(count) photos")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    openDevelopComparisonFromMultiSelect()
                } label: {
                    Label("Compare", systemImage: "rectangle.split.2x1")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Compare selected photos side by side and click any photo to adjust it individually")
                Button("Reset Global") {
                    applyMultiSelectGlobalPatch(.globalReset, actionName: String(localized: "Reset Global"))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Reset Global layer adjustments on all \(count) selected photos (keeps masks, crops, and watermarks)")
            }
            Text("Only adjusted sliders apply to all \(count) photos. Untouched settings, masks, crops, and watermarks stay per photo.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .padding(.bottom, 6)
    }

    private func syncMultiSelectState() {
        multiSelectAnchorLoadTask?.cancel()
        multiSelectAnchorLoadTask = nil
        pendingMultiSelectPatch = DevelopMultiSelectGlobalPatch()
        pendingMultiSelectActionName = nil

        guard isMultiImageDevelopEdit, let anchor = selectedImage else {
            multiSelectAnchorSettings = nil
            if wasMultiImageDevelopEdit {
                wasMultiImageDevelopEdit = false
                persistenceSession.removeAllUndoActions()
            }
            return
        }

        wasMultiImageDevelopEdit = true
        if showCropControls {
            cropSession.isToolActive = false
            syncViewportToMetal()
            syncCleanFeed()
        }
        maskInteraction.stopBrushPainting()
        aiMaskSelection.cancelSelectionIfIdle()
        selectedLayer = .global
        persistenceSession.removeAllUndoActions()

        multiSelectAnchorSettings = anchor.cameraRawSettings
        renderPreview()

        guard !anchor.developSettingsLoaded else { return }
        let anchorURL = anchor.url
        let expectedKey = multiSelectSelectionKey
        let expectedGeneration = multiSelectPersistenceGeneration
        let readService = SwiftExifReadService()
        multiSelectAnchorLoadTask = Task {
            let loaded = await DevelopMultiSelectGlobalPersistence.loadEffectiveSettings(
                for: anchorURL,
                readService: readService
            )
            guard !Task.isCancelled else { return }
            guard isMultiImageDevelopEdit,
                  multiSelectSelectionKey == expectedKey,
                  multiSelectPersistenceGeneration == expectedGeneration,
                  selectedImageURL == anchorURL else { return }
            browserViewModel.updateImagesInPlace([anchorURL]) { image in
                image.cameraRawSettings = loaded
                image.hasDevelopEdits = loaded?.hasEffectiveEdits == true
                image.hasCropEdits = loaded?.crop?.isEffectiveCrop == true
                image.developSettingsLoaded = true
            }
            if pendingMultiSelectPatch.isEmpty {
                multiSelectAnchorSettings = loaded
            }
        }
    }

    private func applyMultiSelectGlobalPatch(
        _ patch: DevelopMultiSelectGlobalPatch,
        actionName: String
    ) {
        let targets = editableSelectedImages
        guard targets.count > 1, !patch.isEmpty else { return }
        multiSelectAnchorLoadTask?.cancel()
        multiSelectAnchorLoadTask = nil
        multiSelectPersistenceGeneration &+= 1
        let generation = multiSelectPersistenceGeneration
        let targetURLs = targets.map(\.url)
        let targetURLSet = Set(targetURLs)
        let anchorURL = selectedImageURL

        var beforeByURL: [URL: CameraRawSettings?] = [:]
        var afterByURL: [URL: CameraRawSettings?] = [:]
        browserViewModel.updateImagesInPlace(targetURLSet) { image in
            let url = image.url
            beforeByURL[url] = image.cameraRawSettings
            var updated = patch.applying(
                to: image.cameraRawSettings,
                isRaw: SupportedImageFormats.isRaw(url: url)
            )
            if url == anchorURL, let asShot = whiteBalanceSession.asShotNeutral {
                updated?.asShotNeutralTemperature = Double(asShot.temperature)
                updated?.asShotNeutralTint = Double(asShot.tint)
            }
            image.cameraRawSettings = updated
            image.hasDevelopEdits = updated?.hasEffectiveEdits == true
            image.hasCropEdits = updated?.crop?.isEffectiveCrop == true
            afterByURL[url] = updated
        }
        for url in targetURLs {
            browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
            browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
        }
        persistenceSession.recordPublishedSettingsChanges(for: targetURLs)
        if let anchorURL, let anchorAfter = afterByURL[anchorURL] {
            multiSelectAnchorSettings = anchorAfter
        }

        let snapshots = DevelopMultiSelectUndoSnapshots(
            beforeByURL: beforeByURL,
            afterByURL: afterByURL
        )
        persistenceSession.recordMultiSelectMutation(
            actionName: actionName,
            undo: { [self] in
                restoreMultiSelectSnapshots(
                    snapshots,
                    restoreBefore: true,
                    actionName: String(localized: "Undid \(actionName)")
                )
            },
            redo: { [self] in
                restoreMultiSelectSnapshots(
                    snapshots,
                    restoreBefore: false,
                    actionName: String(localized: "Redid \(actionName)")
                )
            }
        )

        showCopyPasteFeedback(String(localized: "\(actionName) (\(targets.count) photos)"))

        let readService = SwiftExifReadService()
        let writeEngine = browserViewModel.writeEngine
        let allowsCredentialedEmbed = MetadataWritePreset.current == .simple
        let previousTask = multiSelectPersistenceTask
        multiSelectPersistenceTask = Task {
            await previousTask?.value
            let outcome = await DevelopMultiSelectGlobalPersistence.persistPatch(
                patch,
                to: targetURLs,
                readService: readService,
                writeEngine: writeEngine,
                allowsCredentialedEmbed: allowsCredentialedEmbed
            )
            applyMultiSelectPersistenceOutcome(
                outcome,
                snapshots: snapshots,
                rollbackTo: beforeByURL,
                anchorURL: anchorURL,
                actionName: actionName,
                generation: generation
            )
            if generation == multiSelectPersistenceGeneration {
                multiSelectPersistenceTask = nil
            }
        }
    }

    private func restoreMultiSelectSnapshots(
        _ snapshots: DevelopMultiSelectUndoSnapshots,
        restoreBefore: Bool,
        actionName: String
    ) {
        let optimisticTargetByURL = restoreBefore ? snapshots.beforeByURL : snapshots.afterByURL
        guard !optimisticTargetByURL.isEmpty else { return }
        multiSelectAnchorLoadTask?.cancel()
        multiSelectAnchorLoadTask = nil
        multiSelectPersistenceGeneration &+= 1
        let generation = multiSelectPersistenceGeneration
        let targetURLs = Array(optimisticTargetByURL.keys)
        let anchorURL = selectedImageURL

        var previousByURL: [URL: CameraRawSettings?] = [:]
        browserViewModel.updateImagesInPlace(Set(targetURLs)) { image in
            let url = image.url
            previousByURL[url] = image.cameraRawSettings
            var restored = optimisticTargetByURL[url] ?? nil
            if url == anchorURL, let asShot = whiteBalanceSession.asShotNeutral {
                restored?.asShotNeutralTemperature = Double(asShot.temperature)
                restored?.asShotNeutralTint = Double(asShot.tint)
            }
            image.cameraRawSettings = restored
            image.hasDevelopEdits = restored?.hasEffectiveEdits == true
            image.hasCropEdits = restored?.crop?.isEffectiveCrop == true
        }
        for url in targetURLs {
            browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
            browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
        }
        persistenceSession.recordPublishedSettingsChanges(for: targetURLs)
        if let anchorURL, optimisticTargetByURL.keys.contains(anchorURL) {
            multiSelectAnchorSettings = optimisticTargetByURL[anchorURL] ?? nil
        }

        showCopyPasteFeedback(String(localized: "\(actionName) (\(targetURLs.count) photos)"))

        let readService = SwiftExifReadService()
        let writeEngine = browserViewModel.writeEngine
        let allowsCredentialedEmbed = MetadataWritePreset.current == .simple
        let previousTask = multiSelectPersistenceTask
        multiSelectPersistenceTask = Task {
            await previousTask?.value
            let refinedTargetByURL = restoreBefore ? snapshots.beforeByURL : snapshots.afterByURL
            let refinedURLs = Array(refinedTargetByURL.keys)
            let orderedSnapshots = refinedURLs.map { (url: $0, settings: refinedTargetByURL[$0] ?? nil) }

            if generation == multiSelectPersistenceGeneration {
                var changedURLs: [URL] = []
                browserViewModel.updateImagesInPlace(Set(refinedURLs)) { image in
                    guard let refined = refinedTargetByURL[image.url] else { return }
                    var resolved = refined
                    if image.url == anchorURL, let asShot = whiteBalanceSession.asShotNeutral {
                        resolved?.asShotNeutralTemperature = Double(asShot.temperature)
                        resolved?.asShotNeutralTint = Double(asShot.tint)
                    }
                    if image.cameraRawSettings != resolved {
                        image.cameraRawSettings = resolved
                        image.hasDevelopEdits = resolved?.hasEffectiveEdits == true
                        image.hasCropEdits = resolved?.crop?.isEffectiveCrop == true
                        changedURLs.append(image.url)
                    }
                }
                for url in changedURLs {
                    browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
                    browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
                }
                if let anchorURL,
                   changedURLs.contains(anchorURL),
                   isMultiImageDevelopEdit,
                   selectedImageURL == anchorURL,
                   pendingMultiSelectPatch.isEmpty,
                   let resolvedAnchor = refinedTargetByURL[anchorURL] {
                    multiSelectAnchorSettings = resolvedAnchor
                }
            }

            let outcome = await DevelopMultiSelectGlobalPersistence.persistSnapshots(
                orderedSnapshots,
                readService: readService,
                writeEngine: writeEngine,
                allowsCredentialedEmbed: allowsCredentialedEmbed
            )
            applyMultiSelectPersistenceOutcome(
                outcome,
                snapshots: nil,
                rollbackTo: previousByURL,
                anchorURL: anchorURL,
                actionName: actionName,
                generation: generation
            )
            if generation == multiSelectPersistenceGeneration {
                multiSelectPersistenceTask = nil
            }
        }
    }

    private func applyMultiSelectPersistenceOutcome(
        _ outcome: DevelopMultiSelectPersistenceOutcome,
        snapshots: DevelopMultiSelectUndoSnapshots?,
        rollbackTo previousByURL: [URL: CameraRawSettings?],
        anchorURL: URL?,
        actionName: String,
        generation: UInt64
    ) {
        if let snapshots {
            for (url, diskBefore) in outcome.beforeByURL {
                snapshots.beforeByURL[url] = diskBefore
            }
            for (url, diskMerged) in outcome.mergedByURL {
                snapshots.afterByURL[url] = diskMerged
            }
        }

        let isLatestGeneration = (generation == multiSelectPersistenceGeneration)

        if isLatestGeneration {
            let mergedURLs = Set(outcome.mergedByURL.keys)
            if !mergedURLs.isEmpty {
                var changedURLs: [URL] = []
                browserViewModel.updateImagesInPlace(mergedURLs) { image in
                    guard let diskMerged = outcome.mergedByURL[image.url] else { return }
                    var resolved = diskMerged
                    if image.url == anchorURL, let asShot = whiteBalanceSession.asShotNeutral {
                        resolved?.asShotNeutralTemperature = Double(asShot.temperature)
                        resolved?.asShotNeutralTint = Double(asShot.tint)
                    }
                    if image.cameraRawSettings != resolved {
                        image.cameraRawSettings = resolved
                        image.hasDevelopEdits = resolved?.hasEffectiveEdits == true
                        image.hasCropEdits = resolved?.crop?.isEffectiveCrop == true
                        changedURLs.append(image.url)
                    }
                    image.developSettingsLoaded = true
                }
                for url in changedURLs {
                    browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
                    browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
                }
                if let anchorURL,
                   changedURLs.contains(anchorURL),
                   isMultiImageDevelopEdit,
                   selectedImageURL == anchorURL,
                   pendingMultiSelectPatch.isEmpty,
                   let resolvedAnchor = outcome.mergedByURL[anchorURL] {
                    multiSelectAnchorSettings = resolvedAnchor
                }
            }
        }

        let failedURLs = Set(outcome.failures.keys)
        if !failedURLs.isEmpty {
            if isLatestGeneration {
                browserViewModel.updateImagesInPlace(failedURLs) { image in
                    guard let previous = previousByURL[image.url] else { return }
                    image.cameraRawSettings = previous
                    image.hasDevelopEdits = previous?.hasEffectiveEdits == true
                    image.hasCropEdits = previous?.crop?.isEffectiveCrop == true
                }
                for url in failedURLs {
                    browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
                    browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
                }
                if let anchorURL,
                   failedURLs.contains(anchorURL),
                   isMultiImageDevelopEdit,
                   selectedImageURL == anchorURL,
                   pendingMultiSelectPatch.isEmpty,
                   let previousAnchor = previousByURL[anchorURL] {
                    multiSelectAnchorSettings = previousAnchor
                }
            }
            let failedNames = failedURLs.map(\.lastPathComponent).sorted().joined(separator: ", ")
            showCopyPasteFeedback(String(localized: "\(actionName): failed on \(failedURLs.count) photo(s) (\(failedNames))"))
        }
        onPendingStatusChanged?()
    }

    private func resetDevelopAdjustmentsKeepingCrop() {
        updateCameraRaw(actionName: String(localized: "Reset")) { cameraRaw in
            DevelopAdjustmentsResetBehavior.reset(&cameraRaw, isRaw: isSelectedImageRaw)
        }
        selectedLayer = .global
        maskInteraction.stopBrushPainting()
        commitDevelopReset()
    }

    private var saveButtonLabel: String {
        let formatName: String
        if isHDREnabled {
            let format = ExportFormatHDR(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportFormatHDR) ?? "") ?? .jxl
            formatName = String(localized: "HDR \(format.displayName)")
        } else {
            let format = ExportFormatSDR(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportFormatSDR) ?? "") ?? .jpeg
            formatName = format.displayName
        }
        return exportSession.isExporting ? String(localized: "Saving \(formatName)...") : String(localized: "Save \(formatName)")
    }

    private func saveCurrentRenderedImage() {
        guard let selectedImageURL else { return }
        if EditedImageRenderer.currentEditVersionsMode == .allVersions,
           let catalog = developVersionCatalog, !catalog.versions.isEmpty {
            exportAllDevelopVersions()
            return
        }
        let settings = metadataViewModel.editingMetadata.cameraRaw
        let maskCount = settings?.localAdjustments?.count ?? 0
        editLog.info("saveCurrentRenderedImage: \(maskCount) mask(s), exp=\(settings?.exposure2012 ?? 0)")
        if maskCount > 0, let masks = settings?.localAdjustments {
            for (i, m) in masks.enumerated() {
                editLog.info("  save mask[\(i)]: exp=\(m.exposure ?? 0) enabled=\(m.enabled)")
            }
        }
        let folderURL = metadataViewModel.currentFolderURL ?? selectedImageURL.deletingLastPathComponent()
        let askedFolder = askForDevelopExportFolder(
            startingAt: folderURL, message: String(localized: "Choose a destination folder for the exported file")
        )
        guard !askedFolder.cancelled else { return }
        // A named version's file is told apart from the Main Edit's, as in Export All Versions.
        let activeVersion = activeNamedDevelopVersion
        let filenameSuffix = activeVersion.map {
            EditExportPipeline.namedVersionFilenameSuffix($0.name)
        } ?? ""
        let outputFolder = EditedImageRenderer.resolveOutputFolder(
            sourceURL: selectedImageURL, rootFolder: folderURL,
            isHDR: settings?.hdrEditMode == 1, formatPrefix: "Edited", askedFolder: askedFolder.url)
        exportSession.requestExport {
            let directoryCommit = try await ExportDirectoryService.shared.ensureDirectory(
                at: outputFolder
            )
            // Directory creation is a synchronous durable commit once the filesystem call
            // starts. If cancellation arrived during it, retain the folder but do not begin
            // the substantially more expensive render.
            guard !directoryCommit.cancellationRequestedAfterCommit else {
                throw CancellationError()
            }
            try Task.checkCancellation()
            let engine = browserViewModel.writeEngine
            let failureTracker = MetadataFailureTracker()
            // Wait for the pending Develop write, then render the live copy resolved against
            // what is now on disk (live authoritative). The render-time redaction check then
            // compares against the same saved state instead of racing the write.
            let renderSettings = try await EditExportPipeline.resolveDevelopSaveSettings(
                for: selectedImageURL,
                live: {
                    // The buffer only if it still belongs to this photo.
                    metadataViewModel.selectedURLs.count == 1
                        && metadataViewModel.selectedURLs.first == selectedImageURL
                        ? metadataViewModel.editingMetadata.cameraRaw : settings
                },
                liveIsNamedVersion: activeVersion != nil
            )
            // Never overwrite: a RAW+JPEG pair (IMG_1.ARW / IMG_1.JPG) or a repeated save
            // would otherwise silently replace an existing file with the same name.
            let outputURL: URL
            do {
                outputURL = try await EditExportPipeline.renderItem(
                    sourceURL: selectedImageURL, cameraRaw: renderSettings, kind: .format,
                    outputFolder: outputFolder, folderURL: folderURL,
                    writeEngine: engine, failureTracker: failureTracker,
                    outputFilenameSuffix: filenameSuffix,
                    collisionPolicy: .appendNumber
                )
            } catch is RedactionMissingFromRenderError {
                throw DevelopSaveError.redactionMissing(selectedImageURL.lastPathComponent)
            }
            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            browserViewModel.thumbnailService.invalidateThumbnail(for: outputURL)
            return DevelopExportPersistenceResult(
                outputURL: outputURL,
                metadataWasCopied: copyFailures.isEmpty && overlayFailures.isEmpty,
                watermarkWasMissing: !watermarkWarnings.isEmpty
            )
        } onPersisted: { result in
            let url = result.outputURL
            // Same warning the batch export paths surface (BatchOperationResult).
            let savedNotice = String(localized: "Saved \(url.lastPathComponent) to \(url.deletingLastPathComponent().lastPathComponent)")
            let watermarkWarning = result.watermarkWasMissing
                ? " — " + String(localized: "watermark image missing (saved without it)")
                : ""
            workspaceSession.showNotice(
                savedNotice + watermarkWarning,
                revealURL: url
            )
        }
    }

    /// Honors the Export Location setting like the browser's Export/Save As/Sign paths.
    /// `cancelled` when the user dismisses the folder prompt; `url` is nil when none is configured.
    private func askForDevelopExportFolder(startingAt folderURL: URL, message: String) -> (cancelled: Bool, url: URL?) {
        switch ExportDestinationPrompt.resolve(
            for: EditedImageRenderer.currentLocationMode, startingAt: folderURL, message: message
        ) {
        case .cancelled: return (true, nil)
        case .folder(let url): return (false, url)
        }
    }

    /// Renders the Main Edit and every named version of the open photo, one file each. The Main
    /// Edit keeps the plain filename; each version adds its name (`IMG_1234 Black and White.jpg`).
    /// The open version renders from the live buffer (after the same flush as Save); the others
    /// from their saved snapshots. Every render carries the photo's saved redactions.
    private func exportAllDevelopVersions() {
        guard let selectedImageURL, let catalog = developVersionCatalog,
              !catalog.versions.isEmpty else { return }
        let folderURL = metadataViewModel.currentFolderURL ?? selectedImageURL.deletingLastPathComponent()
        let askedFolder = askForDevelopExportFolder(
            startingAt: folderURL, message: String(localized: "Choose a destination folder for the exported versions")
        )
        guard !askedFolder.cancelled else { return }
        let activeVersionID = catalog.activeVersionID
        let versions = catalog.versions
        let fallbackLive = metadataViewModel.editingMetadata.cameraRaw

        exportSession.requestExport {
            // Flushes the pending Primary write and resolves the open state exactly like Save.
            let liveSettings = try await EditExportPipeline.resolveDevelopSaveSettings(
                for: selectedImageURL,
                live: {
                    metadataViewModel.selectedURLs.count == 1
                        && metadataViewModel.selectedURLs.first == selectedImageURL
                        ? metadataViewModel.editingMetadata.cameraRaw : fallbackLive
                },
                liveIsNamedVersion: activeVersionID != nil
            )
            let saved = await EditExportPipeline.loadSavedDevelopState(selectedImageURL)

            struct Variant { let name: String; let suffix: String; let settings: CameraRawSettings? }
            var variants = [Variant(
                name: String(localized: "Main Edit"), suffix: "",
                settings: activeVersionID == nil ? liveSettings : saved.persisted
            )]
            for version in versions {
                variants.append(Variant(
                    name: version.name,
                    suffix: EditExportPipeline.namedVersionFilenameSuffix(version.name),
                    settings: version.id == activeVersionID
                        ? liveSettings
                        : EditExportPipeline.namedVersionRenderSettings(
                            version.snapshot.settings, saved: saved.persisted)
                ))
            }

            let engine = browserViewModel.writeEngine
            let failureTracker = MetadataFailureTracker()
            var outputURLs: [URL] = []
            var failures: [String] = []
            var firstError: Error?
            var createdFolders: Set<URL> = []
            for variant in variants {
                try Task.checkCancellation()
                // HDR and SDR versions of one photo can land in different folders.
                let outputFolder = EditedImageRenderer.resolveOutputFolder(
                    sourceURL: selectedImageURL, rootFolder: folderURL,
                    isHDR: variant.settings?.hdrEditMode == 1, formatPrefix: "Edited",
                    askedFolder: askedFolder.url)
                do {
                    if !createdFolders.contains(outputFolder) {
                        let commit = try await ExportDirectoryService.shared.ensureDirectory(at: outputFolder)
                        guard !commit.cancellationRequestedAfterCommit else { throw CancellationError() }
                        createdFolders.insert(outputFolder)
                    }
                    let outputURL = try await EditExportPipeline.renderItem(
                        sourceURL: selectedImageURL, cameraRaw: variant.settings, kind: .format,
                        outputFolder: outputFolder, folderURL: folderURL,
                        writeEngine: engine, failureTracker: failureTracker,
                        outputFilenameSuffix: variant.suffix,
                        collisionPolicy: .appendNumber
                    )
                    browserViewModel.thumbnailService.invalidateThumbnail(for: outputURL)
                    outputURLs.append(outputURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let mapped: Error = error is RedactionMissingFromRenderError
                        ? DevelopSaveError.redactionMissing(selectedImageURL.lastPathComponent)
                        : error
                    firstError = firstError ?? mapped
                    failures.append("\(variant.name): \(mapped.localizedDescription)")
                }
            }
            guard let firstURL = outputURLs.first else {
                throw firstError ?? CancellationError()
            }
            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            return DevelopExportPersistenceResult(
                outputURL: firstURL,
                metadataWasCopied: copyFailures.isEmpty && overlayFailures.isEmpty,
                watermarkWasMissing: !watermarkWarnings.isEmpty,
                savedCount: outputURLs.count,
                failures: failures
            )
        } onPersisted: { result in
            let url = result.outputURL
            let fileName = selectedImageURL.lastPathComponent
            let folderName = url.deletingLastPathComponent().lastPathComponent
            var notice = result.savedCount == 1
                ? String(localized: "Saved 1 version of \(fileName) to \(folderName)")
                : String(localized: "Saved \(result.savedCount) versions of \(fileName) to \(folderName)")
            if result.watermarkWasMissing {
                notice += " — " + String(localized: "a watermark image is missing (saved without it)")
            }
            if !result.failures.isEmpty {
                notice += " — " + String(localized: "not saved: \(result.failures.joined(separator: "; "))")
            }
            workspaceSession.showNotice(notice, revealURL: url)
        }
    }

    private func signedIntString(_ value: Double) -> String {
        let intValue = Int(value.rounded())
        if intValue > 0 { return "+\(intValue)" }
        return "\(intValue)"
    }

    private func signedDoubleString(_ value: Double, precision: Int = 2) -> String {
        // Locale-aware decimal separator (Norwegian shows "1,25").
        let absValue = abs(value).formatted(.number.precision(.fractionLength(precision)).grouping(.never))
        if value > 0 { return "+\(absValue)" }
        if value < 0 { return "-\(absValue)" }
        return absValue
    }

    /// The current edit buffer is newer than the filmstrip model until the next commit, so use
    /// it when the clicked thumbnail is the actively edited image. Other thumbnails use their
    /// already-loaded Camera Raw settings.
    private func filmstripSettings(for image: ImageFile) -> CameraRawSettings? {
        if image.url == selectedImageURL,
           let current = metadataViewModel.editingMetadata.cameraRaw {
            return current
        }
        return image.cameraRawSettings
    }

    private func copyFilmstripSettings(from image: ImageFile) {
        guard let settings = filmstripSettings(for: image) else {
            showCopyPasteFeedback(String(localized: "No develop settings"))
            return
        }
        browserViewModel.copiedCameraRawSettings = settings
        showCopyPasteFeedback(String(localized: "Copied from \(image.filename)"))
    }

    /// Apply the shared settings clipboard to explicit targets without changing which thumbnails
    /// are selected. A single active-image target takes the live edit-buffer path; every other
    /// case uses the existing multi-image writer.
    private func pasteCopiedSettings(to urls: Set<URL>) {
        guard let settings = browserViewModel.copiedCameraRawSettings, !urls.isEmpty else { return }
        if urls.count == 1, urls.first == selectedImageURL {
            performWhenSelectedImageReady(String(localized: "Paste")) {
                pasteCameraRawSettings(settings, includeCrop: false, feedback: String(localized: "Pasted to 1 image"))
            }
        } else {
            // Feedback with the real counts comes from the write's completion.
            pasteToMultipleImages(settings, urls: urls, includeCrop: false)
        }
    }

    /// Single-photo paste and template apply merge into the selected photo's saved settings, so
    /// they need its metadata loaded. Until then the action is queued for that photo (loading it
    /// now instead of after the browser's selection debounce) and runs once the load finishes;
    /// it is dropped, with feedback, if the selection moves on first. Slider and tool edits keep
    /// the plain load gate.
    private func performWhenSelectedImageReady(_ actionName: String, _ action: @escaping @MainActor () -> Void) {
        if canMutateSingleImageDevelop {
            action()
            return
        }
        guard let image = selectedImage else { return }
        let metadataViewModel = metadataViewModel
        if metadataViewModel.selectedURLs != [image.url] {
            metadataViewModel.loadSelectionMetadataNow(for: [image], folderURL: browserViewModel.currentFolderURL)
        }
        Task { @MainActor in
            await metadataViewModel.waitForMetadataLoad()
            guard selectedImageURL == image.url, canMutateSingleImageDevelop else {
                showCopyPasteFeedback(String(localized: "\(actionName) not applied: the selection changed"))
                return
            }
            action()
        }
    }

    /// Resolve-style direct copy: the clicked thumbnail is the source and the selection remains
    /// the destination. Crop stays opt-in, matching every other ordinary settings paste.
    private func applyFilmstripSettingsFromImageToCurrentSelection(_ image: ImageFile) {
        guard let settings = filmstripSettings(for: image) else {
            showCopyPasteFeedback(String(localized: "No develop settings"))
            return
        }
        let targets = browserViewModel.selectedImageIDs
        guard !targets.isEmpty else { return }
        browserViewModel.copiedCameraRawSettings = settings
        pasteCopiedSettings(to: targets)
    }

    private func pasteCameraRawSettings(_ source: CameraRawSettings, includeCrop: Bool, feedback: String) {
        // Same merge as the multi-image paste (the photo's own masks and watermarks stay, the
        // copied ones are appended), with fresh mask IDs so pasted masks are independent of the
        // source's.
        let result = CameraRawSettings.pastedIntoEditorResult(
            source, onto: metadataViewModel.editingMetadata.cameraRaw, includeCrop: includeCrop,
            targetUsesIncrementalWhiteBalance: usesIncrementalWhiteBalance
        )
        updateCameraRaw(actionName: String(localized: "Paste Settings")) { cameraRaw in
            cameraRaw = result.settings
        }
        commitEditAdjustments()
        showCopyPasteFeedback([feedback, result.skippedLayersMessage].compactMap { $0 }.joined(separator: ". "))
    }

    private func applyDevelopTemplate(_ template: DevelopTemplate) {
        let current = metadataViewModel.editingMetadata.cameraRaw
        let result = template.applicationResult(
            preserving: current, targetUsesIncrementalWhiteBalance: usesIncrementalWhiteBalance)

        resetCropZoom()
        selectedLayer = .global
        maskInteraction.stopBrushPainting()
        updateCameraRaw(actionName: String(localized: "Apply Template")) { cameraRaw in
            cameraRaw = result.settings
        }

        if metadataViewModel.editingMetadata.cameraRaw == nil {
            commitDevelopReset()
        } else {
            commitEditAdjustments()
        }
        showCopyPasteFeedback([String(localized: "Applied \(template.name)"), result.skippedLayersMessage]
            .compactMap { $0 }.joined(separator: ". "))
    }

    private func pasteToMultipleImages(_ source: CameraRawSettings, urls: Set<URL>, includeCrop: Bool) {
        guard let folderURL = metadataViewModel.currentFolderURL else { return }

        var cameraRaw = source
        if !includeCrop {
            cameraRaw.crop = nil
        }
        cameraRaw.hasSettings = true

        // Update in-memory ImageFile state for immediate visual feedback, keeping each photo's
        // previous state so files whose write fails or is refused can be restored.
        var previousState: [URL: (settings: CameraRawSettings?, hasDevelopEdits: Bool, hasCropEdits: Bool)] = [:]
        var skippedLayers = 0
        var pastedURLs: [URL] = []
        let anchorURL = selectedImageURL
        var pastedAnchorSettings: CameraRawSettings?
        var updatedAnchor = false
        browserViewModel.updateImagesInPlace(urls) { image in
            let url = image.url
            previousState[url] = (image.cameraRawSettings, image.hasDevelopEdits, image.hasCropEdits)
            let result = CameraRawSettings.pastedResult(
                cameraRaw, onto: image.cameraRawSettings, includeCrop: includeCrop,
                maskIdentity: .keepUnlessTaken, watermarkIdentity: .keepUnlessTaken,
                targetUsesIncrementalWhiteBalance: !SupportedImageFormats.isRaw(url: url)
            )
            skippedLayers += result.skippedLayerCount
            image.cameraRawSettings = result.settings
            image.hasDevelopEdits = true
            if includeCrop, cameraRaw.crop?.isEffectiveCrop == true {
                image.hasCropEdits = true
            }
            if url == anchorURL {
                pastedAnchorSettings = image.cameraRawSettings
                updatedAnchor = true
            }
            pastedURLs.append(url)
        }
        for url in pastedURLs {
            browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
            browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
        }
        if isMultiImageDevelopEdit, updatedAnchor {
            multiSelectAnchorLoadTask?.cancel()
            multiSelectAnchorLoadTask = nil
            multiSelectPersistenceGeneration &+= 1
            multiSelectAnchorSettings = pastedAnchorSettings
        }
        persistenceSession.recordPublishedSettingsChanges(for: pastedURLs)
        @MainActor func restorePreviousState(of failedURLs: some Sequence<URL>) {
            let restoredURLs = failedURLs.filter { previousState[$0] != nil }
            let currentAnchorURL = selectedImageURL
            var restoredAnchorSettings: CameraRawSettings?
            var restoredAnchor = false
            browserViewModel.updateImagesInPlace(restoredURLs) { image in
                guard let previous = previousState[image.url] else { return }
                image.cameraRawSettings = previous.settings
                image.hasDevelopEdits = previous.hasDevelopEdits
                image.hasCropEdits = previous.hasCropEdits
                if image.url == currentAnchorURL {
                    restoredAnchorSettings = image.cameraRawSettings
                    restoredAnchor = true
                }
            }
            for url in restoredURLs {
                browserViewModel.thumbnailService.invalidateEditedThumbnail(for: url)
                browserViewModel.fullScreenImageCache.invalidateEditedImage(for: url)
            }
            if isMultiImageDevelopEdit, restoredAnchor {
                multiSelectAnchorSettings = restoredAnchorSettings
            }
        }

        // Write camera raw settings to XMP in the image files. The coordinator owns the task and
        // active-session result publication; the write itself remains on the existing serialized
        // metadata engine and is allowed to finish if the workspace closes mid-transaction.
        // RAW never gets an embedded write (it would corrupt maker data); its Develop lives only
        // in the XMP sidecar. Any other file with a sidecar gets it updated too, because the
        // sidecar's crs wins on load and would otherwise resurrect the pre-paste settings.
        let sidecarService = XMPSidecarService()
        let targetURLs = Array(urls.filter { !SupportedImageFormats.isRaw(url: $0) })
        let writeEngine = browserViewModel.writeEngine
        // Reload the currently displayed image once its paste has landed, so the editor doesn't
        // read the pre-paste sidecar back over the in-memory result.
        let reloadedURL = selectedImageURL.flatMap { urls.contains($0) ? $0 : nil }
        // Per-file outcome: a failing or refused file never stops the rest of the batch.
        // `failures` = nothing was written (rolled back in memory); `sidecarOnly` = the sidecar
        // (which wins on load) took the paste but the embedded copy wasn't updated, so the
        // pasted state stays in memory and the file is reported.
        var failures: [URL: String] = [:]
        var sidecarOnly: [URL: String] = [:]
        var writtenURLs = Set<URL>()
        @MainActor func recordEmbeddedFailure(_ url: URL, _ message: String) {
            if writtenURLs.contains(url) {
                sidecarOnly[url] = message
            } else {
                failures[url] = message
            }
        }
        @MainActor func pasteWrites() async throws {
            // Sidecar probes and per-file header reads stay off the main thread.
            let sidecarURLs = await Self.pasteSidecarTargets(Array(urls), sidecarService: sidecarService)
            for url in sidecarURLs {
                try Task.checkCancellation()
                do {
                    try await sidecarService.pasteCameraRawSerialized(cameraRaw, includeCrop: includeCrop, for: url)
                    writtenURLs.insert(url)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    failures[url] = error.localizedDescription
                }
            }
            // A file whose sidecar failed isn't half-written into its embedded XMP as well.
            let embedURLs = targetURLs.filter { failures[$0] == nil }
            guard !embedURLs.isEmpty else { return }

            // Simple crs scalar fields via the canonical serializer (ACR-style signed
            // ints, +exposure) — shared with the export engine and MetadataViewModel so
            // the three write paths can't drift. Crop is written separately below
            // (merge-style, per aspect group), so serialize a crop-less copy and drop the
            // empty crop keys it emits; the per-group crop handling adds them back.
            var bare = cameraRaw
            bare.crop = nil
            var fields = bare.developWriteFields()
            for key in [MetadataFieldKey.crsCropTop, .crsCropLeft, .crsCropBottom,
                        .crsCropRight, .crsCropAngle, .crsHasCrop,
                        .crsCropConstrainToWarp, .crsCropConstrainToUnitSquare] {
                fields.removeValue(forKey: key)
            }

            func cropFields(for crop: CameraRawCrop) -> [MetadataFieldKey: String] {
                [
                    .crsCropTop: crop.top.map { String(format: "%.6f", $0) } ?? "",
                    .crsCropLeft: crop.left.map { String(format: "%.6f", $0) } ?? "",
                    .crsCropBottom: crop.bottom.map { String(format: "%.6f", $0) } ?? "",
                    .crsCropRight: crop.right.map { String(format: "%.6f", $0) } ?? "",
                    .crsCropAngle: crop.angle.map { String(format: "%.6f", $0) } ?? "",
                    .crsHasCrop: "True",
                ]
            }
            let crop = (cameraRaw.crop?.isEmpty == false) ? cameraRaw.crop : nil
            let cropIsAngled = abs(crop?.angle ?? 0) > 0.0001
            if let crop, !cropIsAngled {
                fields.merge(cropFields(for: crop)) { _, new in new }
            }

            // Carry tone curve and masks too — a paste without them leaves the
            // targets rendering differently from the source. Masks only when the
            // source has some (merge-style, no replaceCameraRawBlock), merged per file
            // with paste semantics: ordinary masks / watermarks replaced, the file's
            // Anonymizer masks and active global Anonymizer always kept.
            let structuredData = StructuredWriteData.developPaste(cameraRaw)

            // Camera Raw-only embed: no descriptive rewrite, never into a file whose metadata
            // wouldn't fit, and (outside Simple) never into a file with Content Credentials.
            // One file per write so a failure is attributed to that file and the rest continue.
            let allowsCredentialedEmbed = MetadataWritePreset.current == .simple
            var aspectByURL: [URL: Double?] = [:]
            if crop != nil, cropIsAngled {
                // crs crop fields use Adobe's un-rotated-frame corner encoding, which depends
                // on each target's pixel aspect.
                for (aspect, groupURLs) in await Self.pixelAspectGroups(embedURLs) {
                    for url in groupURLs { aspectByURL[url] = aspect }
                }
            }
            for url in embedURLs {
                try Task.checkCancellation()
                var urlFields = fields
                if let crop, cropIsAngled {
                    let aspect = aspectByURL[url] ?? nil
                    urlFields.merge(cropFields(for: crop.encodedForACR(aspect: aspect))) { _, new in new }
                }
                do {
                    let report = try await writeEngine.writeDevelopFields(
                        urlFields, to: [url], structuredData: structuredData,
                        allowsCredentialedEmbed: allowsCredentialedEmbed
                    )
                    if let message = report.message {
                        recordEmbeddedFailure(url, message)
                    } else {
                        writtenURLs.insert(url)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    recordEmbeddedFailure(url, error.localizedDescription)
                }
            }
        }

        let total = urls.count
        persistenceSession.scheduleBatchPersistence {
            do {
                try await pasteWrites()
            } catch {
                // Cancelled (or unexpected) mid-batch: only files where nothing was written go
                // back to their old state; a landed sidecar wins on load, so its paste stays.
                restorePreviousState(of: urls.filter { !writtenURLs.contains($0) })
                throw error
            }
            restorePreviousState(of: failures.keys)
            let pastedCount = total - failures.count
            var feedback: String
            if failures.isEmpty {
                switch (total == 1, includeCrop) {
                case (true, false): feedback = String(localized: "Pasted to 1 image")
                case (true, true): feedback = String(localized: "Pasted to 1 image (with crop)")
                case (false, false): feedback = String(localized: "Pasted to \(total) images")
                case (false, true): feedback = String(localized: "Pasted to \(total) images (with crop)")
                }
            } else {
                let failedNames = failures.keys.map(\.lastPathComponent).sorted().joined(separator: ", ")
                feedback = includeCrop
                    ? String(localized: "Pasted to \(pastedCount) of \(total) images (with crop); \(failures.count) failed: \(failedNames)")
                    : String(localized: "Pasted to \(pastedCount) of \(total) images; \(failures.count) failed: \(failedNames)")
            }
            if !sidecarOnly.isEmpty {
                let sidecarNames = sidecarOnly.keys.map(\.lastPathComponent).sorted().joined(separator: ", ")
                feedback += ". " + String(localized: "Pasted to the XMP sidecar only (embedded copy not updated): \(sidecarNames)")
            }
            if skippedLayers > 0 {
                feedback += ". " + (skippedLayers == 1
                    ? String(localized: "1 layer skipped (layer limit)")
                    : String(localized: "\(skippedLayers) layers skipped (layer limit)"))
            }
            showCopyPasteFeedback(feedback)
            if let reloadedURL, workspaceSession.isWorkspaceActive, selectedImageURL == reloadedURL {
                // The active photo's settings are replaced from disk; its history no longer
                // describes them, so it can't be undone back over the paste.
                persistenceSession.removeAllUndoActions()
                metadataViewModel.loadMetadata(for: browserViewModel.selectedImages, folderURL: folderURL)
                editLog.info("[\(reloadedURL.lastPathComponent)] loadSelectedImagePreview triggered by: pasteCameraRaw")
                loadSelectedImagePreview()
            }
            if !failures.isEmpty || !sidecarOnly.isEmpty {
                throw DevelopPasteFailedError(failures: failures, sidecarOnly: sidecarOnly, total: total)
            }
        }

        onPendingStatusChanged?()
    }

    /// Paste targets whose sidecar must be updated: every RAW (its Develop lives only there) and
    /// any other file that already has one, since the sidecar's crs wins on load.
    @concurrent
    nonisolated private static func pasteSidecarTargets(
        _ urls: [URL],
        sidecarService: XMPSidecarService
    ) async -> [URL] {
        // The JPEG of a RAW+JPEG pair keeps its develop embedded; the shared stem sidecar's crs
        // belongs to the RAW and must not receive the JPEG's paste.
        urls.filter {
            SupportedImageFormats.isRaw(url: $0)
                || (sidecarService.sidecarExists(for: $0)
                    && !PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: $0, requiringFreshListing: true))
        }
    }

    /// Groups files by stored pixel aspect (a header read per file) for ACR crop encoding.
    @concurrent
    nonisolated private static func pixelAspectGroups(_ urls: [URL]) async -> [Double?: [URL]] {
        var groups: [Double?: [URL]] = [:]
        for url in urls {
            groups[ImagePixelAspect.aspect(at: url), default: []].append(url)
        }
        return groups
    }

    private func showCopyPasteFeedback(_ message: String) {
        workspaceSession.showNotice(message)
    }

    private func isTextFieldActive() -> Bool { Self.isTextFieldActive() }

    private static func isTextFieldActive() -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        if let responder = window.firstResponder {
            return responder is NSText || responder is NSTextView
        }
        return false
    }

    /// Whether Develop owns keyboard input for an event in `window`: its window is key and no
    /// recovery or save overlay, modal panel or sheet is in front of it.
    private func developOwnsInput(in window: NSWindow?) -> Bool {
        Self.ownsInput(in: window, workspaceInput: workspaceInput, keyboardWindow: keyboardWindow)
    }

    private static func ownsInput(
        in window: NSWindow?,
        workspaceInput: DevelopWorkspaceInputCoordinator,
        keyboardWindow: DevelopKeyboardWindowReference
    ) -> Bool {
        !workspaceInput.isOverlayPresented && keyboardWindow.admitsInput(in: window)
    }

    /// Whether handleKeyEvent takes a hold or paste gesture itself once Develop owns input,
    /// so the chord's menu command must not also run as an alternate. ⌘D is always consumed;
    /// ⌥V only when it has settings to paste and no text field is typing.
    private static func takesDevelopGesture(_ chord: KeyboardShortcutChord, browserViewModel: BrowserViewModel) -> Bool {
        switch chord {
        case KeyboardShortcutChord(key: "d", modifiers: .command): true
        case KeyboardShortcutChord(key: "v", modifiers: .option): !isTextFieldActive() && developPaste(from: browserViewModel) != nil
        default: false
        }
    }

    /// The copied settings and the photos a paste gesture applies them to, or nil when the
    /// gesture has nothing to paste and passes the key on.
    private static func developPaste(from browserViewModel: BrowserViewModel) -> (settings: CameraRawSettings, urls: Set<URL>)? {
        guard let copied = browserViewModel.copiedCameraRawSettings, !browserViewModel.selectedImageIDs.isEmpty else { return nil }
        return (copied, browserViewModel.selectedImageIDs)
    }

    private func resetCropZoom() {
        cropSession.resetPreviewZoom()
    }

    // MARK: - Edit Zoom / Pan

    /// Image dimensions from the Metal source texture (resolution-stable across Phase 1→2).
    /// Falls back to sourceCIImage/sourceImage for initial display before texture upload.
    private var metalImageSize: CGSize? {
        metalPipeline?.sourceTextureSize ?? sourceCIImage?.extent.size ?? sourceImage?.size
    }

    /// Current paired viewport for the Metal shader and Core Image fallback.
    private var currentViewport: DevelopPreviewViewport {
        guard let imageSize = metalImageSize else { return .identity }
        return previewNavigation.viewport(
            containerSize: previewPaneFrame.size,
            imageSize: imageSize
        )
    }

    private func editCropViewport(in containerSize: CGSize, imageSize: CGSize) -> DevelopPreviewViewport {
        previewNavigation.cropViewport(
            containerSize: containerSize,
            imageSize: imageSize,
            crop: displayCrop,
            angleDegrees: displayCropAngle,
            handlePadding: EditCropPreviewFraming.handlePadding(isCropToolActive: false)
        )
    }

    /// Sync the current zoom/pan state to the Metal pipeline's viewport parameters.
    /// Crop editing still uses a source-aspect MTKView and identity viewport, while
    /// confirmed crops render through a Metal crop viewport so high zoom/pan stays stable.
    private func syncViewportToMetal() {
        if showCropControls, !isShowingBefore {
            // Crop editing path: frame matches source aspect → identity viewport (stretch-to-fill)
            metalPipeline?.updateViewport(
                zoomScale: 1.0,
                offset: .zero,
                containerSize: CGSize(width: 100, height: 100),
                imageSize: CGSize(width: 100, height: 100)
            )
            metalCoordinator.viewportOrigin = .zero
            metalCoordinator.viewportSize = SIMD2<Float>(1, 1)
            metalSession.requestRedraw()
            return
        }

        if isCropEnabled, !isShowingBefore {
            let imageSize = metalImageSize ?? currentImageSize ?? CGSize(width: 1, height: 1)
            let crop = displayCrop
            metalPipeline?.updateCropViewport(
                containerSize: previewPaneFrame.size,
                imageSize: imageSize,
                cropLeft: crop.left,
                cropTop: crop.top,
                cropRight: crop.right,
                cropBottom: crop.bottom,
                angleDegrees: displayCropAngle,
                zoomScale: editZoomScale,
                offset: editOffset,
                handlePadding: EditCropPreviewFraming.handlePadding(isCropToolActive: false)
            )
            let viewport = editCropViewport(in: previewPaneFrame.size, imageSize: imageSize)
            metalCoordinator.viewportOrigin = viewport.origin
            metalCoordinator.viewportSize = viewport.size
            metalSession.requestRedraw()
            return
        }

        guard let imageSize = metalImageSize else { return }
        metalPipeline?.updateViewport(
            zoomScale: editZoomScale,
            offset: editOffset,
            containerSize: previewPaneFrame.size,
            imageSize: imageSize
        )
        // Also sync to the CIImage fallback path (used for "before" toggle)
        let viewport = currentViewport
        metalCoordinator.viewportOrigin = viewport.origin
        metalCoordinator.viewportSize = viewport.size
        metalSession.requestRedraw()
    }

    private func resetEditZoom() {
        previewNavigation.reset()
        syncViewportToMetal()
    }

    private func handleEditScrollZoom(delta: CGFloat, event: NSEvent) {
        let zoomFactor = EditZoomBehavior.scrollZoomFactor(forDelta: delta)
        let oldScale = editZoomScale
        let newScale = EditZoomBehavior.clampedScale(oldScale * zoomFactor)
        guard newScale != oldScale else { return }

        applyEditZoom(
            newScale: newScale,
            cursorFromCenter: editCursorFromCenter(event: event)
        )
    }

    /// Applies an edit zoom while preserving the source point beneath the cursor. Both scroll
    /// zoom and the Z-key 1:1 toggle use this path so their anchoring behavior stays identical.
    private func applyEditZoom(newScale: CGFloat, cursorFromCenter: CGSize) {
        if isCropEnabled, !showCropControls, !isShowingBefore {
            handleCroppedEditZoom(
                newScale: newScale,
                cursorFromCenter: cursorFromCenter
            )
            return
        }

        let containerSize = previewPaneFrame.size
        previewNavigation.applyZoom(
            scale: newScale,
            preserving: cursorFromCenter,
            containerSize: containerSize,
            imageSize: metalImageSize ?? .zero
        )
        syncViewportToMetal()
    }

    private func handleCroppedEditZoom(
        newScale: CGFloat,
        cursorFromCenter cursor: CGSize
    ) {
        let containerSize = previewPaneFrame.size
        guard containerSize.width > 0, containerSize.height > 0 else {
            previewNavigation.applyZoom(scale: newScale)
            syncViewportToMetal()
            return
        }

        previewNavigation.applyCropZoom(scale: newScale, preserving: cursor)
        constrainEditOffset(in: containerSize, imageSize: containerSize)
    }

    /// Compute cursor position relative to preview pane center (in SwiftUI coordinates).
    private func editCursorFromCenter(event: NSEvent) -> CGSize {
        guard let contentHeight = NSApp.keyWindow?.contentView?.bounds.height else {
            return .zero
        }
        let windowLoc = event.locationInWindow
        // Convert from NSView coords (Y-up) to SwiftUI coords (Y-down)
        let swiftUIX = windowLoc.x
        let swiftUIY = contentHeight - windowLoc.y
        return CGSize(
            width: swiftUIX - previewPaneFrame.midX,
            height: swiftUIY - previewPaneFrame.midY
        )
    }

    /// Key events do not reliably carry the pointer location. Match the full-screen viewer by
    /// reading the live screen-space mouse location and converting it into preview coordinates.
    private func currentEditCursorFromCenter() -> CGSize {
        guard let window = NSApp.keyWindow,
              let contentHeight = window.contentView?.bounds.height else {
            return .zero
        }
        let windowLocation = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let swiftUIY = contentHeight - windowLocation.y
        return CGSize(
            width: windowLocation.x - previewPaneFrame.midX,
            height: swiftUIY - previewPaneFrame.midY
        )
    }

    /// Center for a keyboard-created radial mask. This uses the same pane-to-viewport mapping
    /// supplied to the mask overlay, so it remains correct through fitted, zoomed, panned, and
    /// cropped previews. Crop-edit mode uses a differently framed/rotated view and keeps the old
    /// centered fallback until that tool is dismissed.
    private func maskCenterUnderCursor() -> CGPoint? {
        guard isCursorOverPreview, !showCropControls else { return nil }
        let paneSize = previewPaneFrame.size
        let cursor = currentEditCursorFromCenter()
        let panePoint = CGPoint(
            x: paneSize.width / 2 + cursor.width,
            y: paneSize.height / 2 + cursor.height
        )
        let viewport: DevelopPreviewViewport
        if isCropEnabled, !isShowingBefore {
            let imageSize = metalImageSize ?? currentImageSize ?? CGSize(width: 1, height: 1)
            let cropViewport = editCropViewport(in: paneSize, imageSize: imageSize)
            viewport = cropViewport
        } else {
            viewport = currentViewport
        }
        return layerGeometryInteraction.displayUV(
            forPanePoint: panePoint,
            paneSize: paneSize,
            viewport: viewport
        )
    }

    private func editPanGesture(in containerSize: CGSize, imageSize: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                // Never pan while an AppKit mask or watermark overlay owns the active drag
                // (e.g. resizing/moving/rotating an ellipse or gradient while zoomed in).
                guard !isDraggingMask, !isDraggingWatermark else { return }
                guard previewNavigation.updatePan(translation: value.translation) else { return }
                isEditPanGestureActive = true
                syncViewportToMetal()
            }
            .onEnded { _ in
                guard isEditPanGestureActive else { return }
                isEditPanGestureActive = false
                guard editZoomScale > 1.0 else {
                    previewNavigation.recenter()
                    syncViewportToMetal()
                    return
                }
                constrainEditOffset(in: containerSize, imageSize: imageSize)
            }
    }

    /// Dedicated pan gesture used by the hold-Space hand-tool surface. It mirrors normal
    /// preview panning, but sits above every editing overlay and provides hand cursor feedback.
    private func editHandPanGesture(in containerSize: CGSize, imageSize: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard previewNavigation.updatePan(translation: value.translation) else { return }
                NSCursor.closedHand.set()
                syncViewportToMetal()
            }
            .onEnded { _ in
                guard editZoomScale > 1.0 else {
                    previewNavigation.recenter()
                    syncViewportToMetal()
                    NSCursor.openHand.set()
                    return
                }
                constrainEditOffset(in: containerSize, imageSize: imageSize)
                if isSpaceHandToolActive {
                    NSCursor.openHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
    }

    private func constrainEditOffset(in containerSize: CGSize, imageSize: CGSize) {
        let maximumOffset: CGSize
        if isCropEnabled, !showCropControls, !isShowingBefore {
            let imgSize = currentImageSize ?? metalImageSize ?? imageSize
            maximumOffset = previewNavigation.cropMaximumOffset(
                containerSize: containerSize,
                imageSize: imgSize,
                crop: displayCrop,
                angleDegrees: displayCropAngle,
                handlePadding: EditCropPreviewFraming.handlePadding(isCropToolActive: false)
            )
        } else {
            let imgSize = metalImageSize ?? imageSize
            maximumOffset = previewNavigation.maximumOffset(
                containerSize: containerSize,
                imageSize: imgSize
            )
        }
        previewNavigation.constrainOffset(maximum: maximumOffset)
        syncViewportToMetal()
    }

    private func toggleEditZoom() {
        let containerSize = previewPaneFrame.size
        guard containerSize.width > 0, containerSize.height > 0 else { return }

        let zoom100 = calculateEditZoomTo100(in: containerSize)
        let isAt100 = abs(editZoomScale - zoom100) < 0.01

        if isAt100 || editZoomScale > 1.0 {
            // Return to fit
            resetEditZoom()
        } else {
            // Zoom to 100% (clamped to max), preserving the point beneath the cursor.
            applyEditZoom(
                newScale: min(zoom100, EditZoomBehavior.maximumScale),
                cursorFromCenter: isCursorOverPreview ? currentEditCursorFromCenter() : .zero
            )
        }
    }

    private func calculateEditZoomTo100(in containerSize: CGSize) -> CGFloat {
        let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
        // 100% means one *native* image pixel per screen pixel. The source texture is
        // screen-resolution (RAW and non-RAW) until a zoom upgrade, so it can't be the basis;
        // it remains the fallback when the file's dimensions can't be read.
        let displayPixelSize = nativeDisplayPixelSize()
            ?? metalPipeline?.sourceTextureSize
            ?? currentImageSize
            ?? CGSize(width: 1, height: 1)
        return EditZoomBehavior.actualPixelsScale(
            containerSize: containerSize,
            displayPixelSize: displayPixelSize,
            backingScale: backingScale
        )
    }

    /// Native pixel dimensions of the selected file in its displayed (in-memory, sidecar-first)
    /// orientation. The header read is cached per URL.
    private func nativeDisplayPixelSize() -> CGSize? {
        guard let url = selectedImageURL else { return nil }
        let native: CGSize?
        if let cached = nativePixelSizeCache, cached.url == url {
            native = cached.size
        } else {
            native = FullScreenImageCache.nativePixelSize(of: url)
            nativePixelSizeCache = (url, native)
        }
        return native.map {
            EditZoomBehavior.displayPixelSize(nativePixelSize: $0, orientation: selectedImageOrientation)
        }
    }

    // MARK: - Key Event Handling

    /// Key-up may belong to Settings or arrive while another app is active. Restore
    /// the editable preview without interpreting or consuming that other window's input.
    private func releaseHeldDevelopInput() {
        let needsLayerRender = transientPreview.isMutingGlobal || transientPreview.isMutingSelectedMask
        workspaceInput.releaseTransientInput()
        previewNavigation.finishInteraction()
        transientPreview.releaseAll()
        if needsLayerRender { renderPreview() }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        // Recovery and save panels own their key events. The workspace's application-wide
        // monitor must not turn typing or Escape in a sheet into another Develop mutation.
        guard developOwnsInput(in: event.window) else {
            releaseHeldDevelopInput()
            return event
        }
        let chord = KeyboardShortcutChord(event: event) ?? KeyboardShortcutChord(
            key: event.charactersIgnoringModifiers ?? "", modifiers: KeyboardShortcutModifiers(event.modifierFlags))
        let chars = chord.key
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isKeyDown = event.type == .keyDown
        let isKeyUp = event.type == .keyUp

        let inputState = keyboardTextInputState(in: event.window)

        // X — swap the brush between Add and Erase (Photoshop swaps FG/BG on X) while in a
        // brush or AI-brush context. Checked BEFORE culling shortcuts because the default profile
        // binds bare `x` to Reject/Trash (`labelTrash`).
        if isKeyDown, chars == "x", modifiers.isDisjoint(with: [.command, .option, .control]),
           !inputState.textEditorOwnsInput, !inputState.imeHasMarkedText,
           !isDevelopComparisonActive,
           canEditSingleImage, isBrushPainting || selectedMaskIsBrush || selectedMaskIsAI {
            if !event.isARepeat {
                maskInteraction.brushErase.toggle()
            }
            return nil
        }

        // [ / ] — adjust brush size; Shift+[ / Shift+] — adjust brush hardness.
        if isKeyDown, (chars == "[" || chars == "]" || chars == "{" || chars == "}"),
           modifiers.isDisjoint(with: [.command, .option, .control]),
           !inputState.textEditorOwnsInput, !inputState.imeHasMarkedText,
           !isDevelopComparisonActive,
           canEditSingleImage, isBrushPainting || selectedMaskIsBrush || selectedMaskIsAI {
            let increase = (chars == "]" || chars == "}")
            if modifiers.contains(.shift) || chars == "{" || chars == "}" {
                maskInteraction.stepBrushHardness(harder: increase)
            } else {
                maskInteraction.stepBrushRadius(larger: increase)
            }
            return nil
        }

        let profile = KeyboardShortcutProfileRegistry.shared.selectedProfile
        if let command = profile.command(for: chord) {
            if command.isCulling, isKeyDown {
                guard !inputState.textEditorOwnsInput, !inputState.imeHasMarkedText else { return event }
                // Consume repeats before D/M/tool handlers can interpret a held culling key.
                guard !event.isARepeat else { return nil }
                if !browserViewModel.selectedImageIDs.isEmpty, let action = command.action {
                    switch action {
                    case let .rating(value):
                        if let rating = StarRating(rawValue: value) { browserViewModel.setRating(rating) }
                    case let .colorLabel(index):
                        if let label = ColorLabel.fromShortcutIndex(index) { browserViewModel.setLabel(label) }
                    }
                }
                return nil
            }
            if !command.isCulling, isKeyDown, !command.hasDevelopContextOverride(for: chord) {
                // Remapped app commands must reach their native menu item before any
                // contextual Develop hold, paste, zoom, or crop handler can consume them.
                return event.isARepeat ? nil : event
            }
        }

        // Preserve the historical Forward Delete layer-removal alias only when it
        // has no explicit binding. An explicit assignment (even a disabled conflict)
        // always takes precedence over this compatibility fallback.
        if isKeyDown, profile.hasDevelopForwardDeleteFallback(for: chord) {
            guard !inputState.textEditorOwnsInput, !inputState.imeHasMarkedText else { return event }
            if !event.isARepeat, canMutateSingleImageDevelop { removeOrResetSelectedEditLayer() }
            return nil
        }

        // Escape
        if event.keyCode == 53, isKeyDown {
            guard !isTextFieldActive() else { return event }
            if isSelectingAIMask {
                cancelAIMaskSelection()
                return nil
            }
            // Esc cancels the active tool first (Camera Raw/Lightroom); only an idle workspace exits.
            if showCropControls {
                cancelCropControls()
                return nil
            }
            if whiteBalanceSession.isPickerActive {
                whiteBalanceSession.deactivatePicker()
                return nil
            }
            if isBrushPainting {
                maskInteraction.stopBrushPainting()
                syncMaskOverlayTarget()
                return nil
            }
            if isDevelopComparisonActive {
                closeDevelopComparison()
                return nil
            }
            requestEditWorkspaceExit()
            return nil
        }

        // Hold Space to temporarily override every image-interaction tool with a hand tool.
        // Keep text entry and the dedicated crop editor untouched; normal Develop zoom/pan
        // includes brush, ellipse, watermark, and white-balance overlays.
        if event.keyCode == 49 {
            if isKeyUp {
                guard isSpaceHandToolActive else { return event }
                isSpaceHandToolActive = false
                NSCursor.arrow.set()
                return nil
            }
            guard isKeyDown, !isTextFieldActive(), !showCropControls, !isDevelopComparisonActive else { return event }
            isSpaceHandToolActive = true
            if isCursorOverPreview { NSCursor.openHand.set() }
            return nil
        }

        // M key — hold to show before, release to hide
        if chars == "m", isKeyUp || modifiers.isDisjoint(with: [.command, .option, .control]) {
            if isKeyUp {
                guard transientPreview.isShowingBefore else { return event }
                transientPreview.endBeforeComparison()
                return nil
            }
            guard !isTextFieldActive(), canEditSingleImage else { return event }
            transientPreview.beginBeforeComparison()
            return nil
        }

        // Release whichever D comparison began even if Command was released before D. The
        // coordinator retains the active mode, so key-up does not depend on modifier ordering.
        if chars == "d", isKeyUp {
            if transientPreview.endLayerMute() {
                renderPreview()
                return nil
            }
            if isMutingDevelop {
                transientPreview.endDevelopMute()
                return nil
            }
            return event
        }

        // Cmd+D — hold to mute only the current layer (global or selected mask)
        if chord == KeyboardShortcutChord(key: "d", modifiers: .command) {
            guard !isTextFieldActive(), canEditSingleImage else { return nil }
            if let idx = selectedMaskIndex {
                // Mute selected mask
                guard let masks = metadataViewModel.editingMetadata.cameraRaw?.localAdjustments,
                      idx < masks.count, masks[idx].enabled else { return nil }
                if transientPreview.beginLayerMute(maskIndex: idx) {
                    renderPreview()
                }
            } else {
                // Mute global adjustments — send masks-only settings to pipeline
                if transientPreview.beginLayerMute(maskIndex: nil) {
                    renderPreview()
                }
            }
            return nil
        }

        // D key — hold to disable develop adjustments (keep crop visible)
        if chars == "d" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard !isTextFieldActive(), canEditSingleImage else { return event }
            transientPreview.beginDevelopMute()
            return nil
        }

        // All remaining handlers are key-down only
        guard isKeyDown else { return event }

        guard !isTextFieldActive() else { return event }

        // Arrow keys
        if event.keyCode == 123 { // left arrow
            if isDevelopComparisonActive { return event }
            requestAdjacentDevelopImage(forward: false)
            return nil
        }
        if event.keyCode == 124 { // right arrow
            if isDevelopComparisonActive { return event }
            requestAdjacentDevelopImage(forward: true)
            return nil
        }

        // Cmd+C — copy develop settings
        if chord == KeyboardShortcutChord(key: "c", modifiers: .command) {
            guard canEditSingleImage else { return event }
            // Like paste: a still-loading buffer is a placeholder, not this photo's settings.
            guard isSelectedImageMetadataReady else { return nil }
            // An unedited photo has nothing to copy; keep the previous clipboard, like the
            // filmstrip's Copy Settings, instead of silently emptying it.
            guard let settings = metadataViewModel.editingMetadata.cameraRaw else {
                showCopyPasteFeedback(String(localized: "No develop settings"))
                return nil
            }
            browserViewModel.copiedCameraRawSettings = settings
            showCopyPasteFeedback(String(localized: "Copied"))
            return nil
        }

        // C — toggle crop controls
        if chars == "c" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard canEditSingleImage, !isDevelopComparisonActive else { return event }
            guard isSelectedImageMetadataReady else { return nil }
            toggleCropControls()
            return nil
        }

        // J — add a new ellipse (radial) mask. Bare-letter tool shortcut, matching the
        // Photoshop-style convention (the brush mask tool is bare "B", below);
        // Cmd+J still works too (menu item).
        if chars == "j" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard canEditSingleImage, !isDevelopComparisonActive else { return event }
            // Crop mode owns the image; finish or cancel it before using another tool.
            guard isSelectedImageMetadataReady, !showCropControls else { return nil }
            addNewMask(center: maskCenterUnderCursor())
            return nil
        }

        // G — add a new linear gradient mask.
        if chars == "g" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard canEditSingleImage, !isDevelopComparisonActive else { return event }
            guard isSelectedImageMetadataReady, !showCropControls else { return nil }
            addNewLinearGradientMask()
            return nil
        }

        // O / Shift+O — toggle or cycle persistent mask overlay (Auto / Red Tint / B&W Matte).
        if chars == "o" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard canEditSingleImage, !isDevelopComparisonActive, selectedMaskID != nil else { return event }
            if modifiers.contains(.shift) {
                maskInteraction.cycleOverlayDisplayMode()
            } else {
                maskInteraction.toggleOverlayDisplayMode()
            }
            syncMaskOverlayTarget()
            return nil
        }

        // B — toggle the freeform brush paint tool (Photoshop convention). Turning it on
        // deselects the WB eyedropper so the two drag-driven tools don't fight over the mouse.
        if chars == "b" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard canEditSingleImage, !isDevelopComparisonActive else { return event }
            guard !showCropControls else { return nil }
            maskInteraction.toggleBrushPainting()
            if isBrushPainting { whiteBalanceSession.deactivatePicker() }
            syncMaskOverlayTarget()
            return nil
        }

        // Cmd+V / Cmd+Shift+V — paste develop settings
        if chord == KeyboardShortcutChord(key: "v", modifiers: .command)
            || chord == KeyboardShortcutChord(key: "v", modifiers: [.command, .shift]) {
            guard let (copied, selectedURLs) = Self.developPaste(from: browserViewModel) else { return event }
            let withCrop = modifiers.contains(.shift)

            if selectedURLs.count == 1 {
                // The selected photo's saved settings must be loaded before they are merged.
                performWhenSelectedImageReady(String(localized: "Paste")) {
                    pasteCameraRawSettings(copied, includeCrop: withCrop,
                                           feedback: withCrop ? String(localized: "Pasted (with crop)") : String(localized: "Pasted"))
                }
            } else {
                // Feedback with the real counts comes from the write's completion.
                pasteToMultipleImages(copied, urls: selectedURLs, includeCrop: withCrop)
            }
            return nil
        }

        // Option+V — paste develop settings including crop (crop is opt-in,
        // matching Adobe's copy-dialog default of leaving crop unchecked).
        // Exclude Cmd+Option+V, which is reserved for Paste IPTC Metadata.
        if chord == KeyboardShortcutChord(key: "v", modifiers: .option) {
            // Keep in step with takesDevelopGesture, which lets ⌥V's menu alternate run
            // whenever this passes the key on.
            guard let (copied, selectedURLs) = Self.developPaste(from: browserViewModel) else { return event }

            if selectedURLs.count == 1 {
                performWhenSelectedImageReady(String(localized: "Paste")) {
                    pasteCameraRawSettings(copied, includeCrop: true, feedback: String(localized: "Pasted (with crop)"))
                }
            } else {
                pasteToMultipleImages(copied, urls: selectedURLs, includeCrop: true)
            }
            return nil
        }

        // Cmd+Z / Cmd+Shift+Z — undo/redo
        if chord == KeyboardShortcutChord(key: "z", modifiers: .command)
            || chord == KeyboardShortcutChord(key: "z", modifiers: [.command, .shift]) {
            // History belongs to the loaded photo or active multi-selection; a restoration
            // into a still-loading buffer would be overwritten by the load.
            guard isSelectedImageMetadataReady || isMultiImageDevelopEdit else { return nil }
            if modifiers.contains(.shift) {
                persistenceSession.redo()
            } else {
                persistenceSession.undo()
            }
            return nil
        }

        // Z key — toggle zoom fit / 100%
        if chars == "z" && modifiers.isDisjoint(with: [.command, .option, .control]) {
            guard !showCropControls, !isDevelopComparisonActive else { return event }
            toggleEditZoom()
            return nil
        }

        return event
    }
}

private struct EditWorkspaceExportFailureAlertModifier: ViewModifier {
    let exportSession: DevelopExportSessionCoordinator

    func body(content: Content) -> some View {
        content.alert("Export Failed", isPresented: Binding(
            get: { exportSession.errorMessage != nil },
            set: { if !$0 { exportSession.dismissError() } }
        )) {
            Button("OK", role: .cancel) { exportSession.dismissError() }
        } message: {
            Text(exportSession.errorMessage ?? String(localized: "The export could not be completed."))
        }
    }
}

private struct DevelopPrimaryPersistenceFailureAlertModifier: ViewModifier {
    @Bindable var persistenceSession: DevelopPersistenceSessionCoordinator

    func body(content: Content) -> some View {
        content.alert("Save Develop Edits Failed", isPresented: Binding(
            get: { persistenceSession.primaryPersistenceErrorMessage != nil },
            set: { if !$0 { persistenceSession.dismissPrimaryPersistenceResult() } }
        )) {
            Button("OK") {
                persistenceSession.dismissPrimaryPersistenceResult()
            }
        } message: {
            Text(persistenceSession.primaryPersistenceErrorMessage ?? String(localized: "The Develop edits could not be saved."))
        }
    }
}

private struct DevelopBatchPersistenceFailureAlertModifier: ViewModifier {
    @Bindable var persistenceSession: DevelopPersistenceSessionCoordinator

    func body(content: Content) -> some View {
        content.alert("Paste Develop Settings Failed", isPresented: Binding(
            get: { persistenceSession.batchPersistenceErrorMessage != nil },
            set: { if !$0 { persistenceSession.dismissBatchPersistenceResult() } }
        )) {
            Button("OK") {
                persistenceSession.dismissBatchPersistenceResult()
            }
        } message: {
            Text(persistenceSession.batchPersistenceErrorMessage ?? String(localized: "The settings could not be written."))
        }
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

/// Lightweight hidden view that observes format settings and HDR state,
/// updating the scope's display gamut. Extracted to avoid SwiftUI type-check
/// timeouts in EditWorkspaceView's large body.
private struct DisplayGamutObserver: View {
    let scopeViewModel: ScopeViewModel
    let settingsViewModel: SettingsViewModel
    let isHDR: Bool

    var body: some View {
        let gamut = isHDR ? settingsViewModel.exportColorGamutHDR : settingsViewModel.exportColorGamutSDR
        Color.clear
            .onChange(of: gamut) { _, newValue in
                scopeViewModel.displayGamut = newValue
            }
            .onChange(of: isHDR) { _, _ in
                scopeViewModel.displayGamut = isHDR
                    ? settingsViewModel.exportColorGamutHDR
                    : settingsViewModel.exportColorGamutSDR
            }
            .onAppear {
                scopeViewModel.displayGamut = gamut
            }
    }
}

/// Transparent gesture catcher for the white-balance eyedropper. A tap samples a small
/// spot; a drag sweeps a marquee whose area is averaged. Reports the chosen rectangle in
/// its own (preview-pane) coordinate space; the workspace maps that to source pixels.
private struct WhiteBalancePickOverlay: View {
    @Environment(\.suppressesEditCursorOverlays) private var suppressesCursorOverlays
    @Binding var marquee: CGRect?
    /// Synchronous averaged-colour probe (linear) for the rect — drives the debug readout.
    let probe: (CGRect) -> SIMD3<Float>?
    let onPick: (CGRect) -> Void
    @State private var start: CGPoint?
    @State private var cursor: CGPoint?
    @State private var readout: SIMD3<Float>?

    /// Below this drag distance (points) a gesture counts as a spot tap.
    private static let tapThreshold: CGFloat = 4
    /// Spot-tap sample box (points) centred on the tap.
    private static let spotSize: CGFloat = 9

    private func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func spotRect(at p: CGPoint) -> CGRect {
        CGRect(x: p.x - Self.spotSize / 2, y: p.y - Self.spotSize / 2,
               width: Self.spotSize, height: Self.spotSize)
    }

    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.001))   // effectively invisible, still hit-testable
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if start == nil { start = value.startLocation }
                        let r = rect(from: start ?? value.startLocation, to: value.location)
                        marquee = r
                        cursor = value.location
                        let big = r.width > Self.spotSize || r.height > Self.spotSize
                        readout = probe(big ? r : spotRect(at: value.location))
                    }
                    .onEnded { value in
                        let s = start ?? value.startLocation
                        let distance = hypot(value.location.x - s.x, value.location.y - s.y)
                        onPick(distance > Self.tapThreshold ? rect(from: s, to: value.location)
                                                            : spotRect(at: value.location))
                        marquee = nil
                        start = nil
                    }
            )
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let p):
                    if marquee == nil {
                        cursor = p
                        readout = probe(spotRect(at: p))
                    }
                case .ended:
                    if marquee == nil { cursor = nil; readout = nil }
                }
            }
            .overlay {
                if let m = marquee {
                    Rectangle()
                        .strokeBorder(Color.white, lineWidth: 1)
                        .background(Color.white.opacity(0.08))
                        .frame(width: m.width, height: m.height)
                        .position(x: m.midX, y: m.midY)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if !suppressesCursorOverlays, let cursor, let readout {
                    WhiteBalanceReadout(color: readout)
                        .allowsHitTesting(false)
                        .alignmentGuide(.leading) { _ in -(cursor.x + 16) }
                        .alignmentGuide(.top) { _ in -(cursor.y + 16) }
                }
            }
            // Crosshair cursor on top: a cursorUpdate tracking area re-asserts the cursor on
            // every mouse-move, so the Metal view's own tracking area can't reset it to the
            // arrow (a one-shot NSCursor.push does get overridden).
            .overlay {
                if !suppressesCursorOverlays {
                    CrosshairCursorView().allowsHitTesting(false)
                }
            }
            .onChange(of: suppressesCursorOverlays) { _, isSuppressed in
                if isSuppressed {
                    cursor = nil
                    readout = nil
                }
            }
    }
}

/// Transparent surface for AI click and drag-box selection. The shared cursor view
/// wins cursor arbitration against the underlying Metal/AppKit preview.
private struct AIMaskPickOverlay: View {
    let isEnabled: Bool
    /// Pointer down or moved while down: passes start and current pane points.
    let onDrag: (CGPoint, CGPoint) -> Void
    /// Pointer released: passes start and release pane points.
    let onPick: (CGPoint, CGPoint) -> Void

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        onDrag(value.startLocation, value.location)
                    }
                    .onEnded { value in
                        guard isEnabled else { return }
                        onPick(value.startLocation, value.location)
                    }
            )
            .overlay {
                CrosshairCursorView().allowsHitTesting(false)
            }
    }
}

/// Debug HUD beside the eyedropper: the averaged linear-RGB sample fed to the solver, plus
/// its R/G and B/G ratios (which reveal a colour cast at a glance) and a colour swatch.
private struct WhiteBalanceReadout: View {
    let color: SIMD3<Float>

    private func clamp(_ v: Float) -> Double { Double(min(max(v, 0), 1)) }

    var body: some View {
        let g = max(color.y, 1e-6)
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(.sRGBLinear, red: clamp(color.x), green: clamp(color.y), blue: clamp(color.z)))
                .frame(width: 20, height: 20)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(.white.opacity(0.5), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: "lin %.3f %.3f %.3f", color.x, color.y, color.z))
                Text(String(format: "R/G %.2f   B/G %.2f", color.x / g, color.z / g))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .font(.system(size: 10, weight: .medium).monospaced())
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
        .foregroundStyle(.white)
        .fixedSize()
    }
}

/// Forces the crosshair cursor across its bounds via a `cursorUpdate` tracking area —
/// robust against sibling AppKit views that manage their own cursor.
private struct CrosshairCursorView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { TrackingView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        NSCursor.arrow.set()
    }

    private final class TrackingView: NSView {
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.activeInActiveApp, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
                owner: self, userInfo: nil
            )
            addTrackingArea(area)
            self.area = area
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                NSCursor.arrow.set()
            }
        }

        override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
        override func mouseEntered(with event: NSEvent) { NSCursor.crosshair.set() }
        override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
    }
}


@MainActor
final class DevelopKeyboardWindowReference {
    weak var window: NSWindow?

    func ownsKeyEvent(in candidate: NSWindow?) -> Bool {
        guard let window else { return false }
        return candidate === window && window.isKeyWindow
    }

    /// `ownsKeyEvent`, and no modal panel or sheet is in front of the window.
    func admitsInput(in candidate: NSWindow?) -> Bool {
        ownsKeyEvent(in: candidate) && NSApp.modalWindow == nil
            && candidate?.attachedSheet == nil && candidate?.sheetParent == nil
    }
}

private struct DevelopKeyboardWindowReader: NSViewRepresentable {
    let reference: DevelopKeyboardWindowReference

    func makeNSView(context: Context) -> WindowReaderView {
        let view = WindowReaderView()
        view.reference = reference
        return view
    }

    func updateNSView(_ view: WindowReaderView, context: Context) {
        view.reference = reference
        reference.window = view.window
    }

    final class WindowReaderView: NSView {
        var reference: DevelopKeyboardWindowReference?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
        }
    }
}
