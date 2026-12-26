import Foundation

/// Decodes user-supplied text files (code replacements, approved keyword lists,
/// structured keyword trees, etc.) without misinterpreting BOM-less Windows-1252 /
/// ISO-8859-1 files as UTF-16.
nonisolated enum TextDataDecoder {
    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .windowsCP1252) { return text }
        return String(data: data, encoding: .isoLatin1)
    }
}
