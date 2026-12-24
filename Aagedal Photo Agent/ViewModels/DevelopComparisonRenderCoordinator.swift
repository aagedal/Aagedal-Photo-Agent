import Foundation
import Observation

/// Owns the transient render lifecycle for Compare launched from the Develop workspace.
///
/// Opening a comparison defines a new request boundary. Replacing the target, retrying, closing
/// Compare, or ending the workspace cancels the current task and advances a token. The token gate
/// prevents a renderer that ignores cooperative cancellation from publishing stale pixels or an
/// obsolete error. Rendering itself is injected as an async closure so this lifecycle remains
/// deterministic in tests and independent of the concrete decode pipeline.
@MainActor
@Observable
final class DevelopComparisonRenderCoordinator {
    struct VersionRenderResult: @unchecked Sendable {
        let live: ComparisonRenderedSource
        let target: ComparisonRenderedSource
    }

    struct SelectionSnapshot: Equatable {
        let ids: Set<URL>
        let active: URL?
    }

    var initialLeftImage: ImageFile?
    var imageTarget: ImageFile?
    var navigationImageURLs: [URL]?
    var restoreSelectionOnClose: SelectionSnapshot?
    var versionTarget: DevelopVersionComparisonTarget?
    private(set) var liveSource: ComparisonRenderedSource?
    private(set) var cachedRevisionsByURL: [URL: SourceImageRevision] = [:]
    private(set) var versionTargetSource: ComparisonRenderedSource?
    private(set) var errorMessage: String?
    private(set) var isRendering = false

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private let renderDelay: Duration
    /// Coalesced latest-wins interactive render loop so continuous slider drags render at
    /// display cadence instead of starving behind repeated debounce cancellations.
    @ObservationIgnored private var interactiveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingInteractiveOperation: (@MainActor () async throws -> ComparisonRenderedSource)?
    @ObservationIgnored private var interactiveToken = UUID()
    @ObservationIgnored private var sessionToken = UUID()

    init(renderDelay: Duration = .milliseconds(120)) {
        self.renderDelay = renderDelay
    }

    var isActive: Bool {
        imageTarget != nil || versionTarget != nil
    }

    func openImageComparison(
        left: ImageFile? = nil,
        target: ImageFile,
        navigationImageURLs: [URL]? = nil,
        restoreSelectionOnClose: SelectionSnapshot? = nil
    ) {
        sessionToken = UUID()
        invalidateRender()
        initialLeftImage = left
        imageTarget = target
        self.navigationImageURLs = navigationImageURLs
        self.restoreSelectionOnClose = restoreSelectionOnClose
        versionTarget = nil
        clearOutput()
    }

    func openVersionComparison(target: DevelopVersionComparisonTarget) {
        sessionToken = UUID()
        invalidateRender()
        initialLeftImage = nil
        imageTarget = nil
        navigationImageURLs = nil
        restoreSelectionOnClose = nil
        versionTarget = target
        clearOutput()
    }

    func close() {
        sessionToken = UUID()
        invalidateRender()
        initialLeftImage = nil
        imageTarget = nil
        navigationImageURLs = nil
        restoreSelectionOnClose = nil
        versionTarget = nil
        clearOutput()
    }

    /// Stops the current decode without clearing the presented comparison. A later result is still
    /// rejected even if the injected renderer ignores cancellation.
    func cancelRender() {
        invalidateRender()
    }

    func renderImage(
        immediate: Bool = false,
        _ operation: @escaping @MainActor () async throws -> ComparisonRenderedSource
    ) {
        guard let targetURL = imageTarget?.url, versionTarget == nil else { return }
        let currentRequestID = beginRender()
        let delay = immediate ? .zero : renderDelay
        renderTask = Task { [weak self] in
            do {
                guard let self else { return }
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
                let result = try await operation()
                try Task.checkCancellation()
                guard requestID == currentRequestID,
                      imageTarget?.url == targetURL,
                      versionTarget == nil else { return }
                liveSource = result
                cachedRevisionsByURL[result.source.revision.canonicalURL] = result.source.revision
                finishRender(requestID: currentRequestID)
            } catch is CancellationError {
                self?.finishRender(requestID: currentRequestID)
            } catch {
                guard let self, requestID == currentRequestID,
                      imageTarget?.url == targetURL,
                      versionTarget == nil else { return }
                errorMessage = error.localizedDescription
                finishRender(requestID: currentRequestID)
            }
        }
    }

