import AppKit
import AVFoundation
import SwiftUI

/// Formats playback timestamps for the full-screen video transport bar.
nonisolated enum FullScreenVideoTimeFormatter {
    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// Owns AVFoundation playback state for full-screen video viewing.
/// Keeps AVPlayer lifecycle, periodic playhead updates, scrubbing, and end-of-clip
/// handling isolated from the still-image decode pipeline.
@MainActor
@Observable
final class FullScreenVideoPlaybackController {
    /// Lazily instantiated so viewing still photos never pays AVPlayer creation or teardown cost.
    @ObservationIgnored nonisolated(unsafe) private var _player: AVPlayer?
    var player: AVPlayer {
        if let _player { return _player }
        let created = AVPlayer()
        _player = created
        return created
    }

    private(set) var loadedURL: URL?
    private(set) var isLoading = false
    private(set) var isPlaying = false
    private(set) var isMuted = false
    private(set) var duration: Double = 0
    var position: Double = 0
    private(set) var loadErrorMessage: String?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var timeObserverToken: Any?
    @ObservationIgnored nonisolated(unsafe) private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var isScrubbing = false

    func load(url: URL) {
        if loadedURL == url, (isLoading || duration > 0 || loadErrorMessage != nil) {
            return
        }
        stop()

        loadedURL = url
        isLoading = true
        loadErrorMessage = nil

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let asset = AVURLAsset(url: url)
                let isPlayable = try await asset.load(.isPlayable)
                let loadedDuration = try await asset.load(.duration)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                guard !Task.isCancelled, self.loadedURL == url else { return }
                guard isPlayable,
                      loadedDuration.seconds.isFinite,
                      loadedDuration.seconds > 0,
                      !videoTracks.isEmpty else {
                    self.isLoading = false
                    self.loadErrorMessage = String(localized: "This video format isn't supported for built-in playback yet.")
                    return
                }

                let item = AVPlayerItem(asset: asset)
                self.installObservers(for: item)
                self.duration = loadedDuration.seconds
                self.position = 0
                self.player.isMuted = self.isMuted
                self.player.replaceCurrentItem(with: item)
                self.isLoading = false
                self.player.play()
                self.isPlaying = true
            } catch {
                guard !Task.isCancelled, self.loadedURL == url else { return }
                self.isLoading = false
                self.loadErrorMessage = String(localized: "This video format isn't supported for built-in playback yet.")
            }
        }
    }

    func togglePlayPause() {
        guard duration > 0, loadErrorMessage == nil else { return }
        if player.rate > 0 {
            player.pause()
            isPlaying = false
        } else {
            if position >= max(0, duration - 0.05) {
                position = 0
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
            isPlaying = true
        }
    }

    func toggleMute() {
        isMuted.toggle()
        _player?.isMuted = isMuted
    }

    func stepFrame(_ count: Int) {
        guard duration > 0, loadErrorMessage == nil else { return }
        player.pause()
        isPlaying = false
        player.currentItem?.step(byCount: count)
        let seconds = player.currentTime().seconds
        if seconds.isFinite {
            position = min(max(seconds, 0), duration)
        }
    }

    func seek(by deltaSeconds: Double) {
        guard duration > 0, loadErrorMessage == nil else { return }
        let target = min(max(position + deltaSeconds, 0), duration)
        position = target
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 60_000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func scrub(to seconds: Double, ended: Bool) {
        guard duration > 0, loadErrorMessage == nil else { return }
        isScrubbing = true
        player.pause()
        isPlaying = false
        let clamped = min(max(seconds, 0), duration)
        position = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 60_000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] _ in
            if ended {
                Task { @MainActor [weak self] in
                    self?.isScrubbing = false
                }
            }
        }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        removeObservers()
        if let player = _player {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        loadedURL = nil
        isLoading = false
        isPlaying = false
        duration = 0
        position = 0
        isScrubbing = false
        loadErrorMessage = nil
    }

    private func installObservers(for item: AVPlayerItem) {
        removeObservers()
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPlaying = self.player.rate > 0
                let seconds = time.seconds
                if !self.isScrubbing, seconds.isFinite, self.duration > 0 {
                    self.position = min(max(seconds, 0), self.duration)
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPlaying = false
                self.position = self.duration
            }
        }
    }

    private func removeObservers() {
        if let token = timeObserverToken {
            _player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
    }

    deinit {
        loadTask?.cancel()
        if let token = timeObserverToken {
            _player?.removeTimeObserver(token)
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Floating playback transport bar shown at the bottom-center of Full Screen when viewing a video.
struct FullScreenVideoTransportBar: View {
    @Bindable var controller: FullScreenVideoPlaybackController
    let filename: String

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(controller.isPlaying ? "Pause (K)" : "Play (K)")
                .accessibilityLabel(controller.isPlaying ? "Pause video" : "Play video")

                Button {
                    controller.stepFrame(-1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Previous frame (,)")
                .accessibilityLabel("Previous frame")

                Button {
                    controller.stepFrame(1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Next frame (.)")
                .accessibilityLabel("Next frame")

                Text(FullScreenVideoTimeFormatter.format(controller.position))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 38, alignment: .trailing)

                VideoStillTimeline(
                    position: $controller.position,
                    duration: controller.duration,
                    markers: []
                ) { seconds, ended in
                    controller.scrub(to: seconds, ended: ended)
                }
                .frame(width: 260)

                Text(FullScreenVideoTimeFormatter.format(controller.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(minWidth: 38, alignment: .leading)

                Button {
                    controller.toggleMute()
                } label: {
                    Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(controller.isMuted ? "Unmute (M)" : "Mute (M)")
                .accessibilityLabel(controller.isMuted ? "Unmute video" : "Mute video")
            }
            .disabled(controller.duration <= 0)

            Text(filename)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
    }
}
