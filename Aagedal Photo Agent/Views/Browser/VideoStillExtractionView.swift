import SwiftUI
import AVKit

struct ExtractionVideo: Identifiable {
    let id = UUID()
    let url: URL
}

/// Owns the extraction sheet's `AVPlayer` and periodic time observer so view re-renders never
/// allocate throwaway players or poll at 10 Hz while paused/dismissed.
@MainActor
@Observable
private final class VideoStillPlaybackController {
    @ObservationIgnored private var _player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?
    var position = 0.0
    var duration = 0.0
    var isPlaying = false
    var scrubbing = false

    var player: AVPlayer {
        if let _player { return _player }
        let created = AVPlayer()
        _player = created
        installObservers(on: created)
        return created
    }

    isolated deinit {
        tearDown()
    }

    private func installObservers(on player: AVPlayer) {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing else { return }
                let seconds = time.seconds
                if seconds.isFinite {
                    self.position = min(max(seconds, 0), self.duration)
                }
            }
        }
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            let playing = player.rate > 0
            Task { @MainActor [weak self] in
                self?.isPlaying = playing
            }
        }
    }

    func tearDown() {
        rateObservation?.invalidate()
        rateObservation = nil
        if let timeObserver, let _player {
            _player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        _player?.pause()
        _player?.replaceCurrentItem(with: nil)
    }
}

