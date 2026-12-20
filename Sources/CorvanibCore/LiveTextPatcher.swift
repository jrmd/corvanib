import Foundation

/// Structured live transcript update emitted during active streaming dictation.
public struct LiveTranscriptUpdate: Sendable, Equatable {
    public static let empty = LiveTranscriptUpdate(committed: "", volatile: "", fullText: "", isFinal: false)

    /// Confirmed/stable prefix text (empty while the entire utterance is still tentative).
    public let committed: String
    /// Unconfirmed/mutable tail text that may still be revised by subsequent windows.
    public let volatile: String
    /// Complete current transcript text to display or stream into the focused input.
    public let fullText: String
    /// True when this update carries the final post-processed transcript after dictation stops.
    public let isFinal: Bool

    public var isEmpty: Bool {
        fullText.isEmpty && committed.isEmpty && volatile.isEmpty
    }

    public init(committed: String, volatile: String, fullText: String, isFinal: Bool = false) {
        self.committed = committed
        self.volatile = volatile
        self.fullText = fullText
        self.isFinal = isFinal
    }
}

/// Minimal UTF-16 range replacement for Tier 1 Accessibility (`AXUIElement`) in-place updates.
/// Offsets are relative to the dictation anchor in the target field and are guaranteed to align
/// on extended grapheme cluster boundaries so surrogate pairs and combining marks are never split.
public struct LiveTextAXPatch: Sendable, Equatable {
    /// UTF-16 offset relative to the dictation anchor where replacement begins.
    public let location: Int
    /// UTF-16 length in `previousText` to replace.
    public let length: Int
    /// Replacement text to write into `[anchorStart + location, length)`.
    public let replacement: String
    /// Total UTF-16 length of `nextText` after applying this patch (for restoring caret to `anchorStart + resultingUTF16Length`).
    public let resultingUTF16Length: Int

    /// True when `previousText` and `nextText` are already identical in UTF-16.
    public var isNoOp: Bool {
        length == 0 && replacement.isEmpty
    }

    public init(location: Int, length: Int, replacement: String, resultingUTF16Length: Int) {
        self.location = location
        self.length = length
        self.replacement = replacement
        self.resultingUTF16Length = resultingUTF16Length
    }
}

/// Bounded suffix-diff patch for Tier 2 synthetic keystroke (`CGEvent` Backspace + Unicode) updates.
public struct LiveTextKeystrokePatch: Sendable, Equatable {
    /// Number of Backspace (`kVK_Delete`) keystrokes to post from the end of `previousText`.
    public let backspaceCount: Int
    /// New suffix text to type via `CGEvent` Unicode events after posting the backspaces.
    public let insertedText: String
    /// The effective full text in the field after applying this patch (with live newlines sanitized when requested).
    public let sanitizedFullText: String
    /// True when the required rewrite exceeded `maxBackspaces` or would require backspacing across a newline
    /// or multi-scalar grapheme cluster (such as ZWJ/flag/skin-tone emoji or NFD combining sequences).
    /// When true, `backspaceCount == 0`, `insertedText == ""`, and `sanitizedFullText == previousText`.
    public let exceededSafetyCap: Bool

    /// True when no synthetic keystrokes need to be posted.
    public var isNoOp: Bool {
        backspaceCount == 0 && insertedText.isEmpty
    }

    public init(
        backspaceCount: Int,
        insertedText: String,
        sanitizedFullText: String,
        exceededSafetyCap: Bool
    ) {
        self.backspaceCount = backspaceCount
        self.insertedText = insertedText
        self.sanitizedFullText = sanitizedFullText
        self.exceededSafetyCap = exceededSafetyCap
    }
}

