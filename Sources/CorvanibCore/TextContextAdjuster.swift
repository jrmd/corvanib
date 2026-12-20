import Foundation

/// Text surrounding the insertion point, read from the focused input field before pasting.
public struct TextContext: Equatable, Sendable {
    /// Characters immediately preceding the caret (or selection start).
    public var before: String
    /// Characters immediately following the caret (or selection end).
    public var after: String

    public init(before: String = "", after: String = "") {
        self.before = before
        self.after = after
    }
}

/// Adjusts spacing and leading capitalization of dictated text to fit smoothly into surrounding text.
public enum TextContextAdjuster {
    /// Dictated text starting with one of these attaches directly to the preceding character with no inserted space.
    private static let leadingAttachedPunctuation: Set<Character> = [
        ",", ".", "?", "!", ":", ";", ")", "]", "}", "”", "’", "…",
    ]
    /// Trailing characters after which a new word needs a leading space (quotes are handled separately to tell open from close).
    private static let trailingSpaceTriggers: Set<Character> = [
        ".", ",", ";", ":", "!", "?", ")", "]", "}", "”", "’", "…", "%",
    ]
    /// Characters that precede an opening straight quote rather than a closing one.
    private static let openingQuotePredecessors: Set<Character> = [
        "(", "[", "{", "“", "‘", "<", "—", "–", "-",
    ]
    private static let openingBrackets: Set<Character> = ["(", "[", "{"]
    private static let closingWrappers: Set<Character> = [")", "]", "}", "”", "’"]
    private static let terminalPunctuation: Set<Character> = [".", "!", "?", "…"]
    private static let bulletMarkers: Set<Character> = ["-", "*", "•", "–"]
    private static let trailingAttachedAfter: Set<Character> = [
        ",", ".", "?", "!", ":", ";", ")", "]", "}", "”", "’", "\"", "'", "-", "—", "–", "/", "…",
    ]
    private static let trailingNoSpaceEndings: Set<Character> = [
        "(", "[", "{", "“", "‘", "-", "/",
    ]
    private static let firstPersonPronouns: Set<String> = [
        "I", "I'm", "I've", "I'll", "I'd",
    ]

    public static func adjust(
        _ dictated: String,
        context: TextContext?,
        dictionary: [DictionaryEntry] = []
    ) -> String {
        guard let context else { return dictated }
        return adjust(dictated, before: context.before, after: context.after, dictionary: dictionary)
    }

    public static func adjust(
        _ dictated: String,
        before: String?,
        after: String? = nil,
        dictionary: [DictionaryEntry] = []
    ) -> String {
        guard !dictated.isEmpty else { return "" }
        guard dictated.contains(where: { !$0.isWhitespace && !$0.isNewline }) else { return dictated }

        var result = dictated

        // Avoid double horizontal spaces when the field already ends with a space/tab.
        if let before, let last = before.last, isHorizontalSpace(last) {
            result = dropLeadingHorizontalSpace(result)
        }

        // Avoid double horizontal spaces when the text after the caret already starts with a space/tab.
        if let after, let first = after.first, isHorizontalSpace(first) {
            result = dropTrailingHorizontalSpace(result)
        }

        guard !result.isEmpty else { return "" }

        if shouldLowercaseLeadingLetter(before: before) {
            result = lowercaseLeadingLetterIfAppropriate(result, dictionary: dictionary)
        }

        if needsLeadingSpace(before: before, dictated: result) {
            result = " " + result
        }

        if needsTrailingSpace(dictated: result, after: after) {
            result += " "
        }

        return result
    }

    // MARK: Spacing

    private static func needsLeadingSpace(before: String?, dictated: String) -> Bool {
        guard let before, let last = before.last, let first = dictated.first else { return false }
        if last.isWhitespace || last.isNewline || first.isWhitespace || first.isNewline { return false }
        if leadingAttachedPunctuation.contains(first) { return false }
        if first == "'", isWordCharacter(last) { return false }
        if isWordCharacter(last) || trailingSpaceTriggers.contains(last) { return true }
        if last == "\"" || last == "'" {
            return isClosingStraightQuote(in: before)
        }
        return false
    }

    private static func needsTrailingSpace(dictated: String, after: String?) -> Bool {
        guard let after, let afterFirst = after.first, let last = dictated.last else { return false }
        if afterFirst.isWhitespace || afterFirst.isNewline || last.isWhitespace || last.isNewline { return false }
        if trailingAttachedAfter.contains(afterFirst) { return false }
        if trailingNoSpaceEndings.contains(last) { return false }
        if isWordCharacter(last) || trailingSpaceTriggers.contains(last) { return true }
        if last == "\"" || last == "'" { return isClosingStraightQuote(in: dictated) }
        return false
    }

    // MARK: Casing

