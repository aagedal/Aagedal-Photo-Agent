import Foundation
import os

nonisolated private let ffmpegLogger = Logger(subsystem: "com.aagedal.photo-agent", category: "FFmpeg")

enum FFmpegError: Error, LocalizedError {
    case ffmpegMissing
    case processFailed(String)
    case outputMissing
    case invalidLocalInvocation

    var errorDescription: String? {
        switch self {
        case .ffmpegMissing:
            return String(localized: "AVIF and JPEG XL files can't be created in this copy of the app. Reinstall Photo Agent.")
        case .processFailed, .invalidLocalInvocation, .outputMissing:
            // The process failure detail is already in the FFmpeg log.
            return String(localized: "Couldn't create the AVIF or JPEG XL file. Try JPEG or TIFF instead.")
        }
    }
}

nonisolated enum FFmpegService {

    static var ffmpegPath: String? {
        Bundle.main.path(forResource: "ffmpeg", ofType: nil)
    }

    /// Run ffmpeg asynchronously with the given arguments. Throws on failure.
    private static func run(arguments: [String]) async throws {
        let arguments = try localImageInvocation(arguments: arguments)
        guard let path = ffmpegPath else {
            throw FFmpegError.ffmpegMissing
        }

        ffmpegLogger.info("Running ffmpeg with \(arguments.count, privacy: .public) argument(s)")

        do {
            _ = try await Process.run(
                executableURL: URL(fileURLWithPath: path),
                arguments: arguments
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message = error.localizedDescription
            ffmpegLogger.error("ffmpeg failed: \(message, privacy: .private)")
            throw FFmpegError.processFailed(message)
        }
    }

    /// All current image operations have one input and one final output. Keep the
    /// protocol policy at the process boundary so a future, network-capable FFmpeg
    /// artifact cannot silently turn an image decode into a network request.
    /// This is a protocol restriction, not a sandbox for references to other local files.
    static func localImageInvocation(arguments: [String]) throws -> [String] {
        let inputs = arguments.indices.filter { arguments[$0] == "-i" }
        guard inputs.count == 1, let inputIndex = inputs.first,
              inputIndex + 1 < arguments.count - 1,
              let output = arguments.last,
              arguments[inputIndex + 1].hasPrefix("/"), output.hasPrefix("/"),
              !arguments[inputIndex + 1].contains("\0"), !output.contains("\0"),
              !arguments.contains(where: {
                  $0 == "-protocol_whitelist" || $0.hasPrefix("-protocol_whitelist=")
                      || $0 == "-protocol_blacklist" || $0.hasPrefix("-protocol_blacklist=")
              }) else {
            throw FFmpegError.invalidLocalInvocation
        }
        var result = arguments
        result.insert(contentsOf: ["-protocol_whitelist", "file"], at: result.count - 1)
        result.insert(contentsOf: ["-protocol_whitelist", "file"], at: inputIndex)
        result.insert("-nostdin", at: 0)
        return result
    }

    // MARK: - Image Encoding

    /// Encode an image to AVIF using FFmpeg's libaom AV1 encoder.
    static func encodeAVIF(
        input: String,
        output: String,
        quality: Double,
        isHDR: Bool,
        gamut: TargetColorGamut
    ) async throws {
        try await run(arguments: avifArguments(
            input: input,
            output: output,
            quality: quality,
            isHDR: isHDR,
            gamut: gamut
        ))

        guard FileManager.default.fileExists(atPath: output) else {
            throw FFmpegError.outputMissing
        }
    }

    /// Builds the libaom invocation separately so quality mapping, bit depth, and
    /// HDR signaling can be covered without launching the bundled executable.
    static func avifArguments(
        input: String,
        output: String,
        quality: Double,
        isHDR: Bool,
        gamut: TargetColorGamut
    ) -> [String] {
        let clampedQuality = min(1, max(0, quality))
        let crf = Int((1 - clampedQuality) * 63)
        let color = avifColorValues(isHDR: isHDR, gamut: gamut)
        // The renderer has already converted these RGB pixels to the selected color space.
        // Declare that input interpretation explicitly: TIFF ICC profiles do not populate
        // FFmpeg's frame primaries/transfer, and encoder initialization copies frame values
        // over output-only options. This labels rendered pixels; it does not transform them.
        var arguments = [
            "-hide_banner", "-y",
            "-color_primaries", color.primaries,
            "-color_trc", color.transfer,
            "-i", input,
            "-pix_fmt", isHDR ? "yuv420p10le" : "yuv420p",
            "-color_range", "pc",
            "-color_primaries", color.primaries,
            "-color_trc", color.transfer,
            "-colorspace", color.matrix
        ]
        arguments += [
            "-c:v", "libaom-av1",
            "-crf", "\(crf)",
            "-b:v", "0",
            "-cpu-used", "6",
            "-still-picture", "1",
            output
        ]
        return arguments
    }

    private static func avifColorValues(
        isHDR: Bool,
        gamut: TargetColorGamut
    ) -> (primaries: String, transfer: String, matrix: String) {
        if isHDR {
            // TargetColorGamut falls back to Display P3 HLG when the selected gamut
            // has no native HLG color space.
            let primaries = gamut == .rec2020 ? "bt2020" : "smpte432"
            return (primaries, "arib-std-b67", "bt2020nc")
        }

        return switch gamut {
        case .sRGB:
            ("bt709", "iec61966-2-1", "bt709")
        case .displayP3:
            ("smpte432", "iec61966-2-1", "bt709")
        case .rec2020:
            ("bt2020", "bt2020-10", "bt2020nc")
        case .adobeRGB:
            // AV1 CICP has no Adobe RGB primaries identifier, so the renderer converts
            // Adobe RGB output to Display P3 for this encoder; tag it as such.
            ("smpte432", "iec61966-2-1", "bt709")
        }
    }

    /// Decode directly to 16-bit RGB, avoiding an 8-bit preview intermediate.
    static func extractVideoStillJXL(input: String, output: String, seconds: Double) async throws {
        guard seconds.isFinite, seconds >= 0 else { throw FFmpegError.invalidLocalInvocation }
        try await run(arguments: videoStillJXLArguments(input: input, output: output, seconds: seconds))
        guard FileManager.default.fileExists(atPath: output) else { throw FFmpegError.outputMissing }
    }

    static func videoStillJXLArguments(input: String, output: String, seconds: Double) -> [String] {
        // FFmpeg accepts microsecond seeks. Round down so fractional frame timestamps
        // never round just beyond the selected frame and accidentally select the next one.
        let seek = floor(seconds * 1_000_000) / 1_000_000
        return ["-hide_banner", "-y", "-ss", String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), seek),
                "-i", input, "-map", "0:v:0", "-frames:v", "1", "-an", "-sn",
                "-pix_fmt", "rgb48le", "-c:v", "libjxl", "-distance", "0", "-effort", "7", output]
    }

    /// Encode an image to JPEG XL using ffmpeg.
    /// - Parameters:
    ///   - input: Path to the input image (TIFF 16-bit recommended for HDR)
    ///   - output: Path to the output .jxl file
    ///   - quality: 0.0 (worst) to 1.0 (best). Maps to distance 15-0.
    ///   - isHDR: Whether to preserve HDR color metadata
    ///   - force16Bit: Feed libjxl 16-bit RGB even for an SDR input.
    static func encodeJXL(
        input: String,
        output: String,
        quality: Double,
        isHDR: Bool,
        force16Bit: Bool = false,
        gamut: TargetColorGamut? = nil
    ) async throws {
        let args = jxlArguments(
            input: input,
            output: output,
            quality: quality,
            isHDR: isHDR,
            force16Bit: force16Bit,
            gamut: gamut
        )

        try await run(arguments: args)

        guard FileManager.default.fileExists(atPath: output) else {
            throw FFmpegError.outputMissing
        }
    }

    /// Builds the libjxl invocation separately so bit-depth and quality mapping can be
    /// verified without launching the bundled executable.
    static func jxlArguments(
        input: String,
        output: String,
        quality: Double,
        isHDR: Bool,
        force16Bit: Bool = false,
        gamut: TargetColorGamut? = nil
    ) -> [String] {
        // Map quality 0.0-1.0 to distance 15-0 (lower distance = better quality)
        let distance = (1.0 - quality) * 15.0

        var args = ["-hide_banner", "-y"]
        let color = gamut.flatMap { jxlColorValues(isHDR: isHDR, gamut: $0) }
        if let color {
            args += ["-color_primaries", color.primaries, "-color_trc", color.transfer]
        }
        args += ["-i", input]

        if isHDR || force16Bit {
            args += ["-pix_fmt", "rgb48le"]
        }
        if let color {
            args += ["-color_primaries", color.primaries, "-color_trc", color.transfer]
        }

        args += ["-c:v", "libjxl", "-distance", String(format: "%.1f", distance)]
        args += ["-effort", "7"]
        args += [output]
        return args
    }

    private static func jxlColorValues(
        isHDR: Bool,
        gamut: TargetColorGamut
    ) -> (primaries: String, transfer: String)? {
        if isHDR {
            let primaries = gamut == .rec2020 ? "bt2020" : "smpte432"
            return (primaries, "arib-std-b67")
        }
        switch gamut {
        case .sRGB:
            return ("bt709", "iec61966-2-1")
        case .displayP3:
            return ("smpte432", "iec61966-2-1")
        case .rec2020:
            return ("bt2020", "bt2020-10")
        case .adobeRGB:
            // CICP has no Adobe RGB primaries identifier; rely on the TIFF ICC profile.
            return nil
        }
    }

    /// Decodes one still image to a display-sized PNG. This is the fallback used by
    /// Advanced Export when ImageIO/Core Image cannot decode formats such as AVIF or
    /// JPEG XL on the current macOS release.
    static func decodePreview(input: String, output: String, maxPixelSize: Int) async throws {
        let args = [
            "-hide_banner",
            "-y",
            "-i", input,
            "-frames:v", "1",
            "-vf", "scale=\(maxPixelSize):\(maxPixelSize):force_original_aspect_ratio=decrease",
            output
        ]
        try await run(arguments: args)
        guard FileManager.default.fileExists(atPath: output) else {
            throw FFmpegError.outputMissing
        }
    }
}
