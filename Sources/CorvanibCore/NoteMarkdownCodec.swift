import CryptoKit
import Foundation

/// Deterministic YAML-frontmatter + standard Markdown codec for Quill `NoteDocument`s.
///
/// Preserves standard Markdown body syntax verbatim (headings, bold, italic, strikethrough, inline code,
/// fenced code blocks, bullet/numbered lists, task checklists, blockquotes, horizontal rules, links) as
/// well as any unknown YAML frontmatter fields written by external editors or agents.
public enum NoteMarkdownCodec {
    private static let managedFrontmatterKeys: Set<String> = [
        "id", "title", "created", "updated", "pinned", "tags",
    ]

    // MARK: - Encode

    public static func encode(_ document: NoteDocument) -> String {
        var lines: [String] = [
            "---",
            "id: \(yamlQuoted(document.id.uuidString))",
            "title: \(yamlQuoted(document.title))",
            "created: \(formatISO8601(document.createdAt))",
            "updated: \(formatISO8601(document.updatedAt))",
        ]

        if document.isPinned {
            lines.append("pinned: true")
        }

        let cleanedTags = sanitizeTags(document.tags)
        if !cleanedTags.isEmpty {
            lines.append("tags:")
            for tag in cleanedTags {
                lines.append("  - \(yamlScalar(tag))")
            }
        }

        for extra in document.extraFrontmatterLines {
            lines.append(extra)
        }

        lines.append("---")

        let frontmatter = lines.joined(separator: "\n")
        let normalizedBody = stripSingleTrailingNewline(normalizeNewlines(document.body))
        if normalizedBody.isEmpty {
            return frontmatter + "\n"
        }
        return frontmatter + "\n\n" + normalizedBody + "\n"
    }

    // MARK: - Decode

    public static func decode(_ markdown: String, fileURL: URL? = nil) -> NoteDocument {
        let normalized = normalizeNewlines(markdown)
        var allLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if normalized.hasSuffix("\n"), allLines.last == "" {
            allLines.removeLast()
        }

        let (frontmatter, rawBodyLines) = splitFrontmatter(allLines)

        let id = frontmatter.id
            ?? fileURL.map(deterministicUUID(for:))
            ?? UUID()

        let createdAt: Date
        let updatedAt: Date
        if let fmCreated = frontmatter.createdAt, let fmUpdated = frontmatter.updatedAt {
            createdAt = fmCreated
            updatedAt = fmUpdated
        } else {
            let fileResourceValues = fileURL.flatMap {
                try? $0.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            }
            let fileModified = fileResourceValues?.contentModificationDate
            let fileCreated = fileResourceValues?.creationDate ?? fileModified
            createdAt = frontmatter.createdAt ?? fileCreated ?? Date()
            updatedAt = frontmatter.updatedAt ?? fileModified ?? createdAt
        }

        var bodyLines = rawBodyLines
        // Drop the single blank separator line between closing `---` and body content.
        if frontmatter.hasFrontmatter, bodyLines.first == "" {
            bodyLines.removeFirst()
        }

        var title: String
        if let fmTitle = frontmatter.title {
            // Frontmatter explicitly owns the title, so preserve any `# Heading` inside body verbatim.
            title = fmTitle
        } else {
            // Foreign Markdown file without frontmatter `title:`: extract a leading `# Heading` if present.
            var firstContentIdx = 0
            while firstContentIdx < bodyLines.count && bodyLines[firstContentIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                firstContentIdx += 1
            }
            if firstContentIdx < bodyLines.count, let heading = parseH1Heading(bodyLines[firstContentIdx]) {
                title = heading
                var nextIdx = firstContentIdx + 1
                if nextIdx < bodyLines.count && bodyLines[nextIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                    nextIdx += 1
                }
                bodyLines = nextIdx < bodyLines.count ? Array(bodyLines[nextIdx...]) : []
            } else if let stem = fileURL?.deletingPathExtension().lastPathComponent,
                      !stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                title = stem
            } else {
                title = NoteDocument.defaultUntitledTitle
            }
        }

        let body = bodyLines.joined(separator: "\n")