/// Pure, grapheme-safe diff engine for streaming live dictation updates into native AX (Tier 1)
/// and keystroke-driven (Tier 2) inputs.
public enum LiveTextPatcher {
    /// Default maximum number of Backspace events allowed in a single Tier 2 live revision.
    public static let defaultMaxBackspaces = 48
    /// Expanded maximum number of Backspace events allowed in Tier 2 for backtracking/net-shortening revisions
    /// or full tail replacements without a shared tail anchor.
    public static let defaultMaxBacktrackBackspaces = 160

    /// Computes the minimal UTF-16 range replacement from `previousText` to `nextText`
    /// using grapheme-cluster-aligned LCP + LCS with exact UTF-16 unit matching.
    public static func axPatch(from previousText: String, to nextText: String) -> LiveTextAXPatch {
        let nextUTF16Total = nextText.utf16.count
        var pStart = previousText.startIndex
        var nStart = nextText.startIndex
        var location = 0

        while pStart < previousText.endIndex && nStart < nextText.endIndex {
            let pNext = previousText.index(after: pStart)
            let nNext = nextText.index(after: nStart)
            guard previousText.utf16[pStart..<pNext].elementsEqual(nextText.utf16[nStart..<nNext]) else { break }
            location += previousText.utf16.distance(from: pStart, to: pNext)
            pStart = pNext
            nStart = nNext
        }

        if pStart == previousText.endIndex && nStart == nextText.endIndex {
            return LiveTextAXPatch(
                location: nextUTF16Total,
                length: 0,
                replacement: "",
                resultingUTF16Length: nextUTF16Total
            )
        }

        var pEnd = previousText.endIndex
        var nEnd = nextText.endIndex
        while pEnd > pStart && nEnd > nStart {
            let pPrev = previousText.index(before: pEnd)
            let nPrev = nextText.index(before: nEnd)
            guard previousText.utf16[pPrev..<pEnd].elementsEqual(nextText.utf16[nPrev..<nEnd]) else { break }
            pEnd = pPrev
            nEnd = nPrev
        }

        let replacedLength = previousText.utf16.distance(from: pStart, to: pEnd)
        let replacement = String(nextText[nStart..<nEnd])

        return LiveTextAXPatch(
            location: location,
            length: replacedLength,
            replacement: replacement,
            resultingUTF16Length: nextUTF16Total
        )
    }

