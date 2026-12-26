import Foundation
import os

/// Thread-safe, cached POSIX `DateFormatter` / `ISO8601DateFormatter` utilities so hot paths
/// (folder scans, batch renames, template interpolation, SwiftUI rendering) avoid allocating
/// formatters per item or formatting EXIF/folder timestamps with non-Gregorian user calendars.
nonisolated enum POSIXDateFormatters {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let gregorianCalendar = Calendar(identifier: .gregorian)
    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!

    private static let exifFileModifyFormatter: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.locale = posixLocale
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ssZ"
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    private static let isoDateOnlyFormatter: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.locale = posixLocale
        formatter.calendar = gregorianCalendar
        formatter.dateFormat = "yyyy-MM-dd"
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    private static let mediumDateFormatter: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    private struct CustomFormatKey: Hashable {
        let format: String
        let timeZoneIdentifier: String?
        let gregorian: Bool
    }

    private static let customFormatters = OSAllocatedUnfairLock<[CustomFormatKey: DateFormatter]>(initialState: [:])
    private static let maxCachedCustomFormatters = 64

    private struct MetadataDateParsers: @unchecked Sendable {
        let isoFractional: ISO8601DateFormatter
        let isoStandard: ISO8601DateFormatter
        let utcFormatter: DateFormatter
        let localFormatter: DateFormatter
    }

    private static let metadataDateParsers: OSAllocatedUnfairLock<MetadataDateParsers> = {
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        let utcFormatter = DateFormatter()
        utcFormatter.locale = posixLocale
        utcFormatter.timeZone = utcTimeZone

        let localFormatter = DateFormatter()
        localFormatter.locale = posixLocale

        return OSAllocatedUnfairLock(initialState: MetadataDateParsers(
            isoFractional: isoFractional,
            isoStandard: isoStandard,
            utcFormatter: utcFormatter,
            localFormatter: localFormatter
        ))
    }()

    private static let metadataUTCFormats = [
        "yyyy:MM:dd HH:mm:ss.SSS'Z'",
        "yyyy:MM:dd HH:mm:ss'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
        "yyyy-MM-dd HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd HH:mm:ss'Z'",
    ]

    private static let metadataLocalFormats = [
        "yyyy:MM:dd HH:mm:ss.SSSxxx",
        "yyyy:MM:dd HH:mm:ssxxx",
        "yyyy:MM:dd HH:mm:ss.SSS",
        "yyyy:MM:dd HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm:ss.SSSxxx",
        "yyyy-MM-dd'T'HH:mm:ssxxx",
        "yyyy-MM-dd'T'HH:mm:ss.SSS",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd HH:mm:ss.SSS",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy:MM:dd",
        "yyyy-MM-dd",
    ]

    static func formatEXIFFileModifyDate(_ date: Date) -> String {
        exifFileModifyFormatter.withLock { $0.string(from: date) }
    }

    static func formatISODateOnly(_ date: Date) -> String {
        isoDateOnlyFormatter.withLock { formatter in
            formatter.timeZone = TimeZone.autoupdatingCurrent
            return formatter.string(from: date)
        }
    }

    static func formatMediumDate(_ date: Date) -> String {
        mediumDateFormatter.withLock { formatter in
            formatter.locale = Locale.autoupdatingCurrent
            formatter.timeZone = TimeZone.autoupdatingCurrent
            return formatter.string(from: date)
        }
    }

    static func format(
        _ date: Date,
        dateFormat: String,
        timeZone: TimeZone? = nil,
        gregorian: Bool = false
    ) -> String {
        let key = CustomFormatKey(
            format: dateFormat,
            timeZoneIdentifier: timeZone?.identifier,
            gregorian: gregorian
        )
        return customFormatters.withLock { cache in
            let formatter: DateFormatter
            if let existing = cache[key] {
                formatter = existing
            } else {
                if cache.count >= maxCachedCustomFormatters {
                    cache.removeAll(keepingCapacity: true)
                }
                let created = DateFormatter()
                created.locale = posixLocale
                if gregorian {
                    created.calendar = gregorianCalendar
                }
                if let timeZone {
                    created.timeZone = timeZone
                }
                created.dateFormat = dateFormat
                cache[key] = created
                formatter = created
            }
            if timeZone == nil {
                formatter.timeZone = TimeZone.autoupdatingCurrent
            }
            return formatter.string(from: date)
        }
    }

    static func parseMetadataDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        return metadataDateParsers.withLock { parsers in
            if trimmed.hasSuffix("Z") || trimmed.hasSuffix("z") {
                if let date = parsers.isoFractional.date(from: trimmed) { return date }
                if let date = parsers.isoStandard.date(from: trimmed) { return date }
                for format in metadataUTCFormats {
                    parsers.utcFormatter.dateFormat = format
                    if let date = parsers.utcFormatter.date(from: trimmed) {
                        return date
                    }
                }
            }

            parsers.localFormatter.timeZone = TimeZone.autoupdatingCurrent
            for format in metadataLocalFormats {
                parsers.localFormatter.dateFormat = format
                if let date = parsers.localFormatter.date(from: trimmed) {
                    return date
                }
            }

            return nil
        }
    }
}