    /// Runs an interactive drag update with zero debounce delay and 1-slot latest-wins
    /// coalescing: if a frame is already in flight, only the newest closure is retained and
    /// dispatched as soon as the current frame lands.
    func renderImageInteractive(
        _ operation: @escaping @MainActor () async throws -> ComparisonRenderedSource
    ) {
        guard let targetURL = imageTarget?.url, versionTarget == nil else { return }
        // Cancel any pending debounced render so it doesn't overwrite newer drag frames.
        renderTask?.cancel()
        renderTask = nil
        pendingInteractiveOperation = operation
        guard interactiveTask == nil else { return }

        let activeSession = sessionToken
        let activeInteractiveToken = interactiveToken
        interactiveTask = Task { [weak self] in
            while let self,
                  self.sessionToken == activeSession,
                  self.interactiveToken == activeInteractiveToken,
                  self.imageTarget?.url == targetURL,
                  self.versionTarget == nil,
                  let nextOperation = self.pendingInteractiveOperation {
                self.pendingInteractiveOperation = nil
                do {
                    let result = try await nextOperation()
                    try Task.checkCancellation()
                    guard self.sessionToken == activeSession,
                          self.interactiveToken == activeInteractiveToken,
                          self.imageTarget?.url == targetURL,
                          self.versionTarget == nil else { break }
                    self.liveSource = result
                    self.cachedRevisionsByURL[result.source.revision.canonicalURL] = result.source.revision
                } catch is CancellationError {
                    if Task.isCancelled || self.interactiveToken != activeInteractiveToken {
                        break
                    }
                } catch {
                    guard self.sessionToken == activeSession,
                          self.interactiveToken == activeInteractiveToken else { break }
                    self.errorMessage = error.localizedDescription
                }
                // Yield once so incoming UI drag events can coalesce into `pendingInteractiveOperation`.
                await Task.yield()
            }
            if let self,
               self.sessionToken == activeSession,
               self.interactiveToken == activeInteractiveToken {
                self.interactiveTask = nil
            }
        }
    }

    func renderVersion(
        target: DevelopVersionComparisonTarget,
        _ operation: @escaping @MainActor () async throws -> VersionRenderResult
    ) {
        guard versionTarget == target, imageTarget == nil else { return }
        let currentRequestID = beginRender()
        renderTask = Task { [weak self] in
            do {
                guard let self else { return }
                try await Task.sleep(for: renderDelay)
                let result = try await operation()
                try Task.checkCancellation()
                guard requestID == currentRequestID,
                      versionTarget == target,
                      imageTarget == nil else { return }
                liveSource = result.live
                versionTargetSource = result.target
                finishRender(requestID: currentRequestID)
            } catch is CancellationError {
                self?.finishRender(requestID: currentRequestID)
            } catch {
                guard let self, requestID == currentRequestID,
                      versionTarget == target,
                      imageTarget == nil else { return }
                errorMessage = error.localizedDescription
                finishRender(requestID: currentRequestID)
            }
        }
    }

    private func beginRender() -> UUID {
        invalidateRender()
        let currentRequestID = requestID
        errorMessage = nil
        isRendering = true
        return currentRequestID
    }

    private func invalidateRender() {
        renderTask?.cancel()
        renderTask = nil
        interactiveTask?.cancel()
        interactiveTask = nil
        pendingInteractiveOperation = nil
        interactiveToken = UUID()
        requestID = UUID()
        isRendering = false
    }

    private func finishRender(requestID completedRequestID: UUID) {
        guard requestID == completedRequestID else { return }
        renderTask = nil
        isRendering = false
    }

    private func clearOutput() {
        liveSource = nil
        cachedRevisionsByURL.removeAll()
        versionTargetSource = nil
        errorMessage = nil
    }
}
