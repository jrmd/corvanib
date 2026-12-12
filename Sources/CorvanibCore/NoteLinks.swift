import Foundation

/// A parsed note-to-note wikilink (`[[Target]]` or `[[Target|Alias]]`) inside a Markdown note body.
public struct NoteWikilink: Equatable, Hashable, Sendable {
    /// Exact raw wikilink span including brackets (e.g. `"[[Project Alpha|Alpha]]"`).
    public let rawMatch: String
    /// Trimmed target note title (e.g. `"Project Alpha"`).
    public let target: String
    /// Display text: alias when present and non-empty, otherwise `target`.
    public let displayText: String
    /// Exact UTF-16 range of `rawMatch` in the source note body (for `NSTextView` styling and click hit-testing).
    public let utf16Range: NSRange

    public init(
        rawMatch: String,
        target: String,
        displayText: String,
        utf16Range: NSRange
    ) {
        self.rawMatch = rawMatch
        self.target = target
        self.displayText = displayText
        self.utf16Range = utf16Range
    }
}

/// An incoming reference from another note that links to the current note.
public struct NoteBacklink: Identifiable, Equatable, Sendable {
    public let id: String
    public let source: NoteSummary
    public let contextSnippet: String

    public init(
        id: String,
        source: NoteSummary,
        contextSnippet: String
    ) {
        self.id = id
        self.source = source
        self.contextSnippet = contextSnippet
    }
}

/// Parses `[[Note Title]]` and `[[Note Title|Alias]]` wikilinks from Markdown note bodies
/// while ignoring fenced code blocks and inline code spans.
public enum NoteLinkParser {
    private static let lf: UInt16 = 0x0A
    private static let cr: UInt16 = 0x0D
    private static let space: UInt16 = 0x20
    private static let tab: UInt16 = 0x09
    private static let backtick: UInt16 = 0x60
    private static let tilde: UInt16 = 0x7E
    private static let openBracket: UInt16 = 0x5B
    private static let closeBracket: UInt16 = 0x5D

    /// Extracts all valid single-line wikilinks in `body` with exact UTF-16 ranges,
    /// skipping fenced code blocks (```` ``` ```` / `~~~`) and inline code spans (`` `...` ``).
    public static func extractLinks(in body: String) -> [NoteWikilink] {
        guard !body.isEmpty else { return [] }

        let utf16 = body.utf16
        var results: [NoteWikilink] = []
        var activeFence: (char: UInt16, length: Int)?

        var lineStart = utf16.startIndex
        var lineStartOffset = 0

        while lineStart < utf16.endIndex {
            var lineEnd = lineStart
            var lineLength = 0
            while lineEnd < utf16.endIndex && utf16[lineEnd] != lf && utf16[lineEnd] != cr {
                lineEnd = utf16.index(after: lineEnd)
                lineLength += 1
            }

            // Compute next line start & UTF-16 offset (handling \r\n, \n, and \r).
            var nextLineStart = lineEnd
            var newlineLength = 0
            if nextLineStart < utf16.endIndex {
                if utf16[nextLineStart] == cr {
                    nextLineStart = utf16.index(after: nextLineStart)
                    newlineLength += 1
                    if nextLineStart < utf16.endIndex && utf16[nextLineStart] == lf {
                        nextLineStart = utf16.index(after: nextLineStart)
                        newlineLength += 1
                    }
                } else {
                    nextLineStart = utf16.index(after: nextLineStart)
                    newlineLength += 1
                }
            }

            if let fence = activeFence {
                if isClosingFence(in: utf16, lineStart: lineStart, lineEnd: lineEnd, fenceChar: fence.char, minLength: fence.length) {
                    activeFence = nil
                }
            } else if let opened = openingFence(in: utf16, lineStart: lineStart, lineEnd: lineEnd) {
                activeFence = opened
            } else {
                extractLinksFromLine(
                    in: body,
                    utf16: utf16,
                    lineStart: lineStart,
                    lineEnd: lineEnd,
                    lineStartOffset: lineStartOffset,
                    into: &results
                )
            }

            lineStart = nextLineStart
            lineStartOffset += lineLength + newlineLength
        }

        return results
    }

    // MARK: - Code Fence Detection