/// A separate workspace keeps movie playback out of the photo editing pipeline.
struct VideoStillExtractionView: View {
    let url: URL
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var playback = VideoStillPlaybackController()
    @State private var frames: [CMTime] = []
    @State private var timecode: VideoTimecode?
    @State private var scrubGeneration = 0
    @State private var pendingMarkers = 0
    @State private var markerTasks: [UUID: Task<Void, Never>] = [:]
    @State private var format = "jpg"
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?
    @State private var message: String?
    @State private var loadFailed = false
    @State private var filesystem = VideoStillFilesystemService()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Extract still(s) from video").font(.title2)
            Text(url.lastPathComponent).foregroundStyle(.secondary)
            VideoStillPlayerSurface(player: playback.player).frame(minWidth: 720, minHeight: 360)
            VideoStillTimeline(
                position: $playback.position,
                duration: playback.duration,
                markers: frames
            ) { seconds, ended in
                playback.scrubbing = true
                scrubGeneration &+= 1
                let generation = scrubGeneration
                playback.player.pause()
                playback.player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    if ended {
                        Task { @MainActor in
                            if scrubGeneration == generation {
                                playback.scrubbing = false
                            }
                        }
                    }
                }
            }.disabled(playback.duration <= 0 || saving)
            HStack {
                Button(playback.isPlaying ? "Pause" : "Play", systemImage: playback.isPlaying ? "pause.fill" : "play.fill") {
                    playback.scrubbing = false
                    scrubGeneration &+= 1
                    if playback.player.rate > 0 { playback.player.pause() }
                    else { playback.player.play() }
                }.keyboardShortcut(.space, modifiers: [])
                Button("Previous frame", systemImage: "backward.end") { step(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("Next frame", systemImage: "forward.end") { step(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("Add marker", systemImage: "bookmark") { markCurrentFrame() }
                    .keyboardShortcut("m", modifiers: [])
                    .help("Press M to mark the current frame without stopping playback")
                Spacer()
                Text(timecode?.label(at: CMTime(seconds: playback.position, preferredTimescale: 60000)) ?? "--:--:--:--")
                    .monospacedDigit()
                Text("\(frames.count) marker(s)")
                if pendingMarkers > 0 { ProgressView().controlSize(.small) }
            }.disabled(playback.duration <= 0 || saving)
            Text(timecode?.hasSourceTimecode == true ? "Source timecode" : "Relative timecode (starts at 00:00:00:00)")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(Array(frames.enumerated()), id: \.offset) { index, time in
                        HStack(spacing: 4) {
                            Button(timecode?.label(at: time) ?? "--:--:--:--") { seek(time) }
                                .monospacedDigit().help("Go to this marker")
                            Button {
                                guard frames.indices.contains(index) else { return }
                                frames.remove(at: index)
                            } label: { Image(systemName: "xmark") }
                                .help("Remove this marker")
                                .accessibilityLabel("Remove this marker")
                        }

                    }
                }
            }.frame(height: 30).disabled(saving)
            if format == "jxl" {
                Text("16-bit lossless compression preserves source precision and HDR. 8-bit footage retains its original detail.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Picker("Format", selection: $format) {
                    Text("JPEG").tag("jpg")
                    Text("TIFF").tag("tiff")
                    Text("JPEG XL (16-bit lossless)").tag("jxl")
                }.frame(width: 260).disabled(saving)
                Spacer()
                if saving {
                    ProgressView().controlSize(.small)
                    // Stops after the frame in flight; stills already written are kept.
                    Button("Cancel") { saveTask?.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Close") { dismiss() }
                }
                Button("Extract marked frames…") { chooseDestination() }
                    .buttonStyle(.borderedProminent)
                    .disabled(frames.isEmpty || saving || loadFailed || pendingMarkers > 0)
            }
        }
        .padding(20)
        .task {
            do {
                let asset = AVURLAsset(url: url)
                let loadedDuration = try await asset.load(.duration)
                guard loadedDuration.seconds.isFinite, loadedDuration.seconds > 0,
                      let _ = try await asset.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                timecode = try await VideoTimecode.load(url: url)
                playback.duration = loadedDuration.seconds
                playback.player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            } catch { loadFailed = true; message = String(localized: "Cannot open this video: \(error.localizedDescription)") }
        }
        .onDisappear {
            saveTask?.cancel()
            for task in markerTasks.values { task.cancel() }
            markerTasks.removeAll()
            playback.tearDown()
        }
        .interactiveDismissDisabled(saving)
    }

    private func markCurrentFrame() {
        // Deliberately only read the transport: M must never pause or seek during playback.
        guard playback.duration > 0, !saving else { return }
        let time = playback.player.currentTime()
        guard time.seconds.isFinite, time.seconds >= 0, time.seconds < playback.duration else { return }
        pendingMarkers += 1
        let taskID = UUID()
        let videoURL = url
        markerTasks[taskID] = Task {
            defer {
                pendingMarkers -= 1
                markerTasks.removeValue(forKey: taskID)
            }
            do {
                // Resolve the actual presentation timestamp independently of the player.
                // This also keeps markers accurate for variable-frame-rate footage.
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
                generator.maximumSize = CGSize(width: 64, height: 64)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let result = try await generator.image(at: time)
                guard !Task.isCancelled else { return }
                if !frames.contains(where: { CMTimeCompare($0, result.actualTime) == 0 }) {
                    frames.append(result.actualTime)
                    frames.sort { CMTimeCompare($0, $1) < 0 }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                message = String(localized: "Cannot mark this frame: \(error.localizedDescription)")
            }
        }
    }

    private func seek(_ time: CMTime) {
        playback.scrubbing = false
        scrubGeneration &+= 1
        playback.player.pause()
        playback.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        let seconds = time.seconds
        if seconds.isFinite {
            playback.position = min(max(seconds, 0), playback.duration)
        }
    }

    private func step(_ direction: Int) {
        playback.scrubbing = false
        scrubGeneration &+= 1
        playback.player.pause()
        playback.player.currentItem?.step(byCount: direction)
        let seconds = playback.player.currentTime().seconds
        if seconds.isFinite {
            playback.position = min(max(seconds, 0), playback.duration)
        }
        // AVPlayerItem performs actual frame stepping, including variable-rate clips.
    }

    private func chooseDestination() {
        playback.player.pause()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.prompt = String(localized: "Save stills here")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        saving = true
        message = nil
        let selectedFrames = frames
        let selectedFormat = format
        guard let timecode else { saving = false; return }
        saveTask = Task {
            var saved = 0
            do {
                // Date, GPS and rights/descriptive fields travel from the clip onto each still.
                let sourceMetadata = await VideoStillSourceMetadata.read(videoURL: url)
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                // SDR output gives HDR footage a display-referred still suitable for the photo workflow.
                generator.dynamicRangePolicy = .forceSDR
                for time in selectedFrames {
                    try Task.checkCancellation()
                    let result = try await generator.image(at: time)
                    let stem = url.deletingPathExtension().lastPathComponent
                    let frameTimecode = timecode.label(at: result.actualTime)
                    let timestamp = frameTimecode.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ";", with: "-")
                    let outputURL = try await filesystem.destination(
                        directory: destination, stem: stem, timestamp: timestamp, format: selectedFormat
                    )
                    let sourceName = url.lastPathComponent
                    let description = "Still from \(sourceName) at timecode \(frameTimecode) (\(timecode.hasSourceTimecode ? "source" : "relative"))"
                    if selectedFormat == "jxl" {
                        try await VideoJXLStillExporter.export(source: url, seconds: result.actualTime.seconds,
                                                               destination: outputURL, description: description,
                                                               sourceMetadata: sourceMetadata,
                                                               filesystem: filesystem)
                    } else {
                        try await filesystem.write(image: result.image, format: selectedFormat,
                                                   destination: outputURL, description: description,
                                                   sourceMetadata: sourceMetadata,
                                                   frameOffset: result.actualTime.seconds)
                    }
                    saved += 1
                }
                frames.removeAll()
                message = saved == 1
                    ? String(localized: "Saved \(saved) still to \(destination.lastPathComponent).")
                    : String(localized: "Saved \(saved) stills to \(destination.lastPathComponent).")
            } catch let error where error is CancellationError || Task.isCancelled {
                // AVFoundation may surface cancellation as its own error type.
                frames.removeFirst(saved)
                message = String(localized: "Cancelled. Saved \(saved) of \(selectedFrames.count) still(s).")
            } catch {
                frames.removeFirst(saved)
                message = String(localized: "Saved \(saved) of \(selectedFrames.count) still(s). \(error.localizedDescription)")
            }
            if saved > 0 { onSaved() }
            saving = false
            saveTask = nil
        }
    }
}
