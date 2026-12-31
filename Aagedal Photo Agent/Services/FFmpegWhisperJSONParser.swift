import Foundation

/// Evidence emitted by the attributed FFmpeg whisper filter, not whisper-cli JSON.
/// This is an inference result only: it grants no source identity or persistence.
nonisolated struct FFmpegWhisperTranscript: Equatable, Sendable {
    struct Segment: Equatable, Sendable, Decodable {
        let start: Int64
        let end: Int64
        let text: String
        let probability: Double?
        let language: String?

        init(start: Int64, end: Int64, text: String, probability: Double? = nil, language: String? = nil) {
            self.start = start
            self.end = end
            self.text = text
            self.probability = probability
            self.language = language
        }

        private enum CodingKeys: String, CodingKey {
            case start
            case end
            case text
            case probability = "p"
            case language
        }

        var startMilliseconds: Int64 { start }
        var endMilliseconds: Int64 { end }
    }

    let segments: [Segment]
    let editableText: String

    /// Returns the first detected language emitted by FFmpeg 9.1+ Whisper JSON, or nil for
    /// 3-field records that omit language evidence.
    var detectedLanguage: String? {
        segments.compactMap(\.language).first
    }
}

nonisolated enum FFmpegWhisperJSONError: LocalizedError, Equatable, Sendable {
    case outputTooLarge
    case segmentTooLarge
    case tooManySegments
    case textTooLarge
    case malformedSegment(line: Int)
    case invalidTiming(line: Int)
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .outputTooLarge, .segmentTooLarge, .tooManySegments, .textTooLarge:
            return String(localized: "The transcript was too long to use. Try a shorter voice memo.")
        case .malformedSegment:
            return String(localized: "Transcription returned a result the app couldn't read. Try again; if it keeps failing, remove and download the model again in Settings → Transcription. If you chose custom files, check that they're compatible.")
        case .invalidTiming:
            return String(localized: "Transcription returned a result the app couldn't read. Try again; if it keeps failing, remove and download the model again in Settings → Transcription. If you chose custom files, check that they're compatible.")
        case .noSpeech:
            return String(localized: "Whisper recognized no speech. Check the voice memo with playback before trying again.")
        }
    }
}

/// Parses the exact newline-delimited JSON shape of the attributed FFmpeg whisper emitter.
/// Call only after successful subprocess completion; even a complete last line cannot prove that
/// the producer finished. FFmpegWhisperOutputReader enforces bounded file admission and reads;
/// the future provider must still establish the process completion and cancellation preconditions.
nonisolated enum FFmpegWhisperJSONParser {
    static let maximumOutputBytes = 8 * 1024 * 1024
    static let maximumSegmentBytes = 64 * 1024
    static let maximumSegments = 20_000
    static let maximumTextBytes = 2 * 1024 * 1024

    static func parse(_ data: Data) throws -> FFmpegWhisperTranscript {
        guard data.count <= maximumOutputBytes else { throw FFmpegWhisperJSONError.outputTooLarge }
        // Match the emitter's exact key order, integer representation and JSON string grammar.
        // Supports both the legacy 3-field contract (`start`, `end`, `text`) and FFmpeg 9.1's
        // 5-field contract (`start`, `end`, `text`, `p`, `language`), while rejecting duplicate
        // or unknown keys, 4-field hybrids, nesting, booleans, and fractional timestamps before
        // Foundation decoding can silently normalize them.
        let shape = try NSRegularExpression(pattern:
            #"^\s*\{\s*"start"\s*:\s*(-?(?:0|[1-9][0-9]*))\s*,\s*"end"\s*:\s*(-?(?:0|[1-9][0-9]*))\s*,\s*"text"\s*:\s*"(?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"(?:\s*,\s*"p"\s*:\s*(?:null|(?:0(?:\.[0-9]+)?|1(?:\.0+)?))\s*,\s*"language"\s*:\s*(?:null|"[a-z]+"))?\s*\}\s*$"#)
        let decoder = JSONDecoder()
        var segments: [FFmpegWhisperTranscript.Segment] = []
        var textParts: [String] = []
        var textBytes = 0
        var previousStart: Int64 = 0

        var cursor = data.startIndex
        var lineNumber = 0
        while cursor < data.endIndex {
            let end = data[cursor...].firstIndex(of: 0x0A) ?? data.endIndex
            let bytes = data[cursor..<end]
            cursor = end == data.endIndex ? end : data.index(after: end)
            lineNumber += 1
            guard bytes.count <= maximumSegmentBytes else { throw FFmpegWhisperJSONError.segmentTooLarge }
            guard let line = String(data: Data(bytes), encoding: .utf8) else {
                throw FFmpegWhisperJSONError.malformedSegment(line: lineNumber)
            }
            if line.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) { continue }
            guard segments.count < maximumSegments else { throw FFmpegWhisperJSONError.tooManySegments }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard shape.firstMatch(in: line, range: range)?.range == range,
                  let segment = try? decoder.decode(FFmpegWhisperTranscript.Segment.self, from: Data(bytes)) else {
                throw FFmpegWhisperJSONError.malformedSegment(line: lineNumber)
            }
            // Preserve overlaps and zero-length evidence; only backward starts/reversed or
            // negative intervals are invalid. Timing remains integer milliseconds without rounding.
            guard segment.start >= previousStart, segment.end >= segment.start else {
                throw FFmpegWhisperJSONError.invalidTiming(line: lineNumber)
            }
            previousStart = segment.start
            segments.append(segment)
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // The attributed filter recognizes this marker case-insensitively. Its corrected
            // JSON emitter deliberately retains it as evidence. Only omit a complete marker
            // from the editable draft: embedded mentions and split words remain literal text.
            // Real-model silence (including hallucinated words) still needs backend validation.
            if !text.isEmpty && text.lowercased() != "[blank_audio]" {
                textBytes += text.utf8.count + (textParts.isEmpty ? 0 : 1)
                guard textBytes <= maximumTextBytes else { throw FFmpegWhisperJSONError.textTooLarge }
                textParts.append(text)
            }
        }
        guard !textParts.isEmpty else { throw FFmpegWhisperJSONError.noSpeech }
        return FFmpegWhisperTranscript(segments: segments, editableText: textParts.joined(separator: " "))
    }
}