    private static func skipHorizontalWhitespace(
        in utf16: String.UTF16View,
        from start: String.UTF16View.Index,
        to end: String.UTF16View.Index
    ) -> String.UTF16View.Index {
        var idx = start
        while idx < end && (utf16[idx] == space || utf16[idx] == tab) {
            idx = utf16.index(after: idx)
        }
        return idx
    }

    private static func openingFence(
        in utf16: String.UTF16View,
        lineStart: String.UTF16View.Index,
        lineEnd: String.UTF16View.Index
    ) -> (char: UInt16, length: Int)? {
        let first = skipHorizontalWhitespace(in: utf16, from: lineStart, to: lineEnd)
        guard first < lineEnd else { return nil }
        let ch = utf16[first]
        guard ch == backtick || ch == tilde else { return nil }

        var idx = first
        var runLen = 0
        while idx < lineEnd && utf16[idx] == ch {
            idx = utf16.index(after: idx)
            runLen += 1
        }
        guard runLen >= 3 else { return nil }

        // Per CommonMark, backtick fence info strings cannot contain backticks
        // (so single-line ```inline code``` is not mistaken for an unclosed code fence).
        if ch == backtick {
            var rest = idx
            while rest < lineEnd {
                if utf16[rest] == backtick { return nil }
                rest = utf16.index(after: rest)
            }
        }

        return (ch, runLen)
    }

    private static func isClosingFence(
        in utf16: String.UTF16View,
        lineStart: String.UTF16View.Index,
        lineEnd: String.UTF16View.Index,
        fenceChar: UInt16,
        minLength: Int
    ) -> Bool {
        let first = skipHorizontalWhitespace(in: utf16, from: lineStart, to: lineEnd)
        guard first < lineEnd, utf16[first] == fenceChar else { return false }

        var idx = first
        var runLen = 0
        while idx < lineEnd && utf16[idx] == fenceChar {
            idx = utf16.index(after: idx)
            runLen += 1
        }
        guard runLen >= minLength else { return false }

        let trailing = skipHorizontalWhitespace(in: utf16, from: idx, to: lineEnd)
        return trailing == lineEnd
    }

    // MARK: - Inline Code & Wikilink Scanning

    private static func extractLinksFromLine(
        in body: String,
        utf16: String.UTF16View,
        lineStart: String.UTF16View.Index,
        lineEnd: String.UTF16View.Index,
        lineStartOffset: Int,
        into results: inout [NoteWikilink]
    ) {
        let codeSpans = findInlineCodeSpans(in: utf16, lineStart: lineStart, lineEnd: lineEnd)

        if codeSpans.isEmpty {
            scanSegment(
                in: body,
                utf16: utf16,
                segStart: lineStart,
                segEnd: lineEnd,
                segStartOffset: lineStartOffset,
                into: &results
            )
            return
        }

        var cursor = lineStart
        var cursorOffset = lineStartOffset
        for span in codeSpans {
            if cursor < span.lowerBound {
                scanSegment(
                    in: body,
                    utf16: utf16,
                    segStart: cursor,
                    segEnd: span.lowerBound,
                    segStartOffset: cursorOffset,
                    into: &results
                )
            }
            cursorOffset += utf16.distance(from: cursor, to: span.upperBound)
            cursor = span.upperBound
        }
        if cursor < lineEnd {
            scanSegment(
                in: body,
                utf16: utf16,
                segStart: cursor,
                segEnd: lineEnd,
                segStartOffset: cursorOffset,
                into: &results
            )
        }
    }

    private static func findInlineCodeSpans(
        in utf16: String.UTF16View,
        lineStart: String.UTF16View.Index,
        lineEnd: String.UTF16View.Index
    ) -> [Range<String.UTF16View.Index>] {
        var spans: [Range<String.UTF16View.Index>] = []
        var idx = lineStart

        while idx < lineEnd {
            guard utf16[idx] == backtick else {
                idx = utf16.index(after: idx)
                continue
            }

            let openStart = idx
            var openCount = 0
            while idx < lineEnd && utf16[idx] == backtick {
                idx = utf16.index(after: idx)
                openCount += 1
            }

            // Search for a matching closing run of exact length `openCount` on this line.
            var search = idx
            var matchedEnd: String.UTF16View.Index?
            while search < lineEnd {
                if utf16[search] == backtick {
                    var runEnd = search
                    var closeCount = 0
                    while runEnd < lineEnd && utf16[runEnd] == backtick {
                        runEnd = utf16.index(after: runEnd)
                        closeCount += 1
                    }
                    if closeCount == openCount {
                        matchedEnd = runEnd
                        break
                    }
                    search = runEnd
                } else {
                    search = utf16.index(after: search)
                }
            }

            if let end = matchedEnd {
                spans.append(openStart..<end)
                idx = end
            }
        }

        return spans
    }

