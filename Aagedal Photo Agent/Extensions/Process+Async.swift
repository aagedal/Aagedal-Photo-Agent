import Darwin
import Foundation

/// Tracks live child `Process` instances so `applicationWillTerminate` can cleanly terminate
/// active subprocesses (curl, ffmpeg, ditto, llama, python) instead of leaving orphans on quit.
nonisolated final class ActiveSubprocessRegistry: @unchecked Sendable {
    static let shared = ActiveSubprocessRegistry()

    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func register(_ process: Process) {
        lock.withLock { processes[ObjectIdentifier(process)] = process }
    }

    func unregister(_ process: Process) {
        lock.withLock { _ = processes.removeValue(forKey: ObjectIdentifier(process)) }
    }

    /// Terminates every registered live subprocess synchronously on app quit.
    func terminateAllOnShutdown() {
        let live = lock.withLock { Array(processes.values) }
        for process in live where process.isRunning {
            process.terminate()
        }
    }
}

/// Tracks active temporary credential files (such as `.netrc`) so `applicationWillTerminate`
/// can unlink them even when the user chooses "Quit Anyway" mid-upload.
nonisolated final class TempCredentialFileRegistry: @unchecked Sendable {
    static let shared = TempCredentialFileRegistry()

    private let lock = NSLock()
    private var urls: Set<URL> = []

    func register(_ url: URL) {
        lock.withLock { _ = urls.insert(url) }
    }

    func unregister(_ url: URL) {
        lock.withLock { _ = urls.remove(url) }
    }

    func cleanupAllOnShutdown() {
        let active = lock.withLock { () -> [URL] in
            let snapshot = Array(urls)
            urls.removeAll()
            return snapshot
        }
        for url in active {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Guards a `CheckedContinuation` against double-resume when Task cancellation
/// races with normal process termination.
private final class CancellationState: @unchecked Sendable {
    nonisolated(unsafe) private var _resumed = false
    nonisolated(unsafe) private var _cancelled = false
    nonisolated(unsafe) private var _launched = false
    private let lock = NSLock()

    nonisolated var isCancelled: Bool {
        lock.withLock { _cancelled }
    }

    nonisolated func markCancelled() {
        lock.withLock { _cancelled = true }
    }

    /// Records that `process.run()` succeeded. Returns `true` if a cancellation
    /// already arrived before launch completed, in which case the caller must
    /// terminate the now-running process itself (the cancel handler skipped it
    /// because the process wasn't launched yet).
    nonisolated func markLaunched() -> Bool {
        lock.withLock {
            _launched = true
            return _cancelled
        }
    }

    /// Whether it is safe to call `process.terminate()`. Calling terminate on a
    /// process that was never launched raises `NSInvalidArgumentException`
    /// ("task not launched"), an uncatchable Objective-C exception that crashes
    /// the app — so the cancel handler must only terminate a launched process.
    nonisolated var isLaunched: Bool {
        lock.withLock { _launched }
    }

    /// Returns `true` if this is the first call (caller should resume the continuation).
    /// Returns `false` if already resumed (caller must NOT resume).
    nonisolated func claimResume() -> Bool {
        lock.withLock {
            if _resumed { return false }
            _resumed = true
            return true
        }
    }
}

extension Process {
    /// Default per-stream cap (32 MiB) so runaway subprocess output cannot OOM the app.
    nonisolated static let defaultMaxOutputBytes = 32 * 1024 * 1024

    /// Runs the process asynchronously and returns (stdout, stderr) as strings.
    /// Terminates (and escalates to SIGKILL if unresponsive) the subprocess if the
    /// enclosing Task is cancelled.
    @Sendable
    nonisolated static func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        allowNonZeroExit: Bool = false,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) async throws -> (stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let dir = currentDirectoryURL {
            process.currentDirectoryURL = dir
        }
        if let environment {
            // Merge onto the inherited environment so the child keeps PATH/HOME/TMPDIR
            // etc.; assigning `process.environment` replaces the whole environment.
            // Used to pass secrets (e.g. a signing key) to the child without writing
            // them to disk or exposing them in the argument vector (visible via `ps`).
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let state = CancellationState()

        // Drain both pipes concurrently with the child's execution. Reading only in the
        // termination handler (after the process exits) deadlocks any child that writes
        // more than the ~64 KB pipe buffer to stdout/stderr: it blocks on write(), so it
        // never exits, so the handler never fires. Using detached tasks (instead of `async let`)
        // avoids hanging `Process.run()` on cancellation if an orphaned grandchild still holds
        // an inherited pipe write descriptor open after the direct child is killed.
        let stdoutTask = Task.detached(priority: .utility) {
            await Self.readToEnd(stdoutPipe.fileHandleForReading, maxBytes: maxOutputBytes)
        }
        let stderrTask = Task.detached(priority: .utility) {
            await Self.readToEnd(stderrPipe.fileHandleForReading, maxBytes: maxOutputBytes)
        }

        let terminateWithEscalation: @Sendable () -> Void = {
            process.terminate()
            let pid = process.processIdentifier
            guard pid > 0 else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(2)) {
                if process.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { proc in
                    ActiveSubprocessRegistry.shared.unregister(proc)
                    guard state.claimResume() else { return }
                    if state.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: proc.terminationStatus)
                    }
                }
                do {
                    // Register BEFORE `process.run()` so a fast-exiting child cannot run
                    // `terminationHandler` -> `unregister` before `register` and leak forever.
                    ActiveSubprocessRegistry.shared.register(process)
                    try process.run()
                    // If cancellation arrived before the process finished launching,
                    // the cancel handler couldn't terminate it (it wasn't running
                    // yet). Honor the cancellation now that it's live.
                    if state.markLaunched() {
                        terminateWithEscalation()
                    }
                } catch {
                    ActiveSubprocessRegistry.shared.unregister(process)
                    // The child never launched, so Process won't close the pipes' write
                    // ends — close them ourselves so the background readers see EOF
                    // instead of blocking on read forever.
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    if state.claimResume() {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            state.markCancelled()
            // Only terminate a process that actually launched. Calling terminate()
            // before run() raises an uncatchable NSInvalidArgumentException and
            // crashes the app; if the launch is still in flight, markLaunched()
            // observes the cancellation above and terminates instead.
            if state.isLaunched {
                terminateWithEscalation()
            }
        }

        let stdout = String(data: await stdoutTask.value, encoding: .utf8) ?? ""
        let stderr = String(data: await stderrTask.value, encoding: .utf8) ?? ""

        if status != 0 && !allowNonZeroExit {
            let message = stderr.isEmpty
                ? String(localized: "Process exited with status \(status)")
                : String(localized: "Process exited with status \(status): \(String(stderr.prefix(500)))")
            throw NSError(
                domain: "Process+Async", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        return (stdout, stderr)
    }

    /// Reads a file handle to EOF on a background queue, off the Swift concurrency
    /// cooperative pool so the blocking read can't tie up a pool thread. Bounds retained
    /// bytes to `maxBytes` while still draining the pipe so the child never deadlocks on write.
    private static func readToEnd(_ handle: FileHandle, maxBytes: Int) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var collected = Data()
                while true {
                    guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else {
                        break
                    }
                    if collected.count < maxBytes {
                        let remaining = maxBytes - collected.count
                        collected.append(chunk.prefix(remaining))
                    }
                }
                continuation.resume(returning: collected)
            }
        }
    }
}
