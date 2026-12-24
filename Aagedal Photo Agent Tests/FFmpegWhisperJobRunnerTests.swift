import CryptoKit
import Darwin
import Foundation
import os
import Testing
@testable import Aagedal_Photo_Agent

@Suite("FFmpeg Whisper owned process jobs")
struct FFmpegWhisperJobRunnerTests {
    private enum CancellationEvent: Sendable {
        case ready(jobPath: String, pid: pid_t)
        case completed(Result<FFmpegWhisperJobResult, any Error>)
    }

    private func directory() throws -> URL {
        let root = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(root) }
        let url = URL(fileURLWithPath: String(cString: root)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func input(_ text: String, name: String, directory: URL) throws -> FFmpegWhisperJobInput {
        let bytes = Data(text.utf8)
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        return .init(url: url, byteCount: Int64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    private func request(_ script: String, directory: URL, timeout: Double = 3, language: String = "auto") throws -> FFmpegWhisperJobRequest {
        .init(executable: try input("#!/bin/sh\n" + script, name: "producer", directory: directory),
              audio: try input("wave fixture", name: "audio.wav", directory: directory),
              model: try input("model fixture", name: "model.bin", directory: directory),
              language: language, useGPU: false, timeoutSeconds: timeout)
    }

    @Test("Successful child yields canonical source-bound result and removes its private output")
    func successAndCleanup() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let witness = directory.appendingPathComponent("job-path")
        let request = try request("pwd > '\(witness.path)'\nprintf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hei!\"}' > output.json\n", directory: directory)
        let result = try await FFmpegWhisperJobRunner().run(request)
        #expect(result.request == request)
        #expect(result.transcript.editableText == "Hei!")
        let job = try String(contentsOf: witness, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!FileManager.default.fileExists(atPath: job))
        #expect(FileManager.default.fileExists(atPath: request.audio.url.path))
    }

    @Test("Verified executable and model snapshots are reused across jobs and re-verified after a change")
    func snapshotReuse() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshots = FFmpegWhisperVerifiedSnapshotCache()
        defer { snapshots.removeAll() }
        let request = try request("printf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hei!\"}' > output.json\n",
                                  directory: directory)
        let hashed = OSAllocatedUnfairLock(initialState: [String]())
        try await FFmpegWhisperHashObserver.$current.withValue({ url in
            hashed.withLock { $0.append(url.lastPathComponent) }
        }) {
            for _ in 0..<3 {
                let result = try await FFmpegWhisperJobRunner(snapshots: snapshots).run(request)
                #expect(result.transcript.editableText == "Hei!")
            }
        }
        let names = hashed.withLock { $0 }
        #expect(names.filter { $0 == "producer" }.count == 1)
        #expect(names.filter { $0 == "model.bin" }.count == 1)
        #expect(names.filter { $0 == "audio.wav" }.count == 3)

        // A same-size rewrite changes the source identity: the snapshot is discarded, the new
        // bytes are verified against the pin and refused before execution.
        try Data("MODEL fixture".utf8).write(to: request.model.url)
        await #expect(throws: FFmpegWhisperJobError.identityMismatch) {
            try await FFmpegWhisperJobRunner(snapshots: snapshots).run(request)
        }
    }

    @Test("Concurrent jobs share one verification and neither loses its snapshot")
    func concurrentJobsShareSnapshots() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("printf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hei!\"}' > output.json\n",
                                  directory: directory)
        func runConcurrently(_ snapshots: FFmpegWhisperVerifiedSnapshotCache) async throws -> [String] {
            let hashed = OSAllocatedUnfairLock(initialState: [String]())
            try await FFmpegWhisperHashObserver.$current.withValue({ url in
                hashed.withLock { $0.append(url.lastPathComponent) }
            }) {
                try await withThrowingTaskGroup(of: String.self) { group in
                    for _ in 0..<4 {
                        group.addTask {
                            try await FFmpegWhisperJobRunner(snapshots: snapshots).run(request).transcript.editableText
                        }
                    }
                    for try await text in group { #expect(text == "Hei!") }
                }
            }
            return hashed.withLock { $0 }
        }

        // Concurrent misses for the same artifact are verified once.
        let shared = FFmpegWhisperVerifiedSnapshotCache()
        defer { shared.removeAll() }
        let names = try await runConcurrently(shared)
        #expect(names.filter { $0 == "producer" }.count == 1)
        #expect(names.filter { $0 == "model.bin" }.count == 1)
        #expect(names.filter { $0 == "audio.wav" }.count == 4)

        // Capacity 1 makes the executable and model evict each other while other jobs hold
        // leases on them; no job may lose the snapshot it is cloning.
        let tight = FFmpegWhisperVerifiedSnapshotCache(capacity: 1)
        defer { tight.removeAll() }
        _ = try await runConcurrently(tight)
    }