    private static func scanSegment(
        in body: String,
        utf16: String.UTF16View,
        segStart: String.UTF16View.Index,
        segEnd: String.UTF16View.Index,
        segStartOffset: Int,
        into results: inout [NoteWikilink]
    ) {
        var cursor = segStart
        var offset = segStartOffset

        while cursor < segEnd {
            guard utf16[cursor] == openBracket else {
                cursor = utf16.index(after: cursor)
                offset += 1
                continue
            }

            let second = utf16.index(after: cursor)
            guard second < segEnd, utf16[second] == openBracket else {
                cursor = second
                offset += 1
                continue
            }

            let contentStart = utf16.index(after: second)
            var scan = contentStart
            var scanOffset = offset + 2
            var foundEnd = false

            while scan < segEnd {
                let unit = utf16[scan]
                if unit == openBracket {
                    // Encountered another `[` before closing `]]`:
                    // For `[[[Note]]]`, advance by 1 so the inner `[[` is scanned next;
                    // otherwise jump directly to this `[`.
                    if scan == contentStart {
                        cursor = second
                        offset += 1
                    } else {
                        cursor = scan
                        offset = scanOffset
                    }
                    foundEnd = true
                    break
                } else if unit == closeBracket {
                    let nextClose = utf16.index(after: scan)
                    if nextClose < segEnd && utf16[nextClose] == closeBracket {
                        let matchEnd = utf16.index(after: nextClose)
                        let matchLength = (scanOffset + 2) - offset

                        if let link = makeWikilink(
                            in: body,
                            matchRange: cursor..<matchEnd,
                            contentRange: contentStart..<scan,
                            utf16Range: NSRange(location: offset, length: matchLength)
                        ) {
                            results.append(link)
                        }

                        cursor = matchEnd
                        offset = scanOffset + 2
                        foundEnd = true
                        break
                    } else {
                        // Single `]` inside `[[...]]` invalidates this candidate.
                        cursor = nextClose
                        offset = scanOffset + 1
                        foundEnd = true
                        break
                    }
                }
                scan = utf16.index(after: scan)
                scanOffset += 1
            }

            if !foundEnd {
                // No closing `]]` or nested `[` remains in this segment.
                break
            }
        }
    }

    private static func makeWikilink(
        in body: String,
        matchRange: Range<String.UTF16View.Index>,
        contentRange: Range<String.UTF16View.Index>,
        utf16Range: NSRange
    ) -> NoteWikilink? {
        guard let inner = String(body.utf16[contentRange]),
              let rawMatch = String(body.utf16[matchRange]) else {
            return nil
        }

        let target: String
        let displayText: String
        if let pipe = inner.firstIndex(of: "|") {
            target = inner[..<pipe].trimmingCharacters(in: .whitespaces)
            let alias = inner[inner.index(after: pipe)...].trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { return nil }
            displayText = alias.isEmpty ? target : alias
        } else {
            target = inner.trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { return nil }
            displayText = target
        }

        return NoteWikilink(
            rawMatch: rawMatch,
            target: target,
            displayText: displayText,
            utf16Range: utf16Range
        )
    }
}

