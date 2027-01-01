import Foundation
import ImageIO
import SwiftMediaMetadata

/// Production typed parsing of captured bytes. This shared adapter never reopens a
/// carrier, and its result describes the captured revisions, not current write authority.
nonisolated enum MCPMetadataSnapshotReader {
    struct Result: Sendable {
        let target: MCPAuthorizedTarget
        let resolution: EffectiveMetadataResolver.Resolution
        let sourceRevision: String
        let xmpSidecarRevision: String
        let appSidecarRevision: String
        var preservationSnapshot: MetadataPreservationSnapshot? = nil

        /// A bounded historical read, not publication authorization or a mutation plan.
        /// Nulls make absent scalar values explicit; ordered arrays and explicit clears
        /// retain the production model's semantics. Never truncate a metadata record.
        func protocolValue() throws -> MCPJSONValue {
            let encoded = try JSONEncoder().encode(resolution.metadata)
            guard let metadata = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                  var fields = MCPEditorialFieldCatalog.read(from: ["metadata": metadata]) else {
                throw ReadError.outputLimitExceeded
            }
            for key in MCPEditorialFieldCatalog.fieldKeys where fields[key] == nil {
                fields[key] = .null
            }
            guard Set(resolution.fieldCarriers.keys) == MCPEditorialFieldCatalog.fieldKeys else {
                throw ReadError.incompleteProvenance
            }
            let value = MCPJSONValue.object([
                "schemaVersion": .integer(1),
                "canonicalPath": .string(target.url.path),
                "rootID": .string(target.rootID.uuidString.lowercased()),
                "sourceRevision": .string(sourceRevision),
                "xmpSidecarRevision": .string(xmpSidecarRevision),
                "appSidecarRevision": .string(appSidecarRevision),
                "fields": .object(fields),
                "fieldScope": .string("effective-editorial-metadata"),
                "effectiveIPTCResolved": .bool(true),
                // Selection provenance includes absent values and explicit clears. It does
                // not claim authorship, authenticity, or that a field was physically present.
                "fieldCarriers": .object(resolution.fieldCarriers.mapValues { .string($0.rawValue) }),
                "descriptiveRecordCarrier": .string(resolution.descriptiveCarrier.rawValue),
                "hasPendingChanges": .bool(resolution.hasPendingChanges),
                "hasXMPConflict": .bool(resolution.hasXMPConflict),
            ])
            guard try JSONEncoder().encode(value).count <= MCPServerConstants.maximumToolResultBytes else {
                throw ReadError.outputLimitExceeded
            }
            return value
        }
    }

    enum ReadError: Error {
        case invalidAppSidecar
        case outputLimitExceeded
        case incompleteProvenance
    }

    /// The production read boundary: serialization completes before the facade revalidates
    /// the retained carriers and authority. The returned revisions are not write permission.
    static func inspectPhoto(path: String, facade: MCPAutomationFacade) throws -> MCPJSONValue {
        try facade.withPhotoSnapshot(path: path) { snapshot in
            try read(snapshot).protocolValue()
        }
    }

    static func read(_ snapshot: MCPPhotoCarrierSnapshot, includePreservation: Bool = false) throws -> Result {
        // Match the production URL reader's TIFF/RAW disambiguation without a URL read.
        let extensionHint = FormatDetector.detectFromExtension(snapshot.target.url.pathExtension)
        var format = FormatDetector.detect(snapshot.sourceBytes) ?? extensionHint
        if format == .tiff,
           ["raw", "cr2", "nef", "nrw", "arw", "dng", "orf", "pef", "srw"].contains(
               snapshot.target.url.pathExtension.lowercased()) {
            format = extensionHint
        }
        guard let format else { throw MetadataError.unsupportedFormat }
        let source = try ImageMetadata.read(from: snapshot.sourceBytes, format: format)
        var dictionary = source.asMetadataDict()
        // Use the same header fallback as interactive reads, from captured bytes only.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let image = CGImageSourceCreateWithData(snapshot.sourceBytes as CFData, options)
        let properties = image.flatMap {
            CGImageSourceCopyPropertiesAtIndex($0, 0, options) as? [CFString: Any]
        }
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue
        let aspect: Double?
        if let width, let height, width.isFinite, height.isFinite, width > 0, height > 0 {
            aspect = width / height
            if dictionary[MetadataDictKey.imageWidth] == nil || dictionary[MetadataDictKey.imageHeight] == nil {
                dictionary[MetadataDictKey.imageWidth] = width
                dictionary[MetadataDictKey.imageHeight] = height
            }
        } else {
            aspect = nil
        }
        let embedded = iptcMetadataFromDict(dictionary)
        let xmp = try snapshot.xmpBytes.map { bytes in
            guard validXMPDocument(bytes) else {
                throw EffectiveMetadataResolver.ReadError.incompleteXMP
            }
            guard let parsed = XMPMetadataReader.read(bytes, imageAspect: { aspect }) else {
                throw EffectiveMetadataResolver.ReadError.incompleteXMP
            }
            return parsed
        }
        let app = try snapshot.appSidecarBytes.map { bytes in
            // Unknown pending state must not silently become a saved record.
            struct Header: Decodable {
                let schemaVersion: Int?
                let version: Int?
                let pendingChanges: Bool
                let metadata: [String: MCPJSONValue]
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let header = try decoder.decode(Header.self, from: bytes)
            guard (header.schemaVersion ?? header.version) == MetadataSidecar.currentSchemaVersion else {
                throw ReadError.invalidAppSidecar
            }
            let record = try decoder.decode(MetadataSidecar.self, from: bytes)
            guard record.sourceFile == snapshot.target.url.lastPathComponent else {
                throw ReadError.invalidAppSidecar
            }
            return record
        }
        let verdict = xmp.map {
            SidecarReconciliation.verdict(imageModificationDate: snapshot.sourceModificationDate,
                sidecarModificationDate: snapshot.xmpModificationDate, embedded: embedded, sidecar: $0)
        }
        return Result(target: snapshot.target, resolution: try EffectiveMetadataResolver.resolve(embedded: embedded,
            xmpMetadata: xmp, appSidecar: app, reconciliationVerdict: verdict,
            isRaw: MCPPhotoFormatCatalog.rawExtensions.contains(snapshot.target.url.pathExtension.lowercased())),
            sourceRevision: snapshot.sourceRevision, xmpSidecarRevision: snapshot.xmpSidecarRevision,
            appSidecarRevision: snapshot.appSidecarRevision,
            preservationSnapshot: includePreservation
                ? MetadataPreservationSnapshotBuilder.makeSnapshot(from: source, policy: .exactCopy) : nil)
    }

    /// The production XMP tokenizer tolerates empty/truncated XML. Effective automation
    /// reads require a complete RDF document before treating any values as authoritative.
    private static func validXMPDocument(_ bytes: Data) -> Bool {
        StrictXMPDocumentValidator.isCompleteRDFDocument(bytes)
    }
}

/// Strict well-formedness check for an XMP packet, in pure Swift.
///
/// Foundation's `XMLParser`/`XMLDocument` wrap libxml2, whose process-global state races other
/// in-process libxml2 users (notably ImageIO's XMP parsing on decode threads) and surfaces as
/// `EXC_BAD_ACCESS` in unrelated code. The app dropped NSXML for that reason; this validator
/// gives callers that need "complete and well-formed, with an `rdf:RDF` element" the same
/// verdict without touching libxml2. It accepts exactly one root element, balanced and
/// correctly nested tags, quoted and unique attributes, comments, CDATA, processing
/// instructions and character/entity references; it rejects any `<!DOCTYPE>`/`<!ENTITY>`,
/// nesting deeper than `maxDepth`, and text outside the root.
nonisolated enum StrictXMPDocumentValidator {
    static let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    static let maxDepth = 64

    static func isCompleteRDFDocument(_ bytes: Data) -> Bool {
        guard var xml = String(data: bytes, encoding: .utf8), !xml.contains("<!DOCTYPE") else { return false }
        // Match the production reader's support for packet padding and trailing NULs.
        if let end = xml.range(of: "<?xpacket end="),
           let close = xml.range(of: "?>", range: end.upperBound..<xml.endIndex) {
            xml = String(xml[..<close.upperBound])
        } else {
            while xml.last == "\0" { xml.removeLast() }
        }
        var scanner = Scanner(Array(xml.utf8))
        return scanner.validate()
    }

    private struct Scanner {
        let b: [UInt8]
        var i = 0
        /// Open elements: qualified name plus the namespace bindings each one declared.
        var stack: [(name: ArraySlice<UInt8>, bindings: [String: String])] = []
        var rootCount = 0
        var hasRDF = false

        init(_ bytes: [UInt8]) { b = bytes }

        mutating func validate() -> Bool {
            // A UTF-8 byte-order mark may precede the document.
            if b.starts(with: [0xEF, 0xBB, 0xBF]) { i = 3 }
            while i < b.count {
                if b[i] == UInt8(ascii: "<") {
                    guard markup() else { return false }
                } else {
                    guard text() else { return false }
                }
            }
            return stack.isEmpty && rootCount == 1 && hasRDF
        }

        // MARK: Text

        private mutating func text() -> Bool {
            let outsideRoot = stack.isEmpty
            while i < b.count, b[i] != UInt8(ascii: "<") {
                let c = b[i]
                if c == UInt8(ascii: "&") {
                    guard reference() else { return false }
                    if outsideRoot { return false }
                    continue
                }
                if outsideRoot, !Self.isSpace(c) { return false }
                i += 1
            }
            return true
        }

        /// `&name;` or `&#123;` / `&#x7B;`.
        private mutating func reference() -> Bool {
            i += 1
            let start = i
            if i < b.count, b[i] == UInt8(ascii: "#") {
                i += 1
                let hex = i < b.count && b[i] == UInt8(ascii: "x")
                if hex { i += 1 }
                let digitsStart = i
                while i < b.count, hex ? Self.isHexDigit(b[i]) : Self.isDigit(b[i]) { i += 1 }
                guard i > digitsStart, i < b.count, b[i] == UInt8(ascii: ";") else { return false }
            } else {
                while i < b.count, Self.isNameByte(b[i]) { i += 1 }
                guard i > start, i < b.count, b[i] == UInt8(ascii: ";") else { return false }
                let name = String(decoding: b[start..<i], as: UTF8.self)
                guard ["lt", "gt", "amp", "quot", "apos"].contains(name) else { return false }
            }
            i += 1
            return true
        }

        // MARK: Markup

        private mutating func markup() -> Bool {
            if has("<?") { return skip(past: "?>", from: i + 2) }
            if has("<!--") { return skip(past: "-->", from: i + 4) }
            if has("<![CDATA[") {
                guard !stack.isEmpty else { return false }
                return skip(past: "]]>", from: i + 9)
            }
            if has("<!") { return false }  // DOCTYPE / ENTITY declarations are never accepted.
            if has("</") { return endTag() }
            return startTag()
        }

        private mutating func startTag() -> Bool {
            i += 1
            let name = readName()
            guard !name.isEmpty else { return false }
            var attributes: [ArraySlice<UInt8>: String] = [:]
            var selfClosing = false
            while true {
                let hadSpace = skipSpace()
                guard i < b.count else { return false }
                if b[i] == UInt8(ascii: ">") { i += 1; break }
                if has("/>") { i += 2; selfClosing = true; break }
                guard hadSpace else { return false }
                let attrName = readName()
                guard !attrName.isEmpty else { return false }
                skipSpace()
                guard i < b.count, b[i] == UInt8(ascii: "=") else { return false }
                i += 1
                skipSpace()
                guard let value = attributeValue(), attributes.updateValue(value, forKey: attrName) == nil else {
                    return false
                }
            }
            if stack.isEmpty {
                rootCount += 1
                guard rootCount == 1 else { return false }
            }
            var bindings: [String: String] = [:]
            for (attrName, value) in attributes {
                let qName = String(decoding: attrName, as: UTF8.self)
                if qName == "xmlns" {
                    bindings[""] = value
                } else if qName.hasPrefix("xmlns:") {
                    bindings[String(qName.dropFirst(6))] = value
                }
            }
            stack.append((name, bindings))
            guard stack.count <= maxDepth else { return false }
            let qName = String(decoding: name, as: UTF8.self)
            let (prefix, local) = Self.split(qName)
            if local == "RDF", namespace(for: prefix) == rdfNamespace { hasRDF = true }
            if selfClosing { stack.removeLast() }
            return true
        }

        private mutating func endTag() -> Bool {
            i += 2
            let name = readName()
            skipSpace()
            guard i < b.count, b[i] == UInt8(ascii: ">"), let open = stack.last, open.name == name else {
                return false
            }
            i += 1
            stack.removeLast()
            return true
        }

        private mutating func attributeValue() -> String? {
            guard i < b.count, b[i] == UInt8(ascii: "\"") || b[i] == UInt8(ascii: "'") else { return nil }
            let quote = b[i]
            i += 1
            let start = i
            while i < b.count, b[i] != quote {
                if b[i] == UInt8(ascii: "<") { return nil }
                if b[i] == UInt8(ascii: "&") {
                    guard reference() else { return nil }
                    continue
                }
                i += 1
            }
            guard i < b.count else { return nil }
            let value = String(decoding: b[start..<i], as: UTF8.self)
            i += 1
            return value
        }

        private func namespace(for prefix: String) -> String? {
            for element in stack.reversed() {
                if let uri = element.bindings[prefix] { return uri }
            }
            return nil
        }

        // MARK: Lexing helpers

        private func has(_ literal: StaticString) -> Bool {
            let count = literal.utf8CodeUnitCount
            guard i + count <= b.count else { return false }
            return literal.withUTF8Buffer { buffer in
                for offset in 0..<count where b[i + offset] != buffer[offset] { return false }
                return true
            }
        }

        private mutating func skip(past literal: StaticString, from start: Int) -> Bool {
            i = start
            while i < b.count {
                if has(literal) {
                    i += literal.utf8CodeUnitCount
                    return true
                }
                i += 1
            }
            return false
        }

        private mutating func readName() -> ArraySlice<UInt8> {
            let start = i
            while i < b.count, Self.isNameByte(b[i]) || b[i] == UInt8(ascii: ":") { i += 1 }
            return b[start..<i]
        }

        @discardableResult
        private mutating func skipSpace() -> Bool {
            let start = i
            while i < b.count, Self.isSpace(b[i]) { i += 1 }
            return i > start
        }

        private static func split(_ qName: String) -> (prefix: String, local: String) {
            guard let colon = qName.firstIndex(of: ":") else { return ("", qName) }
            return (String(qName[..<colon]), String(qName[qName.index(after: colon)...]))
        }

        private static func isSpace(_ c: UInt8) -> Bool {
            c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D
        }

        private static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }

        private static func isHexDigit(_ c: UInt8) -> Bool {
            isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
        }

        /// Name characters: ASCII letters, digits, `-`, `.`, `_`, and any non-ASCII byte.
        private static func isNameByte(_ c: UInt8) -> Bool {
            isDigit(c) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                || c == UInt8(ascii: "-") || c == UInt8(ascii: ".") || c == UInt8(ascii: "_") || c >= 0x80
        }
    }
}