    /// Computes a bounded suffix-only keystroke diff from `previousText` to `nextText`.
    /// When `sanitizeNewlines` is true (default for live ticks), line breaks in `nextText` are replaced
    /// with single spaces so chat apps never accidentally send a message mid-dictation.
    /// When `allowTailContinuation` is true (recommended for mid-stream live updates), an edit inside
    /// the locked prefix beyond `maxBackspaces` (or across a newline / multi-scalar grapheme) never
    /// deadlocks future streaming: the patch aligns the tail of `previousText` inside `nextText` and
    /// emits only a safe suffix diff (`<= maxBackspaces`), returning the exact text now in the field
    /// as `sanitizedFullText`.
    public static func keystrokePatch(
        from previousText: String,
        to nextText: String,
        sanitizeNewlines: Bool = true,
        maxBackspaces: Int = defaultMaxBackspaces,
        allowTailContinuation: Bool = false,
        maxBacktrackBackspaces: Int? = nil
    ) -> LiveTextKeystrokePatch {
        let targetText = sanitizeNewlines ? sanitizeForLiveKeystrokes(nextText) : nextText

        var pLCP = previousText.startIndex
        var nLCP = targetText.startIndex
        while pLCP < previousText.endIndex && nLCP < targetText.endIndex {
            let pNext = previousText.index(after: pLCP)
            let nNext = targetText.index(after: nLCP)
            guard previousText.utf16[pLCP..<pNext].elementsEqual(targetText.utf16[nLCP..<nNext]) else { break }
            pLCP = pNext
            nLCP = nNext
        }

        if pLCP == previousText.endIndex && nLCP == targetText.endIndex {
            return LiveTextKeystrokePatch(
                backspaceCount: 0,
                insertedText: "",
                sanitizedFullText: previousText,
                exceededSafetyCap: false
            )
        }

        let cap = max(0, maxBackspaces)
        var editableStartIndex = previousText.endIndex
        var safeSteps = 0
        while editableStartIndex > previousText.startIndex && safeSteps < cap {
            let prev = previousText.index(before: editableStartIndex)
            if isUnsafeToBackspace(previousText[prev]) {
                break
            }
            editableStartIndex = prev
            safeSteps += 1
        }

        if pLCP >= editableStartIndex {
            let removedCount = previousText.distance(from: pLCP, to: previousText.endIndex)
            return LiveTextKeystrokePatch(
                backspaceCount: removedCount,
                insertedText: String(targetText[nLCP...]),
                sanitizedFullText: targetText,
                exceededSafetyCap: false
            )
        }

        var backtrackStartIndex: String.Index?
        var backtrackAllowed = false
        if let maxBacktrackBackspaces, maxBacktrackBackspaces > cap {
            var idx = editableStartIndex
            var steps = safeSteps
            while idx > previousText.startIndex && steps < maxBacktrackBackspaces {
                let prev = previousText.index(before: idx)
                if isUnsafeToBackspace(previousText[prev]) {
                    break
                }
                idx = prev
                steps += 1
            }
            backtrackStartIndex = idx
            if pLCP >= idx {
                backtrackAllowed = true
                let removedCount = previousText.distance(from: pLCP, to: previousText.endIndex)
                let insertedCount = targetText.distance(from: nLCP, to: targetText.endIndex)

                var pSuf = previousText.endIndex
                var nSuf = targetText.endIndex
                var commonSuffixLen = 0
                while pSuf > pLCP && nSuf > nLCP {
                    let pPrev = previousText.index(before: pSuf)
                    let nPrev = targetText.index(before: nSuf)
                    guard previousText.utf16[pPrev..<pSuf].elementsEqual(targetText.utf16[nPrev..<nSuf]) else { break }
                    pSuf = pPrev
                    nSuf = nPrev
                    commonSuffixLen += 1
                }

                let effectiveRemoved = removedCount - commonSuffixLen
                let effectiveInserted = insertedCount - commonSuffixLen
                // Condition A: net backtrack / shortening across the expanded cap before tail continuation swallows it.
                if effectiveRemoved > effectiveInserted
                    && (effectiveRemoved - effectiveInserted) >= 8
                    && commonSuffixLen <= 24 {
                    return LiveTextKeystrokePatch(
                        backspaceCount: removedCount,
                        insertedText: String(targetText[nLCP...]),
                        sanitizedFullText: targetText,
                        exceededSafetyCap: false
                    )
                }
            }
        }

        if allowTailContinuation {
            let prevTokens = graphemeSlices(previousText)
            let nextTokens = graphemeSlices(targetText)
            let editableStart = max(0, prevTokens.count - safeSteps)
            if let continuation = tailAnchoredPatch(
                prevText: previousText,
                prevTokens: prevTokens,
                nextText: targetText,
                nextTokens: nextTokens,
                editableStart: editableStart
            ) {
                return continuation
            }
        }

        // Condition B: full tail replacement with no shared tail anchor within the expanded safe cap.
        if backtrackAllowed, backtrackStartIndex != nil {
            let removedCount = previousText.distance(from: pLCP, to: previousText.endIndex)
            return LiveTextKeystrokePatch(
                backspaceCount: removedCount,
                insertedText: String(targetText[nLCP...]),
                sanitizedFullText: targetText,
                exceededSafetyCap: false
            )
        }

        return LiveTextKeystrokePatch(
            backspaceCount: 0,
            insertedText: "",
            sanitizedFullText: previousText,
            exceededSafetyCap: true
        )
    }