/// Resolves wikilink targets, computes incoming backlinks and outgoing targets,
/// and provides ranked autocomplete suggestions for `[[` link insertion.
public enum NoteLinkIndex {
    /// Resolves a wikilink target against available notes:
    /// 1. Exact/case-insensitive trimmed match on `displayTitle` / `title`
    /// 2. Case-insensitive fallback match on filename stem (`fileURL.deletingPathExtension().lastPathComponent`)
    public static func resolve(target: String, in notes: [NoteSummary]) -> NoteSummary? {
        let normalizedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTarget.isEmpty else { return nil }

        // Pass 1: exact title match (case-sensitive) if one exists.
        if let exact = notes.first(where: { $0.displayTitle == normalizedTarget }) {
            return exact
        }

        // Pass 2: case-insensitive title / displayTitle match.
        if let byTitle = notes.first(where: {
            $0.displayTitle.caseInsensitiveCompare(normalizedTarget) == .orderedSame
                || $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(normalizedTarget) == .orderedSame
        }) {
            return byTitle
        }

        // Pass 3: case-insensitive filename stem fallback.
        return notes.first(where: {
            let stem = $0.fileURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            return !stem.isEmpty && stem.caseInsensitiveCompare(normalizedTarget) == .orderedSame
        })
    }

    /// Prebuilt O(1) lookup table mirroring `resolve(target:in:)` priority rules.
    public struct ResolutionLookup: Sendable {
        private let byExactDisplayTitle: [String: NoteSummary]
        private let byLowerTitle: [String: NoteSummary]
        private let byLowerStem: [String: NoteSummary]

        public init(notes: [NoteSummary]) {
            var exact: [String: NoteSummary] = [:]
            var lowerTitle: [String: NoteSummary] = [:]
            var lowerStem: [String: NoteSummary] = [:]
            exact.reserveCapacity(notes.count)
            lowerTitle.reserveCapacity(notes.count * 2)
            lowerStem.reserveCapacity(notes.count)

            for note in notes {
                if exact[note.displayTitle] == nil {
                    exact[note.displayTitle] = note
                }
                let lowerDisplay = note.displayTitle.lowercased()
                if lowerTitle[lowerDisplay] == nil {
                    lowerTitle[lowerDisplay] = note
                }
                let trimmedRaw = note.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmedRaw.isEmpty, lowerTitle[trimmedRaw] == nil {
                    lowerTitle[trimmedRaw] = note
                }
                let stem = note.fileURL.deletingPathExtension().lastPathComponent
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if !stem.isEmpty, lowerStem[stem] == nil {
                    lowerStem[stem] = note
                }
            }
            self.byExactDisplayTitle = exact
            self.byLowerTitle = lowerTitle
            self.byLowerStem = lowerStem
        }

        public func resolve(target: String) -> NoteSummary? {
            let normalizedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedTarget.isEmpty else { return nil }
            if let exact = byExactDisplayTitle[normalizedTarget] { return exact }
            let lowered = normalizedTarget.lowercased()
            if let byTitle = byLowerTitle[lowered] { return byTitle }
            return byLowerStem[lowered]
        }
    }

    /// Finds all other notes (excluding `targetNote.id`) whose body contains a wikilink resolving to `targetNote`.
    /// Returns one `NoteBacklink` per referencing note with a concise single-line context snippet around the first reference,
    /// sorted by `source.updatedAt` descending.
    public static func backlinks(
        for targetNote: NoteSummary,
        in summaries: [NoteSummary],
        fullTextByID: [UUID: String]
    ) -> [NoteBacklink] {
        let resolutionPool: [NoteSummary] = summaries.contains(where: { $0.id == targetNote.id })
            ? summaries
            : summaries + [targetNote]
        let lookup = ResolutionLookup(notes: resolutionPool)

        var results: [NoteBacklink] = []
        for source in summaries where source.id != targetNote.id {
            guard let body = fullTextByID[source.id], !body.isEmpty, body.contains("[[") else { continue }
            let links = NoteLinkParser.extractLinks(in: body)
            guard let firstMatch = links.first(where: {
                lookup.resolve(target: $0.target)?.id == targetNote.id
            }) else {
                continue
            }

            let snippet = makeContextSnippet(in: body, around: firstMatch)
            results.append(
                NoteBacklink(
                    id: "\(source.id.uuidString)-\(firstMatch.utf16Range.location)",
                    source: source,
                    contextSnippet: snippet
                )
            )
        }

        results.sort { lhs, rhs in
            if lhs.source.updatedAt != rhs.source.updatedAt {
                return lhs.source.updatedAt > rhs.source.updatedAt
            }
            return lhs.source.displayTitle.localizedCaseInsensitiveCompare(rhs.source.displayTitle) == .orderedAscending
        }

        return results
    }

