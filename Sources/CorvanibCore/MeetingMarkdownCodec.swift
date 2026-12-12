import CryptoKit
import Foundation

/// Deterministic YAML-frontmatter + Markdown codec for `MeetingDocument`.
/// Preserves external agent edits such as appended `## Summary` / `## Action Items` sections.
public enum MeetingMarkdownCodec {
    private static let turnSeparator = " · "

    // MARK: - Encode

    public static func encode(_ document: MeetingDocument) -> String {
        let participants = effectiveParticipants(for: document)
        let roundedDuration = Int(max(0, document.durationSeconds).rounded())
        var lines: [String] = [
            "---",
            "id: \(yamlQuoted(document.id.uuidString))",
            "title: \(yamlQuoted(document.title))",
            "date: \(formatISO8601(document.date))",
            "duration: \(yamlQuoted(MeetingDocument.formatTimestamp(document.durationSeconds)))",
            "duration_seconds: \(roundedDuration)",
            "speech_model: \(yamlQuoted(document.speechModel))",
            "diarizer: \(yamlQuoted(document.diarizerModel))",
        ]

        if participants.isEmpty {
            lines.append("participants: []")
        } else {
            lines.append("participants:")
            for participant in participants {
                lines.append("  - id: \(participant.id.canonicalID)")
                lines.append("    name: \(yamlQuoted(participant.name))")
            }
        }
        lines.append("---")

        var sections: [String] = [lines.joined(separator: "\n")]
        let headingTitle = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !headingTitle.isEmpty {
            sections.append("# \(headingTitle)")
        }

        let nameByID = Dictionary(uniqueKeysWithValues: participants.map { ($0.id, $0.name) })
        for turn in document.turns {
            let speakerName = nameByID[turn.speaker] ?? turn.speaker.defaultDisplayName
            let stamp = MeetingDocument.formatTimestamp(turn.startSeconds)
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty {
                sections.append("**\(stamp)\(turnSeparator)\(speakerName)**")
            } else {
                sections.append("**\(stamp)\(turnSeparator)\(speakerName)**\n\(body)")
            }
        }

        if let trailing = document.trailingMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trailing.isEmpty {
            sections.append(trailing)
        }

        return sections.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Decode

    public static func decode(_ markdown: String, fileURL: URL? = nil) -> MeetingDocument {
        let normalized = normalizeNewlines(markdown)
        let allLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let (frontmatter, bodyLines) = splitFrontmatter(allLines)

        let id = frontmatter.id
            ?? fileURL.map(deterministicUUID(for:))
            ?? UUID()
        let date: Date
        if let fmDate = frontmatter.date {
            date = fmDate
        } else {
            let fileDate = fileURL.flatMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            date = fileDate ?? Date()
        }

        var participants = frontmatter.participants
        var bodyStart = 0
        while bodyStart < bodyLines.count && bodyLines[bodyStart].trimmingCharacters(in: .whitespaces).isEmpty {
            bodyStart += 1
        }

        var headingTitle: String?
        if bodyStart < bodyLines.count, let h1 = parseH1Heading(bodyLines[bodyStart]) {
            headingTitle = h1
            bodyStart += 1
            while bodyStart < bodyLines.count && bodyLines[bodyStart].trimmingCharacters(in: .whitespaces).isEmpty {
                bodyStart += 1
            }
        }

        var turns: [MeetingTurn] = []
        var trailingLines: [String] = []
        var activeTurn: (speaker: MeetingSpeakerID, start: TimeInterval, lines: [String])?

        func flushActiveTurn() {
            guard let active = activeTurn else { return }
            let text = trimBlankEdgeLines(active.lines).joined(separator: "\n")
            turns.append(MeetingTurn(
                speaker: active.speaker,
                startSeconds: active.start,
                endSeconds: active.start,
                text: text
            ))
            activeTurn = nil
        }

        var idx = bodyStart
        while idx < bodyLines.count {
            let line = bodyLines[idx]
            if isTrailingSectionBoundary(line) {
                flushActiveTurn()
                trailingLines = Array(bodyLines[idx...])
                break
            }
            if let header = parseTurnHeader(line) {
                flushActiveTurn()
                let speaker = resolveSpeaker(named: header.speakerName, participants: &participants)
                activeTurn = (speaker, header.seconds, [])
            } else if activeTurn != nil {
                activeTurn?.lines.append(line)
            } else {
                // Non-turn content before any turn header (e.g. a plain foreign `.md` file or notes-only file).
                trailingLines = Array(bodyLines[idx...])
                break
            }
            idx += 1
        }
        flushActiveTurn()

        let durationSeconds = frontmatter.durationSeconds
            ?? frontmatter.durationFormatted.flatMap(parseTimestamp)
            ?? turns.last?.startSeconds
            ?? 0

        for i in turns.indices {
            if i + 1 < turns.count {
                turns[i].endSeconds = max(turns[i].startSeconds, turns[i + 1].startSeconds)
            } else {
                turns[i].endSeconds = max(turns[i].startSeconds, durationSeconds)
            }
        }

        let fallbackTitle = fileURL?.deletingPathExtension().lastPathComponent
        let title = firstNonEmpty(frontmatter.title, headingTitle, fallbackTitle) ?? "Untitled Meeting"
        let trailingText = trimBlankEdgeLines(trailingLines).joined(separator: "\n")
        let trailingMarkdown = trailingText.isEmpty ? nil : trailingText

        return MeetingDocument(
            id: id,
            title: title,
            date: date,
            durationSeconds: durationSeconds,
            speechModel: frontmatter.speechModel ?? "",
            diarizerModel: frontmatter.diarizerModel ?? "",
            participants: participants,
            turns: turns,
            trailingMarkdown: trailingMarkdown,
            fileURL: fileURL
        )
    }

    // MARK: - Surgical Edits (Agent-Safe)

    /// Renames a speaker in-place inside frontmatter and transcript headers without disturbing
    /// custom frontmatter fields or trailing agent-written Markdown sections.
    public static func renameSpeaker(
        in markdown: String,
        speakerID: MeetingSpeakerID,
        oldName: String,
        newName: String
    ) -> String {
        let resolvedNew = {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? speakerID.defaultDisplayName : trimmed
        }()
        let normalized = normalizeNewlines(markdown)
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" { lines.removeLast() }

        let frontmatterEnd = frontmatterClosingIndex(in: lines)
        var effectiveOldName = oldName

        if let end = frontmatterEnd {
            let targetID = speakerID.canonicalID
            var inParticipants = false
            var matchedEntry = false
            var matchedIndent = "    "
            var insertNameAt: Int?

            for i in 1..<end {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if !lines[i].hasPrefix(" ") && !lines[i].hasPrefix("\t") {
                    if matchedEntry, let idx = insertNameAt {
                        lines.insert("\(matchedIndent)name: \(yamlQuoted(resolvedNew))", at: idx)
                        matchedEntry = false
                        insertNameAt = nil
                    }
                    inParticipants = trimmed.hasPrefix("participants:")
                    continue
                }
                guard inParticipants else { continue }
                if trimmed.hasPrefix("- ") {
                    if matchedEntry, let idx = insertNameAt {
                        lines.insert("\(matchedIndent)name: \(yamlQuoted(resolvedNew))", at: idx)
                        matchedEntry = false
                        insertNameAt = nil
                    }
                    let rest = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
                    if let (key, rawVal) = parseYAMLKeyValue(rest), key == "id" {
                        let val = unquoteYAML(rawVal)
                        matchedEntry = (val == targetID)
                        if matchedEntry {
                            let leadingSpaces = lines[i].prefix { $0 == " " || $0 == "\t" }
                            matchedIndent = String(leadingSpaces) + "  "
                            insertNameAt = i + 1
                        }
                    } else {
                        matchedEntry = false
                    }
                } else if matchedEntry, let (key, rawVal) = parseYAMLKeyValue(trimmed), key == "name" {
                    let current = unquoteYAML(rawVal)
                    if effectiveOldName.isEmpty { effectiveOldName = current }
                    let leadingSpaces = lines[i].prefix { $0 == " " || $0 == "\t" }
                    lines[i] = "\(leadingSpaces)name: \(yamlQuoted(resolvedNew))"
                    matchedEntry = false
                    insertNameAt = nil
                }
            }
            if matchedEntry, let idx = insertNameAt {
                lines.insert("\(matchedIndent)name: \(yamlQuoted(resolvedNew))", at: idx)
            }
        }

        // Recompute frontmatter closing index in case a line was inserted.
        let bodyStart = (frontmatterClosingIndex(in: lines).map { $0 + 1 }) ?? 0
        for i in bodyStart..<lines.count {
            if isTrailingSectionBoundary(lines[i]) { break }
            if let header = parseTurnHeader(lines[i]), header.speakerName == effectiveOldName {
                lines[i] = "**\(header.rawTimestamp)\(turnSeparator)\(resolvedNew)**"
            }
        }

        return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
    }

    /// Renames the meeting title in-place inside frontmatter and the leading H1 heading,
    /// preserving custom frontmatter fields and trailing Markdown sections untouched.
    public static func renameTitle(in markdown: String, newTitle: String) -> String {
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmedTitle.isEmpty ? "Untitled Meeting" : trimmedTitle
        let normalized = normalizeNewlines(markdown)
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" { lines.removeLast() }

        if let end = frontmatterClosingIndex(in: lines) {
            var replacedTitle = false
            for i in 1..<end {
                if !lines[i].hasPrefix(" ") && !lines[i].hasPrefix("\t"),
                   let (key, _) = parseYAMLKeyValue(lines[i]), key == "title" {
                    lines[i] = "title: \(yamlQuoted(resolved))"
                    replacedTitle = true
                    break
                }
            }
            if !replacedTitle {
                lines.insert("title: \(yamlQuoted(resolved))", at: min(2, end))
            }
        }

        let bodyStart = (frontmatterClosingIndex(in: lines).map { $0 + 1 }) ?? 0
        var i = bodyStart
        while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
        if i < lines.count, parseH1Heading(lines[i]) != nil {
            lines[i] = "# \(resolved)"
        }

        return lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
    }

    // MARK: - Filenames & Timestamps

    public static func sanitizedFilename(date: Date, title: String, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        let prefix = formatter.string(from: date)

        let illegal = CharacterSet(charactersIn: "/:\\\0*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = title
            .unicodeScalars
            .map { illegal.contains($0) ? " " : String($0) }
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        let truncated = cleaned.count > 80 ? String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces) : cleaned
        let safeTitle = truncated.isEmpty ? "Meeting" : truncated
        return "\(prefix) \(safeTitle).md"
    }

    public static func parseTimestamp(_ value: String) -> TimeInterval? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let nums = parts.compactMap { Int($0) }
        guard nums.count == parts.count, nums.allSatisfy({ $0 >= 0 }) else { return nil }
        if nums.count == 2 {
            return TimeInterval(nums[0] * 60 + nums[1])
        }
        return TimeInterval(nums[0] * 3600 + nums[1] * 60 + nums[2])
    }

