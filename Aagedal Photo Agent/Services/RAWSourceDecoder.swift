import Foundation
import CoreImage

nonisolated enum RAWDecodeProfile: String, CaseIterable, Identifiable, Sendable, Codable {
    case linear
    case camera

    var id: String { rawValue }

    var title: String {
        switch self {
        case .linear:
            return String(localized: "Linear RAW")
        case .camera:
            return String(localized: "Camera RAW")
        }
    }

    var subtitle: String {
        switch self {
        case .linear:
            return String(localized: "Neutral decode without Apple's camera tone boost.")
        case .camera:
            return String(localized: "Apple's camera-matched RAW decode, closer to Finder and Preview. Default.")
        }
    }

    init?(storedRawValue: String) {
        switch storedRawValue {
        case "flat":
            self = .linear
        case "native":
            self = .camera
        default:
            self.init(rawValue: storedRawValue)
        }
    }
}

nonisolated enum RAWDecoderVersionPreference: String, CaseIterable, Identifiable {
    case auto
    case v9
    case v8
    case v7
    case v6

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto:
            return String(localized: "Auto (Newest)", comment: "RAW decoder version: newest available")
        case .v9:
            return String(localized: "Version 9", comment: "RAW decoder version")
        case .v8:
            return String(localized: "Version 8", comment: "RAW decoder version")
        case .v7:
            return String(localized: "Version 7", comment: "RAW decoder version")
        case .v6:
            return String(localized: "Version 6", comment: "RAW decoder version")
        }
    }

    /// Select only an identifier advertised for this file. RAW 9 is opt-in, so
    /// Auto must explicitly choose the newest version instead of trusting the
    /// filter's initial decoder. Sort numerically rather than relying on API order.
    nonisolated func selectedDecoder(in supportedVersions: [String]) -> String? {
        let newest = supportedVersions.filter { $0.first?.isNumber == true }.max {
            $0.compare($1, options: .numeric) == .orderedAscending
        }
        guard self != .auto else { return newest }
        let version: String
        switch self {
        case .auto: return newest
        case .v9: version = "9"
        case .v8: version = "8"
        case .v7: version = "7"
        case .v6: version = "6"
        }
        // Apple's actual identifiers are "9" and "9.dng", not "9DNG".
        // Exact matching prevents a pin to 9 from accidentally selecting 19.
        return supportedVersions.first { $0 == version || $0 == version + ".dng" } ?? newest
    }

    /// Preferred decoder followed by all remaining numeric versions in descending order.
    /// Some macOS builds advertise a newer RAW decoder (e.g. RAW 9 for Sony ILCE-1 ARW) whose
    /// `outputImage` returns `nil`; trying older supported versions avoids falsely falling back
    /// to the low-res embedded JPEG preview.
    nonisolated func orderedCandidateDecoders(in supportedVersions: [String]) -> [String] {
        let descendingNumeric = supportedVersions
            .filter { $0.first?.isNumber == true }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        guard let preferred = selectedDecoder(in: supportedVersions) else {
            return descendingNumeric
        }
        return [preferred] + descendingNumeric.filter { $0 != preferred }
    }

}

/// Shared filter policy for interactive Develop and retained-byte automation admission.
/// Callers select their own preference domain; this helper never reads defaults or paths.
nonisolated enum RAWSourceDecoder {
    struct Result: @unchecked Sendable {
        let image: CIImage
        let neutralTemperature: Float
        let neutralTint: Float
    }

    static func decode(_ filter: CIRAWFilter, draftMode: Bool, maxPixelSize: CGFloat?,
                       nativeLongestSide: CGFloat?, profile: RAWDecodeProfile,
                       decoderPreference: RAWDecoderVersionPreference,
                       extendedDynamicRangeAmount: Float = 2.0) -> Result? {
        guard !Task.isCancelled else { return nil }
        let supported = filter.supportedDecoderVersions
        let candidateRawValues = decoderPreference.orderedCandidateDecoders(in: supported.map(\.rawValue))
        let candidates: [CIRAWDecoderVersion?] = candidateRawValues.isEmpty
            ? [nil]
            : candidateRawValues.compactMap { raw in supported.first(where: { $0.rawValue == raw }) }

        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            if let candidate {
                filter.decoderVersion = candidate
            }
            // Configure decoder-version-dependent parameters AFTER selecting decoderVersion,
            // because mutating CIRAWFilter.decoderVersion can reset defaults such as boostAmount
            // and extendedDynamicRangeAmount.
            filter.isDraftModeEnabled = draftMode
            if profile == .linear {
                filter.boostAmount = 0
                filter.boostShadowAmount = 0
            }
            if let maxPixelSize, let longestSide = nativeLongestSide,
               longestSide > maxPixelSize * 1.06 {
                // Request ~4% headroom so CIRAWFilter's active-area border trim and
                // scaleFactor quantization don't undershoot `maxPixelSize * 0.98` and
                // trigger an expensive second full-sensor decode (`screenSizedPreview`
                // caps the final bitmap to `maxPixelSize`).
                filter.scaleFactor = min(1.0, Float((maxPixelSize * 1.04) / longestSide))
            }
            // Scene-referred highlight recovery is retained for edit pipelines (`2.0`);
            // unedited SDR fallback decodes pass `0.0` so highlights stay SDR-tonemapped.
            filter.extendedDynamicRangeAmount = extendedDynamicRangeAmount
            let temperature = filter.neutralTemperature
            let tint = filter.neutralTint
            guard temperature.isFinite, temperature > 0, tint.isFinite,
                  let output = filter.outputImage, !Task.isCancelled else { continue }
            let extent = output.extent
            guard extent.width.isFinite, extent.height.isFinite, extent.width > 0, extent.height > 0,
                  extent.width < Double(Int.max), extent.height < Double(Int.max),
                  Double(temperature) < Double(Int.max), abs(Double(tint)) < Double(Int.max) else { continue }
            return Result(image: output, neutralTemperature: temperature, neutralTint: tint)
        }
        return nil
    }
}