    /// Extracts all wikilinks in `body` paired with their resolved destination note (or `nil` if unresolved).
    public static func outgoingTargets(
        in body: String,
        notes: [NoteSummary]
    ) -> [(link: NoteWikilink, resolved: NoteSummary?)] {
        guard body.contains("[[") else { return [] }
        let links = NoteLinkParser.extractLinks(in: body)
        guard !links.isEmpty else { return [] }
        let lookup = ResolutionLookup(notes: notes)
        return links.map { link in
            (link: link, resolved: lookup.resolve(target: link.target))
        }
    }

    /// Returns ranked note suggestions for the `[[` autocomplete popover:
    /// excludes `currentNoteID`, prioritizes prefix matches over substring matches (case- and diacritic-insensitive),
    /// and orders ties by most recently updated first.
    public static func suggestions(
        matching query: String,
        excluding currentNoteID: UUID?,
        in notes: [NoteSummary],
        limit: Int = 8
    ) -> [NoteSummary] {
        guard limit > 0 else { return [] }
        let candidates = notes.filter { $0.id != currentNoteID }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        let recencySort: (NoteSummary, NoteSummary) -> Bool = { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
        }

        guard !trimmed.isEmpty else {
            return Array(candidates.sorted(by: recencySort).prefix(limit))
        }

        let prefixOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .anchored]
        let containsOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        var prefixMatches: [NoteSummary] = []
        var substringMatches: [NoteSummary] = []
        var stemMatches: [NoteSummary] = []

        for note in candidates {
            let title = note.displayTitle
            if title.range(of: trimmed, options: prefixOptions) != nil {
                prefixMatches.append(note)
            } else if title.range(of: trimmed, options: containsOptions) != nil {
                substringMatches.append(note)
            } else {
                let stem = note.fileURL.deletingPathExtension().lastPathComponent
                if stem.range(of: trimmed, options: containsOptions) != nil {
                    stemMatches.append(note)
                }
            }
        }

        prefixMatches.sort(by: recencySort)
        substringMatches.sort(by: recencySort)
        stemMatches.sort(by: recencySort)

