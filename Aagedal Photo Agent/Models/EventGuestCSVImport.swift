import Foundation

/// Guest lists pasted as a table (CSV, semicolon- or tab-separated, e.g. copied from a
/// spreadsheet): split into columns, guess what each column holds from its header, and turn the
/// rows into candidates for `EventGuestBulkAdd`. The user can change every column's meaning.
nonisolated enum EventGuestCSVImport {
    enum Column: String, CaseIterable, Sendable {
        case ignore, name, firstName, lastName, role, affiliation, category, note

        var displayName: String {
            switch self {
            case .ignore: String(localized: "Ignore", comment: "CSV column mapping: don't import this column")
            case .name: String(localized: "Name", comment: "CSV column mapping")
            case .firstName: String(localized: "First Name", comment: "CSV column mapping")
            case .lastName: String(localized: "Last Name", comment: "CSV column mapping")
            case .role: String(localized: "Role", comment: "CSV column mapping")
            case .affiliation: String(localized: "Affiliation", comment: "CSV column mapping")
            case .category: String(localized: "Category", comment: "CSV column mapping")
            case .note: String(localized: "Note", comment: "CSV column mapping")
            }
        }
    }

    struct Table: Equatable, Sendable {
        let delimiter: Character
        let rows: [[String]]
        var columnCount: Int { rows.map(\.count).max() ?? 0 }
    }

    /// Splits `text` into a table when it looks like one: at least two lines that split into the
    /// same number (≥ 2) of columns with one delimiter. nil for a plain list.
    static func table(from text: String) -> Table? {
        let lines = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2 else { return nil }
        var best: Table?
        var bestScore = 0
        for delimiter in ["\t", ";", ","] as [Character] {
            let rows = lines.map { splitRow($0, delimiter: delimiter) }
            let counts = rows.map(\.count)
            guard let first = counts.first, first >= 2 else { continue }
            let consistent = counts.filter { $0 == first }.count
            // Most rows must agree; a delimiter inside names (commas) rarely does.
            guard consistent * 10 >= rows.count * 8 else { continue }
            let score = consistent * first
            if score > bestScore {
                bestScore = score
                best = Table(delimiter: delimiter, rows: rows)
            }
        }
        return best
    }

    /// One CSV row, honouring double quotes ("Hansen, Per" stays one field; "" is a quote).
    static func splitRow(_ line: String, delimiter: Character) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = Array(line).makeIterator()
        var pending: Character? = nil
        while let char = pending ?? iterator.next() {
            pending = nil
            if inQuotes {
                if char == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" {
                            current.append("\"")
                        } else {
                            inQuotes = false
                            pending = next
                        }
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(char)
                }
            } else if char == "\"" && current.trimmingCharacters(in: .whitespaces).isEmpty {
                current = ""
                inQuotes = true
            } else if char == delimiter {
                fields.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(char)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields
    }

    private static let headerWords: [Column: [String]] = [
        .name: ["name", "full name", "guest", "navn", "fullt navn", "gjest", "nom", "nombre", "姓名", "名字", "gast"],
        .firstName: ["first name", "firstname", "given name", "fornavn", "prénom", "prenom", "vorname"],
        .lastName: ["last name", "lastname", "surname", "family name", "etternavn", "nom de famille", "apellido", "nachname"],
        .role: ["role", "title", "rolle", "tittel", "funksjon", "rôle", "titre", "rol", "título", "titel", "角色", "职务"],
        .affiliation: ["affiliation", "organisation", "organization", "company", "film", "party", "parti",
                       "firma", "selskap", "organisasjon", "société", "empresa", "organización", "partei", "单位"],
        .category: ["category", "kategori", "catégorie", "categoría", "kategorie", "类别", "group", "gruppe"],
        .note: ["note", "notes", "comment", "merknad", "notat", "kommentar", "remarque", "nota", "notiz", "备注"],
    ]

    /// What a header cell names, or nil when it isn't a known header.
    static func column(forHeader header: String) -> Column? {
        let key = header.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard !key.isEmpty else { return nil }
        for column in Column.allCases where column != .ignore {
            let words = (headerWords[column] ?? [])
                .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            if words.contains(key) { return column }
        }
        return nil
    }

    /// True when the first row names at least one known column (so it's a header, not a guest).
    static func hasHeaderRow(_ table: Table) -> Bool {
        guard let first = table.rows.first else { return false }
        return first.contains { column(forHeader: $0) != nil }
    }

    /// A first guess per column: from the header when there is one, otherwise Name, Role,
    /// Affiliation in order like the plain-list format.
    static func suggestedMapping(for table: Table, hasHeader: Bool) -> [Column] {
        let count = table.columnCount
        if hasHeader, let header = table.rows.first {
            var used = Set<Column>()
            return (0..<count).map { index in
                guard index < header.count, let column = column(forHeader: header[index]),
                      used.insert(column).inserted else { return .ignore }
                return column
            }
        }
        let defaults: [Column] = [.name, .role, .affiliation]
        return (0..<count).map { $0 < defaults.count ? defaults[$0] : .ignore }
    }

    static func candidates(from table: Table, mapping: [Column], hasHeader: Bool) -> [EventGuestCandidate] {
        let body = hasHeader ? Array(table.rows.dropFirst()) : table.rows
        return body.compactMap { row in
            func value(_ column: Column) -> String? {
                let parts = mapping.enumerated()
                    .filter { $0.element == column && $0.offset < row.count }
                    .map { row[$0.offset].trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return parts.isEmpty ? nil : parts.joined(separator: ", ")
            }
            var name = value(.name) ?? ""
            if name.isEmpty {
                name = [value(.firstName), value(.lastName)].compactMap { $0 }.joined(separator: " ")
            }
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return EventGuestCandidate(
                name: name,
                role: value(.role),
                affiliation: value(.affiliation),
                category: value(.category),
                note: value(.note)
            )
        }
    }
}
