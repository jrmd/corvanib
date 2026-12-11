import Foundation
import Combine

public struct DictionaryEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
        case spelling
        case snippet
    }

    public var id: UUID
    public var heard: String
    public var replacement: String
    public var caseSensitive: Bool
    public var enabled: Bool
    public var kind: Kind

    public var isSnippet: Bool {
        get { kind == .snippet }
        set { kind = newValue ? .snippet : .spelling }
    }

    public init(id: UUID = UUID(), heard: String, replacement: String, caseSensitive: Bool = false, enabled: Bool = true, kind: Kind = .spelling) {
        self.id = id; self.heard = heard; self.replacement = replacement; self.caseSensitive = caseSensitive; self.enabled = enabled; self.kind = kind
    }

    private enum CodingKeys: String, CodingKey { case id, heard, replacement, caseSensitive, enabled, kind, isSnippet }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        heard = try c.decode(String.self, forKey: .heard); replacement = try c.decode(String.self, forKey: .replacement)
        caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        if let decodedKind = try c.decodeIfPresent(Kind.self, forKey: .kind) {
            kind = decodedKind
        } else if let legacyFlag = try c.decodeIfPresent(Bool.self, forKey: .isSnippet) {
            kind = legacyFlag ? .snippet : .spelling
        } else {
            kind = .spelling
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(heard, forKey: .heard)
        try c.encode(replacement, forKey: .replacement)
        try c.encode(caseSensitive, forKey: .caseSensitive)
        try c.encode(enabled, forKey: .enabled)
        if kind != .spelling {
            try c.encode(kind, forKey: .kind)
        }
    }

    /// Comma-separated heard variations, trimmed with empty fragments dropped.
    public var heardVariations: [String] { Self.parseVariations(heard) }

    public static func parseVariations(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Appends any new comma-separated variations not already present (ignoring case).
    public mutating func mergeVariations(from incoming: String) {
        var list = heardVariations
        for candidate in Self.parseVariations(incoming) {
            if !list.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                list.append(candidate)
            }
        }
        heard = list.joined(separator: ", ")
    }
}

@MainActor public final class DictionaryStore: ObservableObject {
    @Published public var entries: [DictionaryEntry] { didSet { schedulePersist() } }
    /// Entries that will actually be persisted (excludes blank editing rows).
    public var persistedCount: Int { Self.persistable(entries).count }
    public let fileURL: URL
    @Published public private(set) var persistenceError: String?
    private let writer: DictionaryWriter
    private var readError: String?
    private var writeError: String?
    private var deferringWrites = false
    private static let debounce: TimeInterval = 0.3

    public init(fileURL: URL? = nil) {
        // The dev build (bundle id ending in ".dev") keeps its own dictionary so testing never edits the real one.
        let url = fileURL ?? AppStorage.shared.dictionaryDirectory().appendingPathComponent("dictionary.json")
        self.fileURL = url
        self.writer = DictionaryWriter(url: url)
        if FileManager.default.fileExists(atPath: url.path) {
            do { entries = try JSONDecoder().decode([DictionaryEntry].self, from: Data(contentsOf: url)) }
            catch {
                // Never let a later write land on top of a file we couldn't read: move it aside first.
                entries = []
                readError = Self.quarantine(url).map { "Your dictionary couldn't be read; the original was saved as \($0.lastPathComponent)." }
                    ?? "Your dictionary couldn't be read: \(error.localizedDescription)"
            }
        } else { entries = [] }
        persistenceError = readError
    }

    deinit { _ = writer.flush() }