    /// Checks whether divergence between a tail-anchored Tier 2 final text and the authoritative final transcript
    /// is minor enough (punctuation/casing or tiny word delta) to safely accept without falling back to clipboard.
    public static func isAcceptableFinalTailDivergence(
        resultingText: String,
        authoritativeFinal: String,
        maxCharDelta: Int = 20,
        maxWordDelta: Int = 3
    ) -> Bool {
        let resultingWords = normalizedWords(in: resultingText)
        let authoritativeWords = normalizedWords(in: authoritativeFinal)
        if resultingWords == authoritativeWords {
            return true
        }
        if abs(resultingText.count - authoritativeFinal.count) > maxCharDelta {
            return false
        }
        var counts: [String: Int] = [:]
        for w in resultingWords { counts[w, default: 0] += 1 }
        for w in authoritativeWords { counts[w, default: 0] -= 1 }
        let symDiff = counts.values.reduce(0) { $0 + abs($1) }
        return symDiff <= maxWordDelta
    }

    private static func normalizedWords(in text: String) -> [String] {
        let parts = text.split { ch in
            !(ch.isLetter || ch.isNumber || ch == "'" || ch == "\u{2019}")
        }
        var words: [String] = []
        words.reserveCapacity(parts.count)
        for part in parts {
            var s = part.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            while s.hasPrefix("'") { s.removeFirst() }
            while s.hasSuffix("'") { s.removeLast() }
            if !s.isEmpty { words.append(s) }
        }
        return words
    }

    /// Aligns the tail of `prevTokens` against `nextTokens` without touching `prevTokens[0..<editableStart]`,
    /// allowing live streaming to continue appending/reworking the tail even after an earlier prefix edit.
    private static func tailAnchoredPatch(
        prevText: String,
        prevTokens: [Range<String.Index>],
        nextText: String,
        nextTokens: [Range<String.Index>],
        editableStart: Int
    ) -> LiveTextKeystrokePatch? {
        let minAnchorLength = 6
        guard prevTokens.count >= minAnchorLength, nextTokens.count >= minAnchorLength else {
            return nil
        }

        let preferredAnchorLengths = [20, 12, 8, 6]

        for anchorEnd in stride(from: prevTokens.count, through: editableStart, by: -1) {
            for targetLen in preferredAnchorLengths {
                let anchorLen = min(targetLen, anchorEnd)
                guard anchorLen >= minAnchorLength else { continue }
                let anchorStart = anchorEnd - anchorLen
                if targetLen < 10 && !hasWordBoundary(in: prevText, tokens: prevTokens, start: anchorStart, end: anchorEnd) {
                    continue
                }
                if let matchEnd = findBestAnchorMatchEnd(
                    prevText: prevText,
                    anchor: prevTokens[anchorStart..<anchorEnd],
                    nextText: nextText,
                    nextTokens: nextTokens,
                    preferredEnd: anchorEnd
                ) {
                    let backspaceCount = prevTokens.count - anchorEnd
                    let insertStart = matchEnd < nextTokens.count ? nextTokens[matchEnd].lowerBound : nextText.endIndex
                    let inserted = String(nextText[insertStart...])
                    let lockedPrefix: String
                    if anchorEnd == prevTokens.count {
                        lockedPrefix = prevText
                    } else if anchorEnd == 0 {
                        lockedPrefix = ""
                    } else {
                        lockedPrefix = String(prevText[..<prevTokens[anchorEnd - 1].upperBound])
                    }
                    return LiveTextKeystrokePatch(
                        backspaceCount: backspaceCount,
                        insertedText: inserted,
                        sanitizedFullText: lockedPrefix + inserted,
                        exceededSafetyCap: false
                    )
                }
                if anchorLen == anchorEnd { break }
            }
        }
        return nil
    }

    private static func hasWordBoundary(in text: String, tokens: [Range<String.Index>], start: Int, end: Int) -> Bool {
        if start == 0 || text[tokens[start - 1].lowerBound].isWhitespace { return true }
        for i in start..<end {
            let ch = text[tokens[i].lowerBound]
            if ch.isWhitespace || isNoSpaceScript(ch) { return true }
        }
        return false
    }