        return NoteDocument(
            id: id,
            title: title,
            body: body,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isPinned: frontmatter.isPinned,
            tags: frontmatter.tags,
            extraFrontmatterLines: frontmatter.extraLines,
            fileURL: fileURL
        )
    }

    // MARK: - Surgical Edits

    /// Updates `title` and `updated` in place while preserving unknown frontmatter fields and the Markdown body verbatim.
    public static func renameTitle(
        in markdown: String,
        newTitle: String,
        updatedAt: Date = Date()
    ) -> String {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? NoteDocument.defaultUntitledTitle : trimmed

        let normalized = normalizeNewlines(markdown)
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        if let closing = frontmatterClosingIndex(in: lines) {
            upsertTopLevelFrontmatterField(key: "title", value: yamlQuoted(resolved), in: &lines, closingIndex: closing)
            let updatedClosing = frontmatterClosingIndex(in: lines) ?? closing
            upsertTopLevelFrontmatterField(key: "updated", value: formatISO8601(updatedAt), in: &lines, closingIndex: updatedClosing)
            return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
        }

        // Foreign file without frontmatter: update leading `# Heading` if present, otherwise add frontmatter.
        var firstNonEmpty = 0
        while firstNonEmpty < lines.count && lines[firstNonEmpty].trimmingCharacters(in: .whitespaces).isEmpty {
            firstNonEmpty += 1
        }
        if firstNonEmpty < lines.count, parseH1Heading(lines[firstNonEmpty]) != nil {
            lines[firstNonEmpty] = "# \(resolved)"
            return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
        }

        var decoded = decode(markdown)
        decoded.title = resolved
        decoded.updatedAt = updatedAt
        return encode(decoded)
    }

    /// Updates `pinned` (and `updated`) in place while preserving unknown frontmatter fields and the Markdown body verbatim.
    public static func setPinned(
        in markdown: String,
        isPinned: Bool,
        updatedAt: Date = Date()
    ) -> String {
        let normalized = normalizeNewlines(markdown)
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        if let closing = frontmatterClosingIndex(in: lines) {
            if isPinned {
                upsertTopLevelFrontmatterField(key: "pinned", value: "true", in: &lines, closingIndex: closing)
            } else {
                removeTopLevelFrontmatterField(key: "pinned", in: &lines, closingIndex: closing)
            }
            let updatedClosing = frontmatterClosingIndex(in: lines) ?? closing
            upsertTopLevelFrontmatterField(key: "updated", value: formatISO8601(updatedAt), in: &lines, closingIndex: updatedClosing)
            return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
        }

        var decoded = decode(markdown)
        decoded.isPinned = isPinned
        decoded.updatedAt = updatedAt
        return encode(decoded)
    }

    /// Updates `tags` (normalized & deduplicated) and `updated` in place while preserving unknown frontmatter fields
    /// and the Markdown body verbatim.
    public static func setTags(
        in markdown: String,
        tags: [String],
        updatedAt: Date = Date()
    ) -> String {
        let normalizedTags = NoteTag.normalizeList(tags)
        let normalized = normalizeNewlines(markdown)
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        if let closing = frontmatterClosingIndex(in: lines) {
            let replacementLines: [String]
            if normalizedTags.isEmpty {
                replacementLines = []
            } else {
                replacementLines = ["tags:"] + normalizedTags.map { "  - \(yamlScalar($0))" }
            }
            replaceTopLevelFrontmatterBlock(
                key: "tags",
                replacementLines: replacementLines,
                in: &lines,
                closingIndex: closing
            )
            let updatedClosing = frontmatterClosingIndex(in: lines) ?? closing
            upsertTopLevelFrontmatterField(key: "updated", value: formatISO8601(updatedAt), in: &lines, closingIndex: updatedClosing)
            return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
        }

        var decoded = decode(markdown)
        decoded.tags = normalizedTags
        decoded.updatedAt = updatedAt
        return encode(decoded)
    }

    // MARK: - Filenames & Preview Helpers

    /// Produces a safe, readable `.md` filename from a note title.
    public static func sanitizedFilename(title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\\0*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = title
            .unicodeScalars
            .map { illegal.contains($0) ? " " : String($0) }
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        let truncated = cleaned.count > 80
            ? String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces)
            : cleaned
        let safeTitle = truncated.isEmpty ? NoteDocument.defaultUntitledTitle : truncated
        return "\(safeTitle).md"
    }

    /// Extracts a clean plain-text preview snippet from Markdown body content.
    public static func makePreview(from body: String, maxLength: Int = 160) -> String {
        let normalized = normalizeNewlines(body)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var fragments: [String] = []
        var inCodeFence = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            if trimmed.isEmpty { continue }
            if !inCodeFence && isHorizontalRule(trimmed) { continue }

            let cleanedLine = inCodeFence ? trimmed : stripMarkdownLineSyntax(trimmed)
            if !cleanedLine.isEmpty {
                fragments.append(cleanedLine)
                if fragments.joined(separator: " ").count > maxLength + 40 {
                    break
                }
            }
        }

        let collapsed = fragments
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Counts readable words in Markdown body content without counting bare syntax markers (`#`, `-`, `[ ]`, `---`, `>`).
    public static func wordCount(in body: String) -> Int {
        let normalized = normalizeNewlines(body)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var total = 0
        var inCodeFence = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            if trimmed.isEmpty { continue }
            if !inCodeFence && isHorizontalRule(trimmed) { continue }

            let text = inCodeFence ? trimmed : stripMarkdownLineSyntax(trimmed)
            for token in text.split(whereSeparator: \.isWhitespace) {
                if token.contains(where: { $0.isLetter || $0.isNumber }) {
                    total += 1
                }
            }
        }
        return total
    }

    // MARK: - Frontmatter Parsing & Editing

    private struct Frontmatter {
        var hasFrontmatter = false
        var id: UUID?
        var title: String?
        var createdAt: Date?
        var updatedAt: Date?
        var isPinned = false
        var tags: [String] = []
        var extraLines: [String] = []
    }

    private static func splitFrontmatter(_ lines: [String]) -> (Frontmatter, [String]) {
        guard let closing = frontmatterClosingIndex(in: lines) else {
            return (Frontmatter(), lines)
        }

        var fm = Frontmatter(hasFrontmatter: true)
        var activeBlock: ActiveFrontmatterBlock = .none

        enum ActiveFrontmatterBlock {
            case none
            case tags
            case unknown
        }

        for i in 1..<closing {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isIndented = line.hasPrefix(" ") || line.hasPrefix("\t")

            if trimmed.isEmpty {
                if activeBlock == .unknown {
                    fm.extraLines.append(line)
                }
                continue
            }

            if trimmed.hasPrefix("#") && !isIndented {
                activeBlock = .none
                fm.extraLines.append(line)
                continue
            }

            if !isIndented {
                guard let (key, rawVal) = parseYAMLKeyValue(trimmed) else {
                    activeBlock = .unknown
                    fm.extraLines.append(line)
                    continue
                }

                let val = unquoteYAML(rawVal)
                switch key {
                case "id":
                    activeBlock = .none
                    fm.id = UUID(uuidString: val)
                case "title":
                    activeBlock = .none
                    fm.title = val
                case "created", "created_at":
                    activeBlock = .none
                    fm.createdAt = parseISO8601(val)
                case "updated", "updated_at":
                    activeBlock = .none
                    fm.updatedAt = parseISO8601(val)
                case "date":
                    // Recognize `date:` as fallback created timestamp while preserving it in extra lines.
                    if fm.createdAt == nil {
                        fm.createdAt = parseISO8601(val)
                    }
                    activeBlock = .unknown
                    fm.extraLines.append(line)
                case "pinned":
                    activeBlock = .none
                    fm.isPinned = parseYAMLBool(val)
                case "tags":
                    let trimmedVal = rawVal.trimmingCharacters(in: .whitespaces)
                    if trimmedVal.isEmpty {
                        activeBlock = .tags
                    } else if trimmedVal == "[]" {
                        activeBlock = .none
                    } else if trimmedVal.hasPrefix("[") && trimmedVal.hasSuffix("]") {
                        activeBlock = .none
                        fm.tags.append(contentsOf: parseFlowSequence(trimmedVal))
                    } else {
                        activeBlock = .none
                        if !val.isEmpty {
                            fm.tags.append(val)
                        }
                    }
                default:
                    activeBlock = .unknown
                    fm.extraLines.append(line)
                }
            } else {
                switch activeBlock {
                case .tags:
                    if trimmed.hasPrefix("- ") {
                        let item = unquoteYAML(String(trimmed.dropFirst(2)))
                        if !item.isEmpty {
                            fm.tags.append(item)
                        }
                    }
                case .unknown:
                    fm.extraLines.append(line)
                case .none:
                    break
                }
            }
        }

        fm.tags = sanitizeTags(fm.tags)
        // Drop trailing blank lines accidentally collected inside extraLines.
        while fm.extraLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            fm.extraLines.removeLast()
        }

        let body = closing + 1 < lines.count ? Array(lines[(closing + 1)...]) : []
        return (fm, body)
    }

    private static func upsertTopLevelFrontmatterField(
        key targetKey: String,
        value formattedValue: String,
        in lines: inout [String],
        closingIndex: Int
    ) {
        for i in 1..<closingIndex {
            let line = lines[i]
            if line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
            if let (key, _) = parseYAMLKeyValue(line), key == targetKey {
                lines[i] = "\(targetKey): \(formattedValue)"
                return
            }
        }
        lines.insert("\(targetKey): \(formattedValue)", at: closingIndex)
    }

    private static func removeTopLevelFrontmatterField(
        key targetKey: String,
        in lines: inout [String],
        closingIndex: Int
    ) {
        var i = 1
        var end = closingIndex
        while i < end {
            let line = lines[i]
            if !line.hasPrefix(" ") && !line.hasPrefix("\t"),
               let (key, _) = parseYAMLKeyValue(line), key == targetKey {
                lines.remove(at: i)
                end -= 1
                // Also remove any indented continuation lines belonging to this key.
                while i < end && (lines[i].hasPrefix(" ") || lines[i].hasPrefix("\t")) {
                    lines.remove(at: i)
                    end -= 1
                }
                return
            }
            i += 1
        }
    }

    private static func replaceTopLevelFrontmatterBlock(
        key targetKey: String,
        replacementLines: [String],
        in lines: inout [String],
        closingIndex: Int
    ) {
        var i = 1
        while i < closingIndex {
            let line = lines[i]
            if !line.hasPrefix(" ") && !line.hasPrefix("\t"),
               let (key, _) = parseYAMLKeyValue(line), key == targetKey {
                var end = i + 1
                while end < closingIndex && (lines[end].hasPrefix(" ") || lines[end].hasPrefix("\t")) {
                    end += 1
                }
                lines.replaceSubrange(i..<end, with: replacementLines)
                return
            }
            i += 1
        }
        if !replacementLines.isEmpty {
            lines.insert(contentsOf: replacementLines, at: closingIndex)
        }
    }

    private static func frontmatterClosingIndex(in lines: [String]) -> Int? {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for i in 1..<lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces) == "---" {
                return i
            }
        }
        return nil
    }

    private static func parseYAMLKeyValue(_ line: String) -> (String, String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    private static func parseYAMLBool(_ value: String) -> Bool {
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "yes", "1": true
        default: false
        }
    }

    private static func parseFlowSequence(_ raw: String) -> [String] {
        let inner = raw.dropFirst().dropLast()
        var items: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for ch in inner {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if let activeQuote = quote {
                if activeQuote == "\"" && ch == "\\" {
                    current.append(ch)
                    escaping = true
                } else if ch == activeQuote {
                    current.append(ch)
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else {
                if ch == "\"" || ch == "'" {
                    quote = ch
                    current.append(ch)
                } else if ch == "," {
                    let parsed = unquoteYAML(current)
                    if !parsed.isEmpty { items.append(parsed) }
                    current = ""
                } else {
                    current.append(ch)
                }
            }
        }
        let trailing = unquoteYAML(current)
        if !trailing.isEmpty { items.append(trailing) }
        return items
    }

    private static func yamlQuoted(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "\r\n", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\n", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\r", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private static func yamlScalar(_ value: String) -> String {
        let safeCharset = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_/"))
        let isSimple = !value.isEmpty
            && value.unicodeScalars.allSatisfy { safeCharset.contains($0) }
            && !["true", "false", "yes", "no", "null", "~"].contains(value.lowercased())
        return isSimple ? value : yamlQuoted(value)
    }

    private static func unquoteYAML(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            let inner = trimmed.dropFirst().dropLast()
            var result = ""
            var escaping = false
            for ch in inner {
                if escaping {
                    switch ch {
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "\\": result.append("\\")
                    case "\"": result.append("\"")
                    default: result.append(ch)
                    }
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    result.append(ch)
                }
            }
            if escaping { result.append("\\") }
            return result
        }
        if trimmed.count >= 2, trimmed.hasPrefix("'"), trimmed.hasSuffix("'") {
            return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
    }

    private static func sanitizeTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func parseH1Heading(_ line: String) -> String? {
        guard line.hasPrefix("# ") else { return nil }
        let text = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" }
            || stripped.allSatisfy { $0 == "*" }
            || stripped.allSatisfy { $0 == "_" }
    }

    private static func stripMarkdownLineSyntax(_ line: String) -> String {
        var s = line
        // Strip leading blockquote markers (`> `).
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        // Strip ATX heading markers (`# `, `## `, `### `, ...).
        if s.hasPrefix("#") {
            let hashes = s.prefix { $0 == "#" }
            if hashes.count <= 6, s.dropFirst(hashes.count).hasPrefix(" ") {
                s = String(s.dropFirst(hashes.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        // Strip task list checkboxes (`- [ ] `, `- [x] `, `* [X] `).
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "+ [ ] ", "+ [x] ", "+ [X] "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        // Strip unordered list bullets.
        for prefix in ["- ", "* ", "+ "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        // Strip ordered list prefix (`1. `, `12) `).
        if let firstNonDigit = s.firstIndex(where: { !$0.isNumber }), firstNonDigit > s.startIndex {
            let rest = s[firstNonDigit...]
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                s = String(rest.dropFirst(2))
            }
        }

        // Convert Markdown images `![alt](url)` and links `[label](url)` into visible text.
        s = replaceMarkdownLinks(in: s)

        // Strip common inline formatting markers.
        for marker in ["***", "___", "**", "__", "~~", "`"] {
            s = s.replacingOccurrences(of: marker, with: "")
        }
        s = stripSurroundingSingleEmphasis(s, marker: "*")
        s = stripSurroundingSingleEmphasis(s, marker: "_")

        return s.trimmingCharacters(in: .whitespaces)
    }

    private static let linkRegex = try! NSRegularExpression(pattern: #"!?\[([^\]]+)\]\([^)]+\)"#)

    private static func replaceMarkdownLinks(in text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return linkRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }

    private static let italicAsteriskRegex = try! NSRegularExpression(pattern: #"(?<!\*)\*([^*\n]+)\*(?!\*)"#)
    private static let italicUnderscoreRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])_([^_\n]+)_(?![A-Za-z0-9_])"#)

    private static func stripSurroundingSingleEmphasis(_ text: String, marker: Character) -> String {
        let regex = marker == "*" ? italicAsteriskRegex : italicUnderscoreRegex
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }

    private static let dateFormatterLock = NSLock()
    private static let isoStandardFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let dayOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static func formatISO8601(_ date: Date) -> String {
        dateFormatterLock.withLock {
            isoStandardFormatter.string(from: date)
        }
    }

    private static func parseISO8601(_ string: String) -> Date? {
        dateFormatterLock.withLock {
            if string.contains(".") {
                if let date = isoFractionalFormatter.date(from: string) { return date }
            }
            if let date = isoStandardFormatter.date(from: string) { return date }
            if !string.contains(".") {
                if let date = isoFractionalFormatter.date(from: string) { return date }
            }
            return dayOnlyFormatter.date(from: string)
        }
    }

    private static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func stripSingleTrailingNewline(_ text: String) -> String {
        text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    /// Stable UUID derived from file path so foreign Markdown files without an `id:` field keep consistent identities.
    private static func deterministicUUID(for url: URL) -> UUID {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