    public func add(_ entry: DictionaryEntry) { entries.append(entry); flushIfNeeded() }
    public func remove(_ entry: DictionaryEntry) { entries.removeAll { $0.id == entry.id }; flushIfNeeded() }
    public func remove(id: UUID) { entries.removeAll { $0.id == id }; flushIfNeeded() }
    public func update(_ entry: DictionaryEntry) { if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries[i] = entry } }

    /// Adds a spelling or snippet, merges new heard variations into an existing spelling entry for the same word,
    /// or updates an entry whose `heard` matches ignoring case. Returns false when `heard` has no variations.
    @discardableResult
    public func upsert(heard: String, replacement: String, caseSensitive: Bool = false, kind: DictionaryEntry.Kind = .spelling) -> Bool {
        let variations = DictionaryEntry.parseVariations(heard)
        let replacement = kind == .snippet ? replacement : replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !variations.isEmpty else { return false }
        let normalizedHeard = variations.joined(separator: ", ")
        if kind == .spelling, !replacement.isEmpty,
           var existing = entries.first(where: { $0.kind == .spelling && $0.replacement.caseInsensitiveCompare(replacement) == .orderedSame }) {
            existing.mergeVariations(from: normalizedHeard)
            existing.replacement = replacement
            existing.caseSensitive = caseSensitive
            existing.enabled = true
            update(existing)
            flush()
        } else if var existing = entries.first(where: { $0.kind == kind && $0.heard.caseInsensitiveCompare(normalizedHeard) == .orderedSame }) {
            existing.replacement = replacement; existing.caseSensitive = caseSensitive; existing.enabled = true
            update(existing)
            flush()
        } else {
            add(DictionaryEntry(heard: normalizedHeard, replacement: replacement, caseSensitive: caseSensitive, kind: kind))
        }
        return true
    }

    /// Replaces the whole dictionary with the JSON file's contents.
    public func `import`(from url: URL) throws {
        entries = try JSONDecoder().decode([DictionaryEntry].self, from: Data(contentsOf: url))
        flush()
    }

    /// Imports a JSON dictionary, either replacing everything or merging on `heard` (ignoring case, like CSV). Returns how many entries were applied.
    @discardableResult
    public func importJSON(from url: URL, replacing: Bool) throws -> Int {
        let incoming = try JSONDecoder().decode([DictionaryEntry].self, from: Data(contentsOf: url))
        if replacing { entries = incoming; flush(); return incoming.count }
        var applied = 0
        batching {
            for entry in incoming {
                guard !entry.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if var existing = entries.first(where: { $0.heard.caseInsensitiveCompare(entry.heard) == .orderedSame && $0.kind == entry.kind }) {
                    existing.replacement = entry.replacement; existing.caseSensitive = entry.caseSensitive; existing.enabled = entry.enabled; existing.kind = entry.kind
                    update(existing)
                } else {
                    add(entry)
                }
                applied += 1
            }
        }
        return applied
    }

    public func export(to url: URL) throws { try JSONEncoder.pretty.encode(Self.persistable(entries)).write(to: url, options: .atomic) }

    /// Writes any pending change to disk immediately.
    public func flush() {
        let result = writer.flush()
        guard result.wrote else { return }
        writeError = result.error.map { "Your dictionary couldn't be saved: \($0)" }
        refreshError()
    }

    /// Runs `body` with writes coalesced into a single flush at the end.
    func batching(_ body: () throws -> Void) rethrows {
        deferringWrites = true
        defer { deferringWrites = false; flush() }
        try body()
    }

    /// Rows the UI creates while editing (both fields blank) stay in memory but are never written.
    static func persistable(_ entries: [DictionaryEntry]) -> [DictionaryEntry] {
        entries.filter { !($0.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
    }

    private func flushIfNeeded() { if !deferringWrites { flush() } }

    private func refreshError() { persistenceError = writeError ?? readError }

    /// Coalesces keystroke-rate edits into one write per debounce window.
    private func schedulePersist() {
        guard let data = try? JSONEncoder.pretty.encode(Self.persistable(entries)) else {
            writeError = "Your dictionary couldn't be saved: the entries couldn't be encoded."
            refreshError()
            return
        }
        guard writer.stage(data) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    /// Moves an unreadable dictionary aside so the next write can't destroy it.
    private static func quarantine(_ url: URL) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        var target = url.appendingPathExtension("corrupt-\(stamp)")
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = url.appendingPathExtension("corrupt-\(stamp)-\(attempt)"); attempt += 1
        }
        do { try FileManager.default.moveItem(at: url, to: target); return target } catch { return nil }
    }
}

/// Holds the newest encoded dictionary and writes it at most once per debounce window.
private final class DictionaryWriter: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var pending: Data?
    private var scheduled = false

    init(url: URL) { self.url = url }

    /// Stores the newest payload. Returns true when the caller must schedule a flush.
    func stage(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending = data
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    /// Writes the pending payload, if any.
    func flush() -> (wrote: Bool, error: String?) {
        lock.lock()
        let data = pending
        pending = nil
        scheduled = false
        lock.unlock()
        guard let data else { return (false, nil) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return (true, nil)
        } catch { return (true, error.localizedDescription) }
    }
}

private extension JSONEncoder { static var pretty: JSONEncoder { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e } }

public enum DictionaryReplacer {
    /// Matches against the original input once, so replacements never cascade.
    /// Exact matches (including snippets and multi-word phrases) take priority over phonetic fuzzy matching.
    public static func apply(
        _ text: String,
        entries: [DictionaryEntry],
        fuzzyMatching: Bool = true,
        date: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        applyMappingOffsets(
            text,
            entries: entries,
            fuzzyMatching: fuzzyMatching,
            utf16Offsets: [],
            date: date,
            locale: locale,
            timeZone: timeZone
        ).text
    }