    // MARK: - Helpers

    private struct Frontmatter {
        var hasFrontmatter = false
        var id: UUID?
        var title: String?
        var date: Date?
        var durationFormatted: String?
        var durationSeconds: TimeInterval?
        var speechModel: String?
        var diarizerModel: String?
        var participants: [MeetingParticipant] = []
    }

    private static func effectiveParticipants(for document: MeetingDocument) -> [MeetingParticipant] {
        var result = document.participants
        var seen = Set(result.map(\.id))
        for turn in document.turns where seen.insert(turn.speaker).inserted {
            result.append(MeetingParticipant(id: turn.speaker))
        }
        return result
    }

    private static func splitFrontmatter(_ lines: [String]) -> (Frontmatter, [String]) {
        guard let closing = frontmatterClosingIndex(in: lines) else {
            return (Frontmatter(), lines)
        }
        var fm = Frontmatter(hasFrontmatter: true)
        var inParticipants = false
        var pendingID: MeetingSpeakerID?
        var pendingName: String?

        func flushParticipant() {
            guard let id = pendingID else { return }
            let name = pendingName.flatMap { $0.isEmpty ? nil : $0 } ?? id.defaultDisplayName
            if !fm.participants.contains(where: { $0.id == id }) {
                fm.participants.append(MeetingParticipant(id: id, name: name))
            }
            pendingID = nil
            pendingName = nil
        }

        for line in lines[1..<closing] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let isIndented = line.hasPrefix(" ") || line.hasPrefix("\t")
            if !isIndented {
                flushParticipant()
                inParticipants = false
                guard let (key, rawVal) = parseYAMLKeyValue(trimmed) else { continue }
                let val = unquoteYAML(rawVal)
                switch key {
                case "id": fm.id = UUID(uuidString: val)
                case "title": fm.title = val
                case "date": fm.date = parseISO8601(val)
                case "duration": fm.durationFormatted = val
                case "duration_seconds": fm.durationSeconds = Double(val)
                case "speech_model": fm.speechModel = val
                case "diarizer": fm.diarizerModel = val
                case "participants": inParticipants = rawVal.trimmingCharacters(in: .whitespaces) != "[]"
                default: break
                }
            } else if inParticipants {
                if trimmed.hasPrefix("- ") {
                    flushParticipant()
                    let rest = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
                    if let (key, rawVal) = parseYAMLKeyValue(rest) {
                        applyParticipantField(key: key, value: unquoteYAML(rawVal), id: &pendingID, name: &pendingName)
                    }
                } else if let (key, rawVal) = parseYAMLKeyValue(trimmed) {
                    applyParticipantField(key: key, value: unquoteYAML(rawVal), id: &pendingID, name: &pendingName)
                }
            }
        }
        flushParticipant()