    @Test("A failed per-job clone falls back to a verified copy of the snapshot")
    func cloneFailureFallsBackToCopy() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshots = FFmpegWhisperVerifiedSnapshotCache(cloneFile: { _, _ in
            errno = ENOTSUP
            return -1
        })
        defer { snapshots.removeAll() }
        let request = try request("printf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hei!\"}' > output.json\n",
                                  directory: directory)
        for _ in 0..<2 {
            let result = try await FFmpegWhisperJobRunner(snapshots: snapshots).run(request)
            #expect(result.transcript.editableText == "Hei!")
        }
    }

    @Test("Idle snapshots are evicted by the timer without another job")
    func idleSnapshotsAreEvicted() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshots = FFmpegWhisperVerifiedSnapshotCache(idleLifetime: .milliseconds(100))
        defer { snapshots.removeAll() }
        let request = try request("printf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hei!\"}' > output.json\n",
                                  directory: directory)
        _ = try await FFmpegWhisperJobRunner(snapshots: snapshots).run(request)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while snapshots.snapshotCount > 0, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(snapshots.snapshotCount == 0)
    }

    @Test("A valid-looking output cannot override failed process termination")
    func failedProcess() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("printf '%s' '{\"start\":0,\"end\":100,\"text\":\"Hello\"}' > output.json\nexit 7", directory: directory)
        await #expect(throws: FFmpegWhisperJobError.processFailed(.exited(status: 7))) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("A stuck direct child is killed on deadline")
    func deadline() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("while :; do :; done", directory: directory, timeout: 0.05)
        await #expect(throws: FFmpegWhisperJobError.timedOut) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("Cancellation waits for child exit and removes the owned job")
    func cancellation() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let witness = directory.appendingPathComponent("job-path")
        let request = try request("printf '%s\\n%s\\n' \"$PWD\" \"$$\" > '\(witness.path)'\nwhile :; do :; done", directory: directory)
        try await withThrowingTaskGroup(of: CancellationEvent.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                do { return .completed(.success(try await FFmpegWhisperJobRunner().run(request))) }
                catch { return .completed(.failure(error)) }
            }
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    // File existence alone can observe the shell's redirection before its
                    // write. Require the complete, newline-terminated readiness message.
                    if let text = try? String(contentsOf: witness, encoding: .utf8) {
                        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                        if lines.count == 3, !lines[0].isEmpty, lines[2].isEmpty,
                           let pid = pid_t(lines[1]), pid > 0 {
                            return .ready(jobPath: String(lines[0]), pid: pid)
                        }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            // Race readiness against actual runner completion, not an assumed launch
            // duration. The request's unchanged deadline bounds a child that never starts.
            let first = try #require(try await group.next())
            guard case let .ready(job, pid) = first else {
                if case let .completed(result) = first { _ = try result.get() }
                Issue.record("The runner completed before the child reported readiness")
                return
            }
            group.cancelAll()
            let completion = try #require(try await group.next())
            guard case let .completed(result) = completion else {
                Issue.record("Expected runner completion after cancellation")
                return
            }
            #expect(throws: CancellationError.self) { try result.get() }
            let childStatus = kill(pid, 0)
            let childError = errno
            #expect(childStatus == -1 && childError == ESRCH)
            #expect(!FileManager.default.fileExists(atPath: job))
        }
    }

    @Test("Oversized output kills the producer and removes its owned job without publication")
    func oversizedOutput() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let witness = directory.appendingPathComponent("job-path")
        // Shell builtins only: after exceeding the output budget the direct child remains alive
        // until the runner detects the file size and reaps it. No helper process can outlive cleanup.
        let size = FFmpegWhisperJSONParser.maximumOutputBytes + 1
        let request = try request("pwd > '\(witness.path)'\nprintf '%\(size)s' x > output.json\nwhile :; do :; done", directory: directory)
        await #expect(throws: FFmpegWhisperJobError.outputTooLarge) {
            try await FFmpegWhisperJobRunner().run(request)
        }
        let job = try String(contentsOf: witness, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!FileManager.default.fileExists(atPath: job))
        #expect(FileManager.default.fileExists(atPath: request.audio.url.path))
        #expect(FileManager.default.fileExists(atPath: request.model.url.path))
    }

    @Test("A successful child without canonical output fails and removes its owned job")
    func missingOutput() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let witness = directory.appendingPathComponent("job-path")
        let request = try request("pwd > '\(witness.path)'\nexit 0", directory: directory)
        await #expect(throws: FFmpegWhisperOutputError.unsafeFile) {
            try await FFmpegWhisperJobRunner().run(request)
        }
        let job = try String(contentsOf: witness, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!FileManager.default.fileExists(atPath: job))
    }

    @Test("Canonical output parsing remains mandatory after successful exit")
    func malformedOutput() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("printf '%s' 'console transcript' > output.json", directory: directory)
        await #expect(throws: FFmpegWhisperJSONError.malformedSegment(line: 1)) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("An empty successful inference reports no speech")
    func noSpeech() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request(": > output.json", directory: directory)
        await #expect(throws: FFmpegWhisperJSONError.noSpeech) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("Repeated immediate signal exits cannot publish output or strand teardown")
    func signalledChild() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("kill -KILL $$", directory: directory)
        let runner = FFmpegWhisperJobRunner()
        for _ in 0..<20 {
            await #expect(throws: FFmpegWhisperJobError.processFailed(.signalled(signal: SIGKILL))) {
                try await runner.run(request)
            }
        }
    }

    @Test("FIFO admission is nonblocking and refuses special inputs")
    func specialInput() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("exit 0", directory: directory)
        try FileManager.default.removeItem(at: request.model.url)
        #expect(mkfifo(request.model.url.path, 0o600) == 0)
        await #expect(throws: FFmpegWhisperJobError.unsafeInput) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("Exact-byte authority rejects same-size model changes before execution")
    func identityMismatch() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("exit 0", directory: directory)
        try Data("MODEL fixture".utf8).write(to: request.model.url)
        await #expect(throws: FFmpegWhisperJobError.identityMismatch) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("Symlink inputs cannot provide authorized bytes")
    func symlink() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try request("exit 0", directory: directory)
        let original = directory.appendingPathComponent("original")
        try FileManager.default.moveItem(at: request.model.url, to: original)
        try FileManager.default.createSymbolicLink(at: request.model.url, withDestinationURL: original)
        await #expect(throws: FFmpegWhisperJobError.unsafeInput) {
            try await FFmpegWhisperJobRunner().run(request)
        }
    }

    @Test("Untrusted filter text is refused and invocation admits WAV file input only")
    func argumentAuthority() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let invalid = try request("exit 0", directory: directory, language: "en:destination=elsewhere")
        await #expect(throws: FFmpegWhisperJobError.invalidRequest) {
            try await FFmpegWhisperJobRunner().run(invalid)
        }
        let valid = try request("exit 0", directory: directory)
        let args = FFmpegWhisperJobRunner.arguments(valid)
        #expect(args.contains("file"))
        #expect(args.contains("-xerror"))
        #expect(args.contains { $0.contains(":translate=false:queue=25s:") })
        #expect(!args.contains { $0.contains("vad_model=") })
        #expect(args.contains("wav"))
        #expect(!args.joined().contains(valid.audio.url.path))
        #expect(args.contains { $0.contains("max_len=0:destination=output.json:format=json") })
    }

    @Test("Optional Silero VAD model is staged, verified, and wired into FFmpeg filter arguments")
    func vadModelStagingAndVerification() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vad = try input("silero vad fixture", name: "ggml-silero.bin", directory: directory)
        let base = try request("[ -f vad.bin ] && printf '%s' '{\"start\":0,\"end\":100,\"text\":\"VAD ok\"}' > output.json\n", directory: directory)
        let withVAD = FFmpegWhisperJobRequest(
            executable: base.executable, audio: base.audio, model: base.model, vadModel: vad,
            language: "auto", useGPU: false, timeoutSeconds: 3
        )
        let args = FFmpegWhisperJobRunner.arguments(withVAD)
        #expect(args.contains {
            $0.contains(":queue=25s:vad_model=vad.bin:vad_threshold=0.35:vad_min_speech_duration=0.25:vad_min_silence_duration=0.5:max_len=0:")
        })
        #expect(!args.joined().contains(vad.url.path))
        let result = try await FFmpegWhisperJobRunner().run(withVAD)
        #expect(result.transcript.editableText == "VAD ok")

        // Tampering with the VAD model fails closed before launch.
        try Data("SILERO vad fixture".utf8).write(to: vad.url)
        await #expect(throws: FFmpegWhisperJobError.identityMismatch) {
            try await FFmpegWhisperJobRunner().run(withVAD)
        }
    }
}