    private static func shouldLowercaseLeadingLetter(before: String?) -> Bool {
        guard let before, !before.isEmpty else { return false }
        let trimmed = dropTrailingHorizontalSpace(before)
        guard let last = trimmed.last else { return false }

        if last.isNewline || terminalPunctuation.contains(last) || last == ":" { return false }
        if last == "“" || last == "‘" { return false }

        if last == "\"" || last == "'" {
            // Opening quote starts a new clause/dialogue; closing quote continues unless terminal punctuation sits inside it.
            guard isClosingStraightQuote(in: trimmed) else { return false }
            return !endsWithTerminalInsideWrappers(trimmed)
        }

        if closingWrappers.contains(last) {
            return !endsWithTerminalInsideWrappers(trimmed)
        }

        if openingBrackets.contains(last) {
            let prior = dropTrailingHorizontalSpace(String(trimmed.dropLast()))
            guard let priorLast = prior.last else { return false }
            if priorLast.isNewline || terminalPunctuation.contains(priorLast) || priorLast == ":" { return false }
            return true
        }

        if bulletMarkers.contains(last), isAtStartOfLine(trimmed.dropLast()) {
            return false
        }

        if isWordCharacter(last) || last == "," || last == ";" || last == "—" || last == "–" || last == "-" || last == "/" {
            return true
        }

        return false
    }

    internal static func lowercaseLeadingLetterIfAppropriate(_ text: String, dictionary: [DictionaryEntry]) -> String {
        guard let start = text.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) else { return text }
        let firstChar = text[start]
        guard firstChar.isUppercase else { return text }
        let content = text[start...]
        if shouldPreserveCapitalization(of: content, dictionary: dictionary) { return text }

        let lowered = String(firstChar).lowercased()
        let next = text.index(after: start)
        return String(text[..<start]) + lowered + String(text[next...])
    }

    private static func shouldPreserveCapitalization(of content: Substring, dictionary: [DictionaryEntry]) -> Bool {
        let word = leadingWord(of: content)
        let normalizedPronoun = word.replacingOccurrences(of: "’", with: "'")
        if firstPersonPronouns.contains(normalizedPronoun) { return true }

        // Acronyms (API, HTTP, APIs) and CamelCase/PascalCase identifiers (GitHub, SwiftUI, MacBook).
        if word.dropFirst().contains(where: \.isUppercase) { return true }

        // Dotted initialisms like U.S. or A.I.
        if isDottedInitialism(content) { return true }

        // Enabled case-sensitive or capitalized proper-noun spelling entries (never multi-line/template snippets).
        for entry in dictionary where entry.enabled && !entry.isSnippet {
            let term = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            guard entry.caseSensitive || term.first?.isUppercase == true else { continue }
            if matchesPrefixAtWordBoundary(content, prefix: term) { return true }
        }

        return false
    }

    private static func leadingWord(of text: Substring) -> String {
        var chars: [Character] = []
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isLetter || ch.isNumber {
                chars.append(ch)
            } else if (ch == "'" || ch == "’"), !chars.isEmpty {
                let next = text.index(after: index)
                if next < text.endIndex, text[next].isLetter {
                    chars.append(ch)
                } else {
                    break
                }
            } else {
                break
            }
            index = text.index(after: index)
        }
        return String(chars)
    }

    private static func isDottedInitialism(_ text: Substring) -> Bool {
        var idx = text.startIndex
        guard idx < text.endIndex, text[idx].isUppercase else { return false }
        idx = text.index(after: idx)
        guard idx < text.endIndex, text[idx] == "." else { return false }
        idx = text.index(after: idx)
        guard idx < text.endIndex, text[idx].isUppercase else { return false }
        return true
    }

    private static func matchesPrefixAtWordBoundary(_ content: Substring, prefix: String) -> Bool {
        guard content.hasPrefix(prefix) else { return false }
        let afterIndex = content.index(content.startIndex, offsetBy: prefix.count)
        guard afterIndex < content.endIndex else { return true }
        let next = content[afterIndex]
        return !next.isLetter && !next.isNumber
    }

    // MARK: Character helpers

    private static func isClosingStraightQuote(in text: String) -> Bool {
        guard let prev = text.dropLast().last else { return false }
        if prev.isWhitespace || prev.isNewline || openingQuotePredecessors.contains(prev) { return false }
        return true
    }

    private static func endsWithTerminalInsideWrappers(_ text: String) -> Bool {
        var slice = text[...]
        while let last = slice.last, closingWrappers.contains(last) || last == "\"" || last == "'" {
            slice = slice.dropLast()
        }
        guard let inner = slice.last else { return true }
        return inner.isNewline || terminalPunctuation.contains(inner)
    }

    private static func isAtStartOfLine(_ prefix: Substring) -> Bool {
        for ch in prefix.reversed() {
            if ch.isNewline { return true }
            if !isHorizontalSpace(ch) { return false }
        }
        return true
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func isHorizontalSpace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func dropLeadingHorizontalSpace(_ text: String) -> String {
        var idx = text.startIndex
        while idx < text.endIndex, isHorizontalSpace(text[idx]) {
            idx = text.index(after: idx)
        }
        return String(text[idx...])
    }

    private static func dropTrailingHorizontalSpace(_ text: String) -> String {
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            guard isHorizontalSpace(text[prev]) else { break }
            idx = prev
        }
        return String(text[..<idx])
    }
}
