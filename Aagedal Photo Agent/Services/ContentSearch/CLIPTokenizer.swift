import Foundation

/// OpenAI CLIP's byte-level BPE tokenizer (`SimpleTokenizer`, also used by open_clip and
/// MobileCLIP), rebuilt from the published `merges.txt` alone: the vocabulary is derived exactly
/// as the reference implementation derives it, so no separate vocab file is needed.
nonisolated struct CLIPTokenizer: Sendable {
    static let contextLength = 77
    static let mergeCount = 49_152 - 256 - 2

    enum LoadError: LocalizedError {
        case malformedMerges

        var errorDescription: String? {
            String(localized: "The content search tokenizer data is damaged. Remove and download the content search model again.")
        }
    }

    private struct Pair: Hashable, Sendable {
        let first: String
        let second: String
    }

    private let ranks: [Pair: Int]
    private let encoder: [String: Int]
    private let byteEncoder: [String]
    let startToken: Int
    let endToken: Int

    init(mergesURL: URL) throws {
        try self.init(mergesText: String(contentsOf: mergesURL, encoding: .utf8))
    }

    init(mergesText: String) throws {
        // The first line is a `#version` header; the reference keeps exactly `mergeCount` merges.
        let lines = mergesText.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count > Self.mergeCount else { throw LoadError.malformedMerges }
        let (byteEncoder, orderedSymbols) = Self.bytesToUnicode()
        var vocabulary = orderedSymbols
        vocabulary += orderedSymbols.map { $0 + "</w>" }
        var ranks: [Pair: Int] = [:]
        ranks.reserveCapacity(Self.mergeCount)
        for (rank, line) in lines[1...Self.mergeCount].enumerated() {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { throw LoadError.malformedMerges }
            let pair = Pair(first: String(parts[0]), second: String(parts[1]))
            ranks[pair] = rank
            vocabulary.append(pair.first + pair.second)
        }
        vocabulary += ["<|startoftext|>", "<|endoftext|>"]
        var encoder: [String: Int] = [:]
        encoder.reserveCapacity(vocabulary.count)
        for (index, token) in vocabulary.enumerated() {
            encoder[token] = index
        }
        self.ranks = ranks
        self.encoder = encoder
        self.byteEncoder = byteEncoder
        self.startToken = encoder["<|startoftext|>"]!
        self.endToken = encoder["<|endoftext|>"]!
    }

    /// GPT-2's reversible byte → printable-character table, indexed by byte, plus its symbols in
    /// the reference's dictionary insertion order (printable bytes first), which fixes the ids.
    private static func bytesToUnicode() -> (table: [String], ordered: [String]) {
        var bytes = Array(33...126) + Array(161...172) + Array(174...255)
        var characters = bytes
        var extra = 0
        for byte in 0..<256 where !bytes.contains(byte) {
            bytes.append(byte)
            characters.append(256 + extra)
            extra += 1
        }
        var table = [String](repeating: "", count: 256)
        var ordered: [String] = []
        ordered.reserveCapacity(256)
        for (byte, character) in zip(bytes, characters) {
            let symbol = String(Character(Unicode.Scalar(UInt32(character))!))
            table[byte] = symbol
            ordered.append(symbol)
        }
        return (table, ordered)
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#,
        options: [.caseInsensitive]
    )

    /// BPE token ids for `text`, without start/end markers.
    func encode(_ text: String) -> [Int] {
        let cleaned = Self.clean(text)
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        var ids: [Int] = []
        for match in Self.pattern.matches(in: cleaned, range: range) {
            guard let tokenRange = Range(match.range, in: cleaned) else { continue }
            let token = cleaned[tokenRange].utf8.map { byteEncoder[Int($0)] }.joined()
            for piece in bpe(token) {
                if let id = encoder[piece] { ids.append(id) }
            }
        }
        return ids
    }

    /// `contextLength` ids: start marker, tokens (truncated so the end marker always fits),
    /// end marker, zero padding — open_clip's `tokenize` layout.
    func encodeFull(_ text: String) -> [Int32] {
        var tokens = encode(text)
        if tokens.count > Self.contextLength - 2 {
            tokens.removeLast(tokens.count - (Self.contextLength - 2))
        }
        var full = [Int32](repeating: 0, count: Self.contextLength)
        full[0] = Int32(startToken)
        for (index, token) in tokens.enumerated() {
            full[index + 1] = Int32(token)
        }
        full[tokens.count + 1] = Int32(endToken)
        return full
    }

    /// The reference's `basic_clean` + `whitespace_clean` + lowercasing (ftfy's mojibake repair
    /// aside — queries are typed, not decoded from mis-labelled bytes).
    static func clean(_ text: String) -> String {
        var value = text
        for _ in 0..<2 {
            value = value.replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
        }
        value = value.precomposedStringWithCanonicalMapping
        return value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private func bpe(_ token: String) -> [String] {
        var word = token.map(String.init)
        guard !word.isEmpty else { return [] }
        word[word.count - 1] += "</w>"
        while word.count > 1 {
            var best: (rank: Int, index: Int)?
            for index in 0..<(word.count - 1) {
                if let rank = ranks[Pair(first: word[index], second: word[index + 1])],
                   rank < (best?.rank ?? .max) {
                    best = (rank, index)
                }
            }
            guard let best else { break }
            let first = word[best.index]
            let second = word[best.index + 1]
            // Merge every occurrence of the winning pair, left to right, like the reference.
            var merged: [String] = []
            merged.reserveCapacity(word.count)
            var index = 0
            while index < word.count {
                if index < word.count - 1, word[index] == first, word[index + 1] == second {
                    merged.append(first + second)
                    index += 2
                } else {
                    merged.append(word[index])
                    index += 1
                }
            }
            word = merged
        }
        return word
    }
}