    /// Applies dictionary replacements like `apply` and remaps a sorted list of UTF-16 offsets in `text`
    /// onto the corresponding UTF-16 offsets in the returned string.
    static func applyMappingOffsets(
        _ text: String,
        entries: [DictionaryEntry],
        fuzzyMatching: Bool = true,
        utf16Offsets: [Int],
        date: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> (text: String, utf16Offsets: [Int]) {
        let candidates: [(entryIndex: Int, varIndex: Int, heard: String, entry: DictionaryEntry)] = entries
            .enumerated()
            .filter { $0.element.enabled }
            .flatMap { entryIndex, entry in
                entry.heardVariations.enumerated().map { (entryIndex, $0.offset, $0.element, entry) }
            }
            .sorted {
                let a = $0.heard.utf16.count, b = $1.heard.utf16.count
                if a != b { return a > b }
                if $0.entryIndex != $1.entryIndex { return $0.entryIndex < $1.entryIndex }
                return $0.varIndex < $1.varIndex
            }
        let ns = text as NSString
        var matches: [(range: NSRange, replacement: String)] = []
        for candidate in candidates {
            guard let regex = RegexCache.shared.regex(for: candidate.heard, caseSensitive: candidate.entry.caseSensitive) else { continue }
            for result in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard !overlaps(matches, result.range) else { continue }
                let resolved = candidate.entry.isSnippet
                    ? SnippetExpander.expand(candidate.entry.replacement, date: date, locale: locale, timeZone: timeZone)
                    : candidate.entry.replacement
                insert((result.range, resolved), into: &matches)
            }
        }
        if fuzzyMatching {
            let fuzzy = PhoneticMatcher.fuzzyMatches(in: text, entries: entries, occupied: matches)
            for match in fuzzy where !overlaps(matches, match.range) {
                insert(match, into: &matches)
            }
        }
        let output = NSMutableString(string: text)
        for match in matches.reversed() { output.replaceCharacters(in: match.range, with: match.replacement) }
        let remapped = mapUTF16Offsets(utf16Offsets, through: matches)
        return (output as String, remapped)
    }

    private static func mapUTF16Offsets(
        _ offsets: [Int],
        through matches: [(range: NSRange, replacement: String)]
    ) -> [Int] {
        guard !offsets.isEmpty, !matches.isEmpty else { return offsets }
        return offsets.map { pos in
            var delta = 0
            for match in matches {
                let end = match.range.location + match.range.length
                let replacementLen = (match.replacement as NSString).length
                if end <= pos {
                    delta += replacementLen - match.range.length
                } else if match.range.location < pos {
                    return match.range.location + delta + replacementLen
                } else {
                    break
                }
            }
            return pos + delta
        }
    }

    /// `matches` is sorted by location and never overlaps, so only the neighbours can collide.
    private static func overlaps(_ matches: [(range: NSRange, replacement: String)], _ range: NSRange) -> Bool {
        let index = insertionIndex(matches, range.location)
        if index < matches.count, NSIntersectionRange(matches[index].range, range).length > 0 { return true }
        if index > 0, NSIntersectionRange(matches[index - 1].range, range).length > 0 { return true }
        return false
    }

    private static func insert(_ match: (range: NSRange, replacement: String), into matches: inout [(range: NSRange, replacement: String)]) {
        matches.insert(match, at: insertionIndex(matches, match.range.location))
    }

    private static func insertionIndex(_ matches: [(range: NSRange, replacement: String)], _ location: Int) -> Int {
        var low = 0, high = matches.count
        while low < high {
            let mid = (low + high) / 2
            if matches[mid].range.location < location { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// Compiled patterns keyed by (heard, caseSensitive). Bounded: a full dictionary swap just drops the cache.
private final class RegexCache: @unchecked Sendable {
    static let shared = RegexCache()
    private let lock = NSLock()
    private var storage: [String: NSRegularExpression] = [:]
    private let limit = 256

    func regex(for heard: String, caseSensitive: Bool) -> NSRegularExpression? {
        let key = "\(caseSensitive ? 1 : 0)\u{1}\(heard)"
        lock.lock()
        if let cached = storage[key] { lock.unlock(); return cached }
        lock.unlock()
        let escaped = NSRegularExpression.escapedPattern(for: heard)
        // Only forbids adjacent word characters, so "C++" and ".NET" still match at their edges.
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}_])" + escaped + "(?![\\p{L}\\p{M}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive]) else { return nil }
        lock.lock()
        if storage.count >= limit { storage.removeAll(keepingCapacity: true) }
        storage[key] = regex
        lock.unlock()
        return regex
    }
}

public enum DictationWords {
    /// Unique words in order of first use, without outer punctuation; inner apostrophes and hyphens stay.
    public static func tokens(in text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let word = raw.trimmingCharacters(in: CharacterSet.letters.union(.decimalDigits).inverted)
            return word.isEmpty || !seen.insert(word.lowercased()).inserted ? nil : word
        }
    }
}