    private static func isNoSpaceScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    /// Finds the occurrence of `anchor` in `nextTokens` whose end index is closest to `preferredEnd`.
    private static func findBestAnchorMatchEnd(
        prevText: String,
        anchor: ArraySlice<Range<String.Index>>,
        nextText: String,
        nextTokens: [Range<String.Index>],
        preferredEnd: Int
    ) -> Int? {
        let anchorCount = anchor.count
        guard anchorCount > 0, nextTokens.count >= anchorCount else { return nil }
        let lastStart = nextTokens.count - anchorCount
        var bestMatchEnd: Int?
        var bestDistance = Int.max

        for start in 0...lastStart {
            var matched = true
            var aIdx = anchor.startIndex
            for offset in 0..<anchorCount {
                if !nextText.utf16[nextTokens[start + offset]].elementsEqual(prevText.utf16[anchor[aIdx]]) {
                    matched = false
                    break
                }
                aIdx = anchor.index(after: aIdx)
            }
            if matched {
                let candidateEnd = start + anchorCount
                let distance = abs(candidateEnd - preferredEnd)
                if distance < bestDistance || (distance == bestDistance && candidateEnd > (bestMatchEnd ?? -1)) {
                    bestDistance = distance
                    bestMatchEnd = candidateEnd
                }
            }
        }
        return bestMatchEnd
    }

    /// Replaces line breaks (`\r\n`, `\r`, `\n`, `\u{2028}`, `\u{2029}`, `\u{0085}`) with single spaces
    /// for non-final live keystroke streaming without collapsing unrelated spaces.
    public static func sanitizeForLiveKeystrokes(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var skipFollowingSpaces = false

        for character in text {
            if character.isNewline {
                if let last = output.last {
                    if last != " " && last != "\t" {
                        output.append(" ")
                    }
                } else {
                    output.append(" ")
                }
                skipFollowingSpaces = true
            } else if skipFollowingSpaces && (character == " " || character == "\t") {
                continue
            } else {
                skipFollowingSpaces = false
                output.append(character)
            }
        }

        return output
    }

    /// Returns true when macOS apps disagree on how many Backspace events delete `character`
    /// (newlines can merge/break rich-editor blocks or fail in prompts; multi-scalar grapheme clusters
    /// such as ZWJ emoji, flags, skin-tone modifiers, and NFD combining sequences vary across AppKit vs Chromium).
    static func isUnsafeToBackspace(_ character: Character) -> Bool {
        if character.isNewline { return true }
        return character.unicodeScalars.count > 1
    }

    // MARK: Private helpers

    private static func graphemeSlices(_ text: String) -> [Range<String.Index>] {
        var slices: [Range<String.Index>] = []
        slices.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(after: idx)
            slices.append(idx..<next)
            idx = next
        }
        return slices
    }
}

/// App-level safety policies for live in-field streaming.
public enum LiveStreamPolicy {
    /// Known macOS terminal emulators where live in-field streaming + backspacing is unsafe
    /// (raw newlines execute commands, TUI apps interpret keystrokes as commands, cross-line backspace fails).
    public static let blockedTerminalBundleIdentifiers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "io.alacritty",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
        "org.contourterminal.Contour",
        "com.panic.Prompt",
        "com.termius-dmg.mac",
        "com.cmuxterm.app",
        "sh.waveterm.Wave",
    ]

    private static let blockedTerminalBundleIdentifiersLowercased: Set<String> = Set(
        blockedTerminalBundleIdentifiers.map { $0.lowercased() }
    )

    /// Returns true if `bundleIdentifier` belongs to a known terminal emulator that should use Tier 3 fallback.
    public static func isBlockedTerminal(bundleIdentifier: String?) -> Bool {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        return blockedTerminalBundleIdentifiersLowercased.contains(raw.lowercased())
    }
}