        let body = closing + 1 < lines.count ? Array(lines[(closing + 1)...]) : []
        return (fm, body)
    }

    private static func applyParticipantField(
        key: String,
        value: String,
        id: inout MeetingSpeakerID?,
        name: inout String?
    ) {
        if key == "id" {
            id = MeetingSpeakerID(canonicalID: value)
        } else if key == "name" {
            name = value
        }
    }

    private static func frontmatterClosingIndex(in lines: [String]) -> Int? {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for i in 1..<lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces) == "---" { return i }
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

    private static func parseH1Heading(_ line: String) -> String? {
        guard line.hasPrefix("# ") else { return nil }
        return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func isTrailingSectionBoundary(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") || trimmed.hasPrefix("#### ")
            || trimmed.hasPrefix("##### ") || trimmed.hasPrefix("###### ") {
            return true
        }
        if trimmed.count >= 3,
           trimmed.allSatisfy({ $0 == "-" }) || trimmed.allSatisfy({ $0 == "*" }) || trimmed.allSatisfy({ $0 == "_" }) {
            return true
        }
        return false
    }

    private static func parseTurnHeader(_ line: String) -> (rawTimestamp: String, seconds: TimeInterval, speakerName: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("**"), trimmed.hasSuffix("**"), trimmed.count > 4 else { return nil }
        let inner = String(trimmed.dropFirst(2).dropLast(2))
        guard let sep = inner.range(of: turnSeparator) else { return nil }
        let rawTimestamp = String(inner[..<sep.lowerBound]).trimmingCharacters(in: .whitespaces)
        let speakerName = String(inner[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !speakerName.isEmpty, let seconds = parseTimestamp(rawTimestamp) else { return nil }
        return (rawTimestamp, seconds, speakerName)
    }

    private static func resolveSpeaker(named name: String, participants: inout [MeetingParticipant]) -> MeetingSpeakerID {
        if let existing = participants.first(where: { $0.name == name }) {
            return existing.id
        }
        if name == "You" {
            let id = MeetingSpeakerID.you
            if !participants.contains(where: { $0.id == id }) {
                participants.append(MeetingParticipant(id: id, name: name))
            }
            return id
        }
        if name.hasPrefix("Participant "),
           let number = Int(name.dropFirst("Participant ".count)),
           number >= 1 {
            let id = MeetingSpeakerID.remote(number - 1)
            if !participants.contains(where: { $0.id == id }) {
                participants.append(MeetingParticipant(id: id, name: name))
            }
            return id
        }
        let usedRemote = Set(participants.compactMap { p -> Int? in
            if case .remote(let idx) = p.id { return idx }
            return nil
        })
        var nextIndex = 0
        while usedRemote.contains(nextIndex) { nextIndex += 1 }
        let id = MeetingSpeakerID.remote(nextIndex)
        participants.append(MeetingParticipant(id: id, name: name))
        return id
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

    private static func trimBlankEdgeLines(_ lines: [String]) -> [String] {
        var start = 0
        var end = lines.count
        while start < end && lines[start].trimmingCharacters(in: .whitespaces).isEmpty { start += 1 }
        while end > start && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
        return Array(lines[start..<end])
    }

    private static func firstNonEmpty(_ candidates: String?...) -> String? {
        for candidate in candidates {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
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
