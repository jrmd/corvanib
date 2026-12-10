import Foundation

/// CSV import/export for the dictionary: `word,heard,match_case,enabled` (plus `,kind` when snippets are present).
/// Also imports 2/3/4/5-column CSVs and legacy `heard,replacement,...` files automatically.
public extension DictionaryStore {
    func csvString() -> String {
        let rows = Self.persistable(entries)
        let includeKind = rows.contains(where: \.isSnippet)
        var lines = [includeKind ? "word,heard,match_case,enabled,kind" : "word,heard,match_case,enabled"]
        for e in rows {
            var columns = [Self.field(e.replacement), Self.field(e.heard), e.caseSensitive ? "true" : "false", e.enabled ? "true" : "false"]
            if includeKind { columns.append(e.kind.rawValue) }
            lines.append(columns.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func exportCSV(to url: URL) throws { try csvString().write(to: url, atomically: true, encoding: .utf8) }

    /// Adds new words/snippets and merges/updates existing ones. Supports `word,heard,...`, legacy `heard,replacement,...`,
    /// 2/3-column CSVs, and optional `kind` / `is_snippet` columns. Returns how many rows were applied.
    @discardableResult
    func importCSV(from url: URL) throws -> Int {
        let rows = Self.parse(try String(contentsOf: url, encoding: .utf8))
        var applied = 0
        var wordFirst = false
        var startIndex = 0
        var matchCaseColumn: Int? = 2
        var enabledColumn: Int? = 3
        var kindColumn: Int? = 4

        if let header = rows.first?.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }), let first = header.first {
            if first == "word" || first == "replacement" || first == "expansion" {
                wordFirst = true
                startIndex = 1
            } else if first == "heard" || first == "trigger" {
                wordFirst = false
                startIndex = 1
            }
            if startIndex == 1 {
                matchCaseColumn = header.firstIndex(where: { $0 == "match_case" || $0 == "case_sensitive" })
                enabledColumn = header.firstIndex(where: { $0 == "enabled" || $0 == "on" })
                kindColumn = header.firstIndex(where: { $0 == "kind" || $0 == "type" || $0 == "is_snippet" || $0 == "snippet" })
            }
        }
        batching {
            for row in rows.dropFirst(startIndex) {
                guard row.count >= 2 else { continue }
                let kind: DictionaryEntry.Kind
                if let col = kindColumn, row.count > col {
                    kind = Self.parseKind(row[col])
                } else {
                    kind = .spelling
                }
                let rawReplacement = wordFirst ? row[0] : row[1]
                let replacement = kind == .snippet ? rawReplacement : rawReplacement.trimmingCharacters(in: .whitespaces)
                let heard = (wordFirst ? row[1] : row[0]).trimmingCharacters(in: .whitespaces)
                guard !heard.isEmpty || !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let match = matchCaseColumn.flatMap { row.count > $0 ? Self.truthy(row[$0], default: false) : nil } ?? false
                let on = enabledColumn.flatMap { row.count > $0 ? Self.truthy(row[$0], default: true) : nil } ?? true
                if kind == .snippet {
                    if !heard.isEmpty,
                       var existing = entries.first(where: { $0.kind == .snippet && $0.heard.caseInsensitiveCompare(heard) == .orderedSame }) {
                        existing.replacement = replacement; existing.caseSensitive = match; existing.enabled = on; update(existing)
                    } else {
                        add(DictionaryEntry(heard: heard, replacement: replacement, caseSensitive: match, enabled: on, kind: .snippet))
                    }
                } else if wordFirst, !replacement.isEmpty,
                          var existing = entries.first(where: { $0.kind == .spelling && $0.replacement.caseInsensitiveCompare(replacement) == .orderedSame }) {
                    existing.mergeVariations(from: heard)
                    existing.replacement = replacement; existing.caseSensitive = match; existing.enabled = on; update(existing)
                } else if !heard.isEmpty,
                          var existing = entries.first(where: { $0.kind == .spelling && $0.heard.caseInsensitiveCompare(heard) == .orderedSame }) {
                    existing.replacement = replacement; existing.caseSensitive = match; existing.enabled = on; update(existing)
                } else {
                    add(DictionaryEntry(heard: heard, replacement: replacement, caseSensitive: match, enabled: on, kind: .spelling))
                }
                applied += 1
            }
        }
        return applied
    }

    private static func parseKind(_ value: String) -> DictionaryEntry.Kind {
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "snippet", "true", "1", "yes", "y", "on": .snippet
        default: .spelling
        }
    }

    private static func truthy(_ value: String, default fallback: Bool) -> Bool {
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "1", "yes", "y", "on": true
        case "false", "0", "no", "n", "off": false
        default: fallback
        }
    }

    private static func field(_ value: String) -> String {
        value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
    }

    /// Minimal RFC 4180 parser (quoted fields, escaped quotes, CRLF).
    static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
        var iterator = text.makeIterator(), pending: Character?
        func next() -> Character? { if let p = pending { pending = nil; return p }; return iterator.next() }
        while let c = next() {
            if quoted {
                if c == "\"" { if let n = next() { if n == "\"" { field.append("\"") } else { quoted = false; pending = n } } else { quoted = false } }
                else { field.append(c) }
            } else if c == "\"" { quoted = true }
            else if c == "," { row.append(field); field = "" }
            else if c == "\n" || c == "\r\n" || c == "\r" {
                row.append(field); field = ""
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []
            } else { field.append(c) }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }
}
