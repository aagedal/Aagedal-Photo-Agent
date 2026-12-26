import Darwin
import Foundation

/// Runs `/usr/bin/ditto` with cooperative Task cancellation, pre-launch subprocess
/// registration, null-device stdio redirection, and guarded SIGKILL escalation.
nonisolated enum DittoArchiveRunner {
    static func run(arguments: [String]) throws -> Int32 {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        ActiveSubprocessRegistry.shared.register(process)
        defer { ActiveSubprocessRegistry.shared.unregister(process) }
        try process.run()

        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                let deadline = Date().addingTimeInterval(2.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    let pid = process.processIdentifier
                    if pid > 0 {
                        _ = kill(pid, SIGKILL)
                    }
                }
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        process.waitUntilExit()
        try Task.checkCancellation()
        return process.terminationStatus
    }
}
