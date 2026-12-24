import Foundation

enum CoordinateFormat: String, CaseIterable {
    case decimalDegrees = "DD"
    case degreesMinutesSeconds = "DMS"
    case degreesDecimalMinutes = "DDM"
}

enum CoordinateParser {

    // MARK: - Parsing

    /// Attempts to parse a coordinate string in DD, DMS, or DDM format.
    /// Returns (latitude, longitude) or nil if parsing fails.
    static func parse(_ input: String) -> (latitude: Double, longitude: Double)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let result = parseDD(trimmed) { return result }
        if let result = parseDMS(trimmed) { return result }
        if let result = parseDDM(trimmed) { return result }
        return nil
    }

    // MARK: - Formatting

    static func format(latitude: Double, longitude: Double, format: CoordinateFormat) -> String {
        // A crafted/corrupt EXIF GPS value (inf/nan, or finite but out of range) would
        // trap Int(_:) in the DMS/DDM formatters below. Reject anything outside valid
        // coordinate bounds up front — `.contains` is already false for nan/inf.
        guard (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
            return "—"
        }
        switch format {
        case .decimalDegrees:
            return formatDD(latitude: latitude, longitude: longitude)
        case .degreesMinutesSeconds:
            return formatDMS(latitude: latitude, longitude: longitude)
        case .degreesDecimalMinutes:
            return formatDDM(latitude: latitude, longitude: longitude)
        }
    }

    // MARK: - DD Parsing

    /// Parses "59.9139, 10.7522", "+59.9139; +10.7522", "59.9139 10.7522", "-33.8688, 151.2093",
    /// and decimal-comma pairs such as "59,9139 10,7522" or "59,9139; 10,7522".
    private static func parseDD(_ input: String) -> (latitude: Double, longitude: Double)? {
        let decimalComma = /^\s*([+-]?\d+,\d+)\s*(?:;|,\s|\s)\s*([+-]?\d+,\d+)\s*$/
        if let match = input.firstMatch(of: decimalComma) {
            guard let lat = Double(match.1.replacingOccurrences(of: ",", with: ".")),
                  let lon = Double(match.2.replacingOccurrences(of: ",", with: ".")) else {
                return nil
            }
            return validate(latitude: lat, longitude: lon)
        }
        let pattern = /^\s*([+-]?\d+\.?\d*)\s*([,;\s])\s*([+-]?\d+\.?\d*)\s*$/
        guard let match = input.firstMatch(of: pattern) else { return nil }
        // "59,91" is far more likely one number written with a decimal comma than the
        // whole-degree pair (59, 91); refuse it instead of guessing a location.
        if match.2 == ",", !match.0.contains(" "), !match.1.contains("."), !match.3.contains(".") {
            return nil
        }
        guard let lat = Double(match.1), let lon = Double(match.3) else { return nil }
        return validate(latitude: lat, longitude: lon)
    }

    // MARK: - DMS Parsing

    /// Parses "59°54'50.0"N 10°45'7.9"E" and similar variants.
    private static func parseDMS(_ input: String) -> (latitude: Double, longitude: Double)? {
        let latDegSub: Substring
        let latMinSub: Substring
        let latSecSub: Substring
        let latDir: String?
        let lonDegSub: Substring
        let lonMinSub: Substring
        let lonSecSub: Substring
        let lonDir: String?

        if hemisphereLeads(input) {
            let leadingPattern = /^\s*([NSEWnsew])?\s*([+-]?\d+)\s*°\s*(\d+)\s*['’′]\s*(\d+(?:\.\d+)?)\s*["”″]?\s*(?:[,;]\s*|\s+)([NSEWnsew])?\s*([+-]?\d+)\s*°\s*(\d+)\s*['’′]\s*(\d+(?:\.\d+)?)\s*["”″]?\s*$/
            guard let match = input.firstMatch(of: leadingPattern) else { return nil }
            latDir = match.1.map(String.init)
            latDegSub = match.2
            latMinSub = match.3
            latSecSub = match.4
            lonDir = match.5.map(String.init)
            lonDegSub = match.6
            lonMinSub = match.7
            lonSecSub = match.8
        } else {
            let trailingPattern = /^\s*([+-]?\d+)\s*°\s*(\d+)\s*['’′]\s*(\d+(?:\.\d+)?)\s*["”″]?\s*([NSEWnsew])?\s*(?:[,;]\s*|\s+)([+-]?\d+)\s*°\s*(\d+)\s*['’′]\s*(\d+(?:\.\d+)?)\s*["”″]?\s*([NSEWnsew])?\s*$/
            guard let match = input.firstMatch(of: trailingPattern) else { return nil }
            latDegSub = match.1
            latMinSub = match.2
            latSecSub = match.3
            latDir = match.4.map(String.init)
            lonDegSub = match.5
            lonMinSub = match.6
            lonSecSub = match.7
            lonDir = match.8.map(String.init)
        }

        guard let latDeg = Int(latDegSub),
              let latMin = Int(latMinSub),
              let latSec = Double(latSecSub),
              let lat = dmsToDecimal(
                  degrees: latDeg,
                  isNegative: latDegSub.hasPrefix("-"),
                  minutes: latMin,
                  seconds: latSec,
                  direction: latDir,
                  axis: .latitude
              ) else { return nil }

        guard let lonDeg = Int(lonDegSub),
              let lonMin = Int(lonMinSub),
              let lonSec = Double(lonSecSub),
              let lon = dmsToDecimal(
                  degrees: lonDeg,
                  isNegative: lonDegSub.hasPrefix("-"),
                  minutes: lonMin,
                  seconds: lonSec,
                  direction: lonDir,
                  axis: .longitude
              ) else { return nil }

        return validate(latitude: lat, longitude: lon)
    }

    // MARK: - DDM Parsing

    /// Parses "59°54.833'N 10°45.132'E" and similar variants.
    private static func parseDDM(_ input: String) -> (latitude: Double, longitude: Double)? {
        let latDegSub: Substring
        let latMinSub: Substring
        let latDir: String?
        let lonDegSub: Substring
        let lonMinSub: Substring
        let lonDir: String?

        if hemisphereLeads(input) {
            let leadingPattern = /^\s*([NSEWnsew])?\s*([+-]?\d+)\s*°\s*(\d+(?:\.\d+)?)\s*['’′]\s*(?:[,;]\s*|\s+)([NSEWnsew])?\s*([+-]?\d+)\s*°\s*(\d+(?:\.\d+)?)\s*['’′]\s*$/
            guard let match = input.firstMatch(of: leadingPattern) else { return nil }
            latDir = match.1.map(String.init)
            latDegSub = match.2
            latMinSub = match.3
            lonDir = match.4.map(String.init)
            lonDegSub = match.5
            lonMinSub = match.6
        } else {
            let trailingPattern = /^\s*([+-]?\d+)\s*°\s*(\d+(?:\.\d+)?)\s*['’′]\s*([NSEWnsew])?\s*(?:[,;]\s*|\s+)([+-]?\d+)\s*°\s*(\d+(?:\.\d+)?)\s*['’′]\s*([NSEWnsew])?\s*$/
            guard let match = input.firstMatch(of: trailingPattern) else { return nil }
            latDegSub = match.1
            latMinSub = match.2
            latDir = match.3.map(String.init)
            lonDegSub = match.4
            lonMinSub = match.5
            lonDir = match.6.map(String.init)
        }

        guard let latDeg = Int(latDegSub),
              let latMin = Double(latMinSub),
              let lat = ddmToDecimal(
                  degrees: latDeg,
                  isNegative: latDegSub.hasPrefix("-"),
                  minutes: latMin,
                  direction: latDir,
                  axis: .latitude
              ) else { return nil }

        guard let lonDeg = Int(lonDegSub),
              let lonMin = Double(lonMinSub),
              let lon = ddmToDecimal(
                  degrees: lonDeg,
                  isNegative: lonDegSub.hasPrefix("-"),
                  minutes: lonMin,
                  direction: lonDir,
                  axis: .longitude
              ) else { return nil }

        return validate(latitude: lat, longitude: lon)
    }

    // MARK: - Helpers

    private enum CoordinateAxis {
        case latitude
        case longitude

        var positiveHemisphere: String { self == .latitude ? "N" : "E" }
        var negativeHemisphere: String { self == .latitude ? "S" : "W" }
    }

    private static func hemisphereLeads(_ input: String) -> Bool {
        guard let first = input.first else { return false }
        return "NSEWnsew".contains(first)
    }

    private static func applySignAndHemisphere(
        magnitude: Double,
        isNegative: Bool,
        direction: String?,
        axis: CoordinateAxis
    ) -> Double? {
        if let dir = direction?.uppercased() {
            if dir == axis.positiveHemisphere {
                guard !isNegative else { return nil }
                return magnitude
            } else if dir == axis.negativeHemisphere {
                return -magnitude
            } else {
                return nil
            }
        }
        return isNegative ? -magnitude : magnitude
    }

    private static func dmsToDecimal(
        degrees: Int,
        isNegative: Bool,
        minutes: Int,
        seconds: Double,
        direction: String?,
        axis: CoordinateAxis
    ) -> Double? {
        guard minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 else { return nil }
        let magnitude = Double(degrees.magnitude) + Double(minutes) / 60.0 + seconds / 3600.0
        return applySignAndHemisphere(magnitude: magnitude, isNegative: isNegative, direction: direction, axis: axis)
    }

    private static func ddmToDecimal(
        degrees: Int,
        isNegative: Bool,
        minutes: Double,
        direction: String?,
        axis: CoordinateAxis
    ) -> Double? {
        guard minutes >= 0, minutes < 60 else { return nil }
        let magnitude = Double(degrees.magnitude) + minutes / 60.0
        return applySignAndHemisphere(magnitude: magnitude, isNegative: isNegative, direction: direction, axis: axis)
    }

    private static func validate(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double)? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        return (latitude, longitude)
    }

    // MARK: - Formatting

    private static func formatDD(latitude: Double, longitude: Double) -> String {
        String(format: "%.6f, %.6f", latitude, longitude)
    }

    private static func formatDMS(latitude: Double, longitude: Double) -> String {
        let latDir = latitude >= 0 ? "N" : "S"
        let lonDir = longitude >= 0 ? "E" : "W"
        let latDMS = decimalToDMS(abs(latitude))
        let lonDMS = decimalToDMS(abs(longitude))
        return "\(latDMS.degrees)°\(latDMS.minutes)'\(String(format: "%.1f", latDMS.seconds))\"\(latDir) \(lonDMS.degrees)°\(lonDMS.minutes)'\(String(format: "%.1f", lonDMS.seconds))\"\(lonDir)"
    }

    private static func formatDDM(latitude: Double, longitude: Double) -> String {
        let latDir = latitude >= 0 ? "N" : "S"
        let lonDir = longitude >= 0 ? "E" : "W"
        let latDDM = decimalToDDM(abs(latitude))
        let lonDDM = decimalToDDM(abs(longitude))
        return "\(latDDM.degrees)°\(String(format: "%.3f", latDDM.minutes))'\(latDir) \(lonDDM.degrees)°\(String(format: "%.3f", lonDDM.minutes))'\(lonDir)"
    }

    /// Rounds to the printed precision (0.1") before splitting, so 59.96" carries into
    /// the next minute instead of printing as 60.0".
    private static func decimalToDMS(_ decimal: Double) -> (degrees: Int, minutes: Int, seconds: Double) {
        let tenths = Int((abs(decimal) * 36_000).rounded())
        let degrees = tenths / 36_000
        let minutes = (tenths % 36_000) / 600
        let seconds = Double(tenths % 600) / 10
        return (degrees, minutes, seconds)
    }

    /// Rounds to the printed precision (0.001') before splitting, so 59.9996' never prints as 60.000'.
    private static func decimalToDDM(_ decimal: Double) -> (degrees: Int, minutes: Double) {
        let thousandths = Int((abs(decimal) * 60_000).rounded())
        let degrees = thousandths / 60_000
        let minutes = Double(thousandths % 60_000) / 1_000
        return (degrees, minutes)
    }
}
