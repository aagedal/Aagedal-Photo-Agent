import Darwin
import Foundation

/// Unzips a user-picked archive with `ditto` without letting a hostile archive ("zip bomb") fill
/// the temporary volume or run forever.
///
/// Two layers, because a ZIP's declared sizes can lie:
/// 1. Preflight: the central directory's entry count and declared uncompressed total must fit the
///    caller's limits and the free space on the destination volume.
/// 2. Watchdog: while `ditto` runs, the destination is measured on a timer and the process is
///    terminated once it holds more than the declared total (plus slack) or the limit, or when
///    the task is cancelled. A final measurement after exit makes the outcome deterministic.
nonisolated enum GuardedZipExtraction {
    struct Limits: Sendable, Equatable {
        var maxTotalBytes: Int64
        var maxEntries: Int

        /// Keyword lists are plain text; real exports are a few files of at most a few MB.
        static let keywordLists = Limits(maxTotalBytes: 512 * 1_048_576, maxEntries: 10_000)
        /// people.json plus one small JPEG per stored face.
        static let knownPeople = Limits(maxTotalBytes: 4 * 1_073_741_824, maxEntries: 400_000)
        /// Analysis projects carry their photos, so only free disk space really bounds them.
        static let analysisProject = Limits(maxTotalBytes: 256 * 1_073_741_824, maxEntries: 200_000)
    }

    enum ExtractionError: LocalizedError, Equatable, Sendable {
        case notAZipArchive
        case tooManyEntries(limit: Int)
        case tooLarge(limit: Int64)
        case notEnoughSpace(needed: Int64, available: Int64)
        case unsafeEntry
        case commandFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .notAZipArchive:
                String(localized: "This file isn't a readable archive. It may be damaged or incomplete.")
            case .tooManyEntries(let limit):
                String(localized: "This archive contains more than \(limit.formatted()) files, which is more than it should, so it wasn't opened. It may be damaged or not made by Photo Agent.")
            case .tooLarge(let limit):
                String(localized: "This archive unpacks to more data than it should (over \(Self.format(limit))), so it wasn't opened. It may be damaged or not made by Photo Agent.")
            case .notEnoughSpace(let needed, let available):
                String(localized: "There isn't enough free disk space to open this archive (it needs \(Self.format(needed)), \(Self.format(available)) is free).")
            case .unsafeEntry:
                String(localized: "This archive contains an unsafe path or symbolic link, so it wasn't opened.")
            case .commandFailed(let status):
                String(localized: "The archive couldn't be opened (error \(status)).")
            }
        }

        private static func format(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    struct Summary: Sendable, Equatable {
        var entryCount: Int
        var declaredUncompressedBytes: Int64
    }

    /// Space left free on the destination volume after extraction.
    static let reservedFreeBytes: Int64 = 512 * 1_048_576
    static let pollInterval: DispatchTimeInterval = .milliseconds(250)
    /// Watchdog walks of the staging folder wait this many times their own duration...
    static let measurementCostMultiplier: UInt64 = 4
    /// ...but never more than this, so a runaway archive is still caught within seconds.
    static let maximumMeasurementSpacingNanoseconds: UInt64 = 5_000_000_000

    /// Extracts `archive` into the existing `destination` directory. Throws `CancellationError`
    /// when `isCancelled` turns true; the caller owns (and removes) `destination` on failure.
    static func extract(
        _ archive: URL,
        into destination: URL,
        limits: Limits,
        availableBytes: (URL) -> Int64? = Self.availableBytes(at:),
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws {
        if isCancelled() { throw CancellationError() }
        let snapshot = try snapshotArchive(archive, maxBytes: limits.maxTotalBytes)
        defer { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) }
        let summary = try preflight(snapshot, limits: limits)
        if let available = availableBytes(destination) {
            let usable = max(0, available - reservedFreeBytes)
            if summary.declaredUncompressedBytes > usable {
                throw ExtractionError.notEnoughSpace(
                    needed: summary.declaredUncompressedBytes, available: available
                )
            }
        }
        // ditto writes AppleDouble (`__MACOSX/._*`) entries as extended attributes, so honest
        // extraction never holds more file data than the declared total.
        let slack = max(Int64(1_048_576), summary.declaredUncompressedBytes / 100)
        let (byteCap, overflowed) = summary.declaredUncompressedBytes.addingReportingOverflow(slack)
        try runWatched(
            arguments: ["-x", "-k", snapshot.path, destination.path],
            destination: destination,
            byteCap: overflowed ? limits.maxTotalBytes : min(limits.maxTotalBytes, byteCap),
            entryCap: limits.maxEntries,
            isCancelled: isCancelled
        )
    }

    /// Copies the source archive via `O_NOFOLLOW` into a private `0o700` staging directory so
    /// preflight and `ditto` inspect and extract the exact same bytes (closing shared-volume TOCTOU).
    private static func snapshotArchive(_ archive: URL, maxBytes: Int64) throws -> URL {
        let compressedCap = max(maxBytes, 16 * 1_048_576)
        let fd = Darwin.open(archive.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ExtractionError.notAZipArchive }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ExtractionError.notAZipArchive
        }
        if Int64(info.st_size) > compressedCap {
            throw ExtractionError.tooLarge(limit: maxBytes)
        }
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-zip-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stageDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stagedFile = stageDir.appendingPathComponent("archive.zip")
        let outFD = Darwin.open(stagedFile.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else {
            try? FileManager.default.removeItem(at: stageDir)
            throw ExtractionError.notAZipArchive
        }
        defer { Darwin.close(outFD) }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var copied: Int64 = 0
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if bytesRead == 0 { break }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                try? FileManager.default.removeItem(at: stageDir)
                throw ExtractionError.notAZipArchive
            }
            copied += Int64(bytesRead)
            if copied > compressedCap {
                try? FileManager.default.removeItem(at: stageDir)
                throw ExtractionError.tooLarge(limit: maxBytes)
            }
            var offset = 0
            while offset < bytesRead {
                let written = buffer.withUnsafeBytes { ptr in
                    Darwin.write(outFD, ptr.baseAddress!.advanced(by: offset), bytesRead - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    try? FileManager.default.removeItem(at: stageDir)
                    throw ExtractionError.notAZipArchive
                }
                offset += written
            }
        }
        return stagedFile
    }

    /// The same extraction for async callers: the blocking work runs on a utility queue, and
    /// cancelling the calling task stops `ditto`.
    static func extract(_ archive: URL, into destination: URL, limits: Limits) async throws {
        let cancelled = CancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try extract(archive, into: destination, limits: limits, isCancelled: { cancelled.isSet })
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.set()
        }
        try Task.checkCancellation()
    }

    // MARK: - Preflight

    /// Reads the ZIP central directory (classic and Zip64) without extracting anything.
    static func preflight(_ archive: URL, limits: Limits) throws -> Summary {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: archive)
        } catch {
            throw ExtractionError.notAZipArchive
        }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 22 else {
            throw ExtractionError.notAZipArchive
        }

        // End of central directory: 22 bytes plus a comment of at most 65,535 bytes.
        let tailLength = min(fileSize, 22 + 65_535)
        let tailStart = fileSize - tailLength
        let tail = try read(handle, offset: tailStart, count: Int(tailLength))
        guard let eocdIndex = lastIndex(ofSignature: 0x0605_4B50, in: tail, minimumTrailing: 22) else {
            throw ExtractionError.notAZipArchive
        }
        let eocdOffset = tailStart + UInt64(eocdIndex)
        let commentLength = UInt64(tail.uint16(at: eocdIndex + 20))
        guard eocdOffset + 22 + commentLength == fileSize else {
            throw ExtractionError.notAZipArchive
        }
        var entryCount = UInt64(tail.uint16(at: eocdIndex + 10))
        var directorySize = UInt64(tail.uint32(at: eocdIndex + 12))
        var directoryOffset = UInt64(tail.uint32(at: eocdIndex + 16))
        var directoryEnd = eocdOffset

        if entryCount == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            // Zip64: a 20-byte locator sits right before the classic record.
            guard eocdOffset >= 20 else { throw ExtractionError.notAZipArchive }
            let locator = try read(handle, offset: eocdOffset - 20, count: 20)
            guard locator.uint32(at: 0) == 0x0706_4B50 else { throw ExtractionError.notAZipArchive }
            let zip64Offset = locator.uint64(at: 8)
            guard zip64Offset <= eocdOffset - 20, eocdOffset - 20 - zip64Offset >= 56 else {
                throw ExtractionError.notAZipArchive
            }
            let record = try read(handle, offset: zip64Offset, count: 56)
            guard record.uint32(at: 0) == 0x0606_4B50 else { throw ExtractionError.notAZipArchive }
            entryCount = record.uint64(at: 32)
            directorySize = record.uint64(at: 40)
            directoryOffset = record.uint64(at: 48)
            directoryEnd = zip64Offset
        }

        guard entryCount <= UInt64(limits.maxEntries) else {
            throw ExtractionError.tooManyEntries(limit: limits.maxEntries)
        }
        // A central directory record is at least 46 bytes and at most 46 + 3 × 65,535.
        // Require the declared central directory offset + size to align with directoryEnd so
        // preflight and `/usr/bin/ditto` cannot disagree on which directory table is read.
        guard directorySize <= directoryEnd,
              directoryOffset <= directoryEnd - directorySize,
              directoryOffset + directorySize == directoryEnd,
              directorySize <= min(entryCount * (46 + 3 * 65_535), 256 * 1_048_576),
              directorySize >= entryCount * 46 else {
            throw ExtractionError.notAZipArchive
        }
        let directory = try read(handle, offset: directoryOffset, count: Int(directorySize))

        var total: Int64 = 0
        var cursor = 0
        for _ in 0..<entryCount {
            guard cursor + 46 <= directory.count, directory.uint32(at: cursor) == 0x0201_4B50 else {
                throw ExtractionError.notAZipArchive
            }
            let versionMadeBy = directory.uint16(at: cursor + 4)
            let creatorOS = versionMadeBy >> 8
            let compressed32 = directory.uint32(at: cursor + 20)
            let uncompressed32 = directory.uint32(at: cursor + 24)
            let nameLength = Int(directory.uint16(at: cursor + 28))
            let extraLength = Int(directory.uint16(at: cursor + 30))
            let commentLength = Int(directory.uint16(at: cursor + 32))
            let externalAttributes = directory.uint32(at: cursor + 38)
            let localOffset32 = directory.uint32(at: cursor + 42)
            let nameStart = cursor + 46
            let extraStart = nameStart + nameLength
            let next = extraStart + extraLength + commentLength
            guard next <= directory.count else { throw ExtractionError.notAZipArchive }

            let nameSlice = directory[(directory.startIndex + nameStart)..<(directory.startIndex + extraStart)]
            guard isSafeEntryName(nameSlice) else {
                throw ExtractionError.unsafeEntry
            }
            guard areExtraFieldNamesSafe(in: directory, extraStart: extraStart, extraLength: extraLength) else {
                throw ExtractionError.unsafeEntry
            }
            guard isSafeEntryAttributes(creatorOS: creatorOS, externalAttributes: externalAttributes) else {
                throw ExtractionError.unsafeEntry
            }

            let zip64Fields = zip64ExtraFields(
                in: directory,
                extraStart: extraStart,
                extraLength: extraLength,
                needsUncompressed: uncompressed32 == 0xFFFF_FFFF,
                needsCompressed: compressed32 == 0xFFFF_FFFF,
                needsLocalOffset: localOffset32 == 0xFFFF_FFFF
            )
            let uncompressed: UInt64
            if uncompressed32 == 0xFFFF_FFFF {
                guard let value = zip64Fields?.uncompressed else {
                    throw ExtractionError.notAZipArchive
                }
                uncompressed = value
            } else {
                uncompressed = UInt64(uncompressed32)
            }
            let localOffset: UInt64
            if localOffset32 == 0xFFFF_FFFF {
                guard let value = zip64Fields?.localOffset else {
                    throw ExtractionError.notAZipArchive
                }
                localOffset = value
            } else {
                localOffset = UInt64(localOffset32)
            }

            // Cross-check the Local File Header against the Central Directory so a crafted
            // archive cannot present benign CD names while directing `ditto` at malicious LFH names.
            guard localOffset <= directoryOffset,
                  directoryOffset - localOffset >= 30 + UInt64(nameLength) else {
                throw ExtractionError.notAZipArchive
            }
            let localHeader = try read(handle, offset: localOffset, count: 30)
            guard localHeader.uint32(at: 0) == 0x0403_4B50,
                  Int(localHeader.uint16(at: 26)) == nameLength else {
                throw ExtractionError.notAZipArchive
            }
            let localName = try read(handle, offset: localOffset + 30, count: nameLength)
            guard localName == Data(nameSlice) else {
                throw ExtractionError.unsafeEntry
            }

            guard uncompressed <= UInt64(limits.maxTotalBytes) else {
                throw ExtractionError.tooLarge(limit: limits.maxTotalBytes)
            }
            total += Int64(uncompressed)
            guard total <= limits.maxTotalBytes else {
                throw ExtractionError.tooLarge(limit: limits.maxTotalBytes)
            }
            cursor = next
        }
        guard cursor == directory.count else { throw ExtractionError.notAZipArchive }
        return Summary(entryCount: Int(entryCount), declaredUncompressedBytes: total)
    }

    private static func isSafeEntryName(_ rawName: Data) -> Bool {
        guard !rawName.isEmpty, !rawName.contains(0) else { return false }
        guard let name = String(data: rawName, encoding: .utf8) else { return false }
        guard !name.hasPrefix("/"), !name.contains("\\") else { return false }
        var trimmed = name
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return false }
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".." {
                return false
            }
        }
        return true
    }

    private static func isSafeEntryAttributes(creatorOS: UInt16, externalAttributes: UInt32) -> Bool {
        _ = creatorOS
        let unixFileType = (externalAttributes >> 16) & 0o170000
        // Reject symbolic links and any special POSIX file type (FIFOs, sockets, devices)
        // regardless of creatorOS tag. Allow only unspecified (0), regular files, and directories.
        if unixFileType != 0,
           unixFileType != 0o100000,
           unixFileType != 0o040000 {
            return false
        }
        return true
    }

    /// Validates Info-ZIP Unicode Path extra fields (`0x7075`) so a crafted archive cannot
    /// smuggle traversal or absolute paths through extractors that prefer `0x7075` over the
    /// primary filename bytes.
    private static func areExtraFieldNamesSafe(
        in data: Data,
        extraStart: Int,
        extraLength: Int
    ) -> Bool {
        var cursor = extraStart
        let end = extraStart + extraLength
        while cursor + 4 <= end {
            let id = data.uint16(at: cursor)
            let size = Int(data.uint16(at: cursor + 2))
            guard cursor + 4 + size <= end else { return false }
            if id == 0x7075 {
                // Format: 1-byte version (1), 4-byte CRC32 of primary name, UTF-8 UnicodeName.
                guard size >= 6, data[data.startIndex + cursor + 4] == 1 else { return false }
                let unicodeSlice = data[(data.startIndex + cursor + 9)..<(data.startIndex + cursor + 4 + size)]
                guard isSafeEntryName(unicodeSlice) else { return false }
            }
            cursor += 4 + size
        }
        return true
    }

    private struct Zip64Fields {
        var uncompressed: UInt64?
        var localOffset: UInt64?
    }

    private static func zip64ExtraFields(
        in data: Data,
        extraStart: Int,
        extraLength: Int,
        needsUncompressed: Bool,
        needsCompressed: Bool,
        needsLocalOffset: Bool
    ) -> Zip64Fields? {
        guard needsUncompressed || needsCompressed || needsLocalOffset else { return Zip64Fields() }
        var cursor = extraStart
        let end = extraStart + extraLength
        while cursor + 4 <= end {
            let id = data.uint16(at: cursor)
            let size = Int(data.uint16(at: cursor + 2))
            guard cursor + 4 + size <= end else { return nil }
            if id == 0x0001 {
                var fieldOffset = cursor + 4
                let fieldEnd = fieldOffset + size
                var fields = Zip64Fields()
                if needsUncompressed {
                    guard fieldOffset + 8 <= fieldEnd else { return nil }
                    fields.uncompressed = data.uint64(at: fieldOffset)
                    fieldOffset += 8
                }
                if needsCompressed {
                    guard fieldOffset + 8 <= fieldEnd else { return nil }
                    fieldOffset += 8
                }
                if needsLocalOffset {
                    guard fieldOffset + 8 <= fieldEnd else { return nil }
                    fields.localOffset = data.uint64(at: fieldOffset)
                    fieldOffset += 8
                }
                return fields
            }
            cursor += 4 + size
        }
        return nil
    }

    private static func read(_ handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw ExtractionError.notAZipArchive
            }
            return data
        } catch let error as ExtractionError {
            throw error
        } catch {
            throw ExtractionError.notAZipArchive
        }
    }

    private static func lastIndex(ofSignature signature: UInt32, in data: Data, minimumTrailing: Int) -> Int? {
        guard data.count >= minimumTrailing else { return nil }
        var index = data.count - minimumTrailing
        while index >= 0 {
            if data.uint32(at: index) == signature { return index }
            index -= 1
        }
        return nil
    }

    // MARK: - Watched extraction

    static func runWatched(
        arguments: [String],
        destination: URL,
        byteCap: Int64,
        entryCap: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let pid = process.processIdentifier
        ActiveSubprocessRegistry.shared.register(process)
        defer { ActiveSubprocessRegistry.shared.unregister(process) }

        var stopReason: (any Error)?
        // Cancellation is checked every poll; the tree walk, whose cost grows with the number
        // of extracted files, waits at least `measurementCostMultiplier` times as long as the
        // last walk took, so a huge archive spends at most ~1/(multiplier+1) of the time
        // measuring. The final walk after `ditto` exits still enforces the caps exactly.
        var nextMeasurement = DispatchTime.now()
        while exited.wait(timeout: .now() + pollInterval) == .timedOut {
            if isCancelled() {
                stopReason = CancellationError()
            } else if DispatchTime.now() >= nextMeasurement {
                let started = DispatchTime.now()
                if let violation = violation(in: destination, byteCap: byteCap, entryCap: entryCap) {
                    stopReason = violation
                }
                let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
                let (wait, overflow) = elapsed.multipliedReportingOverflow(by: measurementCostMultiplier)
                nextMeasurement = DispatchTime(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
                    + min(overflow ? maximumMeasurementSpacingNanoseconds : wait,
                          maximumMeasurementSpacingNanoseconds))
            }
            if stopReason != nil {
                process.terminate()
                if exited.wait(timeout: .now() + .seconds(2)) == .timedOut, pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = exited.wait(timeout: .now() + .seconds(2))
                }
                break
            }
        }
        if let stopReason { throw stopReason }
        if isCancelled() { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            throw ExtractionError.commandFailed(process.terminationStatus)
        }
        if let violation = violation(in: destination, byteCap: byteCap, entryCap: entryCap) {
            throw violation
        }
    }

    private static func violation(in directory: URL, byteCap: Int64, entryCap: Int) -> ExtractionError? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else { return nil }
        var bytes: Int64 = 0
        var entries = 0
        for case let url as URL in enumerator {
            entries += 1
            if entries > entryCap { return .tooManyEntries(limit: entryCap) }
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
            )
            if values?.isSymbolicLink == true {
                return .unsafeEntry
            }
            if values?.isDirectory == true {
                continue
            }
            guard values?.isRegularFile == true, let size = values?.fileSize else {
                return .unsafeEntry
            }
            bytes += Int64(size)
            if bytes > byteCap { return .tooLarge(limit: byteCap) }
        }
        return nil
    }

    static func availableBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

nonisolated private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

nonisolated private extension Data {
    func uint16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    func uint32(at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + offset + $1]) << (8 * $1) }
    }

    func uint64(at offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(self[startIndex + offset + $1]) << (8 * $1) }
    }
}