        var combined: [NoteSummary] = []
        combined.reserveCapacity(min(limit, prefixMatches.count + substringMatches.count + stemMatches.count))
        for bucket in [prefixMatches, substringMatches, stemMatches] {
            for note in bucket {
                combined.append(note)
                if combined.count == limit { return combined }
            }
        }
        return combined
    }

    // MARK: - Context Snippet Helper

    internal static func makeContextSnippet(
        in body: String,
        around link: NoteWikilink,
        maxLength: Int = 140
    ) -> String {
        let utf16 = body.utf16
        guard link.utf16Range.location != NSNotFound,
              link.utf16Range.location >= 0,
              link.utf16Range.location + link.utf16Range.length <= utf16.count else {
            return link.displayText
        }

        let matchStart = utf16.index(utf16.startIndex, offsetBy: link.utf16Range.location)
        let matchEnd = utf16.index(matchStart, offsetBy: link.utf16Range.length)

        // Locate the single line containing the match.
        var lineStart = matchStart
        while lineStart > utf16.startIndex {
            let prev = utf16.index(before: lineStart)
            if utf16[prev] == 0x0A || utf16[prev] == 0x0D { break }
            lineStart = prev
        }
        var lineEnd = matchEnd
        while lineEnd < utf16.endIndex && utf16[lineEnd] != 0x0A && utf16[lineEnd] != 0x0D {
            lineEnd = utf16.index(after: lineEnd)
        }

        guard let rawLine = String(body.utf16[lineStart..<lineEnd]) else {
            return link.displayText
        }

        let matchOffsetInLine = utf16.distance(from: lineStart, to: matchStart)
        let lineLinks = NoteLinkParser.extractLinks(in: rawLine)

        // Replace wikilinks with their clean display text, tracking the text before and after the target link.
        var renderedBefore = ""
        var renderedAfter = ""
        var seenTarget = false
        var cursor = rawLine.utf16.startIndex

        for item in lineLinks {
            let itemStart = rawLine.utf16.index(rawLine.utf16.startIndex, offsetBy: item.utf16Range.location)
            let itemEnd = rawLine.utf16.index(itemStart, offsetBy: item.utf16Range.length)
            let prefix = cursor < itemStart ? (String(rawLine.utf16[cursor..<itemStart]) ?? "") : ""
            if item.utf16Range.location == matchOffsetInLine && !seenTarget {
                renderedBefore.append(prefix)
                seenTarget = true
            } else if !seenTarget {
                renderedBefore.append(prefix)
                renderedBefore.append(item.displayText)
            } else {
                renderedAfter.append(prefix)
                renderedAfter.append(item.displayText)
            }
            cursor = itemEnd
        }
        if cursor < rawLine.utf16.endIndex, let tail = String(rawLine.utf16[cursor..<rawLine.utf16.endIndex]) {
            if seenTarget {
                renderedAfter.append(tail)
            } else {
                renderedBefore.append(tail)
            }
        }

        // Strip common leading Markdown block syntax and normalize whitespace to a single line.
        let cleanDisplay = link.displayText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let rawRendered = renderedBefore + (seenTarget ? cleanDisplay + renderedAfter : "")
        let cleaned = stripLeadingBlockPrefix(rawRendered)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        guard cleaned.count > maxLength else {
            return cleaned.isEmpty ? cleanDisplay : cleaned
        }

        // Compute the target link's approximate character range in `cleaned` so long lines center on the reference.
        let beforePrefix = stripLeadingBlockPrefix(renderedBefore)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let searchStart = cleaned.index(cleaned.startIndex, offsetBy: min(beforePrefix.count, cleaned.count))
        let focusRange = cleaned[searchStart...].range(of: cleanDisplay)
            ?? cleaned.range(of: cleanDisplay)

        guard let focus = focusRange else {
            return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespaces) + "…"
        }

        let focusStartDist = cleaned.distance(from: cleaned.startIndex, to: focus.lowerBound)
        let focusLen = cleaned.distance(from: focus.lowerBound, to: focus.upperBound)
        let leadingBudget = max(0, (maxLength - focusLen) / 2)
        let rawWindowStart = max(0, min(focusStartDist - leadingBudget, cleaned.count - maxLength))
        let rawWindowEnd = min(cleaned.count, rawWindowStart + maxLength)

        var startIdx = cleaned.index(cleaned.startIndex, offsetBy: rawWindowStart)
        var endIdx = cleaned.index(cleaned.startIndex, offsetBy: rawWindowEnd)

        // Snap start forward to a word boundary when clipped (without crossing into the focus text).
        if rawWindowStart > 0, startIdx < focus.lowerBound {
            if let spaceAfter = cleaned[startIdx..<focus.lowerBound].firstIndex(of: " ") {
                let candidate = cleaned.index(after: spaceAfter)
                if candidate <= focus.lowerBound {
                    startIdx = candidate
                }
            }
        }
        // Snap end backward to a word boundary when clipped (without clipping the focus text).
        if rawWindowEnd < cleaned.count, focus.upperBound < endIdx {
            if let spaceBefore = cleaned[focus.upperBound..<endIdx].lastIndex(of: " ") {
                if spaceBefore >= focus.upperBound {
                    endIdx = spaceBefore
                }
            }
        }

        let core = String(cleaned[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
        let prefix = rawWindowStart > 0 ? "…" : ""
        let suffix = rawWindowEnd < cleaned.count ? "…" : ""
        return "\(prefix)\(core)\(suffix)"
    }

    private static func stripLeadingBlockPrefix(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(">") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("#") {
            let hashes = s.prefix { $0 == "#" }
            if hashes.count <= 6, s.dropFirst(hashes.count).hasPrefix(" ") {
                s = String(s.dropFirst(hashes.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "+ [ ] ", "+ [x] ", "+ [X] "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        for prefix in ["- ", "* ", "+ "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let firstNonDigit = s.firstIndex(where: { !$0.isNumber }), firstNonDigit > s.startIndex {
            let rest = s[firstNonDigit...]
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                s = String(rest.dropFirst(2))
            }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }
}
