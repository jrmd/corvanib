import Foundation
import Combine
import Darwin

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
    @Published public var entries: [DictionaryEntry] {
        didSet {
            guard !isReloadingFromDisk else { return }
            schedulePersist()
        }
    }
    /// Entries that will actually be persisted (excludes blank editing rows).
    public var persistedCount: Int { Self.persistable(entries).count }
    public let fileURL: URL
    @Published public private(set) var persistenceError: String?
    /// When enabled, external edits to `fileURL` (atomic or in-place) automatically reload `entries`.
    public var enableFileWatching: Bool {
        didSet {
            guard enableFileWatching != oldValue else { return }
            if enableFileWatching {
                watcher.start()
            } else {
                watcher.stop()
            }
        }
    }
    private let writer: DictionaryWriter
    private let watcher: DictionaryFileWatcher
    private var readError: String?
    private var writeError: String?
    private var reloadError: String?
    private var deferringWrites = false
    private var isReloadingFromDisk = false
    private static let debounce: TimeInterval = 0.3

    public init(fileURL: URL? = nil, watchFile: Bool = true) {
        // The dev build (bundle id ending in ".dev") keeps its own dictionary so testing never edits the real one.
        let url = fileURL ?? AppStorage.shared.dictionaryDirectory().appendingPathComponent("dictionary.json")
        self.fileURL = url
        var initialData: Data?
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                entries = try JSONDecoder().decode([DictionaryEntry].self, from: data)
                initialData = data
            } catch {
                // Never let a later write land on top of a file we couldn't read: move it aside first.
                entries = []
                readError = Self.quarantine(url).map { "Your dictionary couldn't be read; the original was saved as \($0.lastPathComponent)." }
                    ?? "Your dictionary couldn't be read: \(error.localizedDescription)"
            }
        } else { entries = [] }

        let watcher = DictionaryFileWatcher(fileURL: url, initialData: initialData)
        self.watcher = watcher
        self.writer = DictionaryWriter(
            url: url,
            onBeforeWrite: { [weak watcher] data in watcher?.beginOwnWrite(data) },
            onAfterWrite: { [weak watcher] data, succeeded in watcher?.endOwnWrite(data, succeeded: succeeded) }
        )
        self.enableFileWatching = watchFile
        persistenceError = readError

        watcher.setEventHandler { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.handleWatchEvent(event) }
            }
        }
        if watchFile {
            watcher.start()
        }
    }

    deinit {
        watcher.stop()
        _ = writer.flush()
    }

    public func add(_ entry: DictionaryEntry) { entries.append(entry); flushIfNeeded() }
    public func remove(_ entry: DictionaryEntry) { entries.removeAll { $0.id == entry.id }; flushIfNeeded() }
    public func remove(id: UUID) { entries.removeAll { $0.id == id }; flushIfNeeded() }
    public func update(_ entry: DictionaryEntry) { if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries[i] = entry } }

    /// Adds a spelling or snippet, merges new heard variations into an existing spelling entry for the same word,
    /// or updates an entry whose `heard` matches ignoring case. Returns false when `heard` has no variations
    /// (unless `allowEmptyHeard` is true for a non-empty spelling entry).
    @discardableResult
    public func upsert(
        heard: String,
        replacement: String,
        caseSensitive: Bool = false,
        kind: DictionaryEntry.Kind = .spelling,
        allowEmptyHeard: Bool = false
    ) -> Bool {
        let variations = DictionaryEntry.parseVariations(heard)
        let replacement = kind == .snippet ? replacement : replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        let canUseEmptyHeard = allowEmptyHeard && kind == .spelling && !replacement.isEmpty
        guard !variations.isEmpty || canUseEmptyHeard else { return false }
        let normalizedHeard = variations.joined(separator: ", ")
        if kind == .spelling, !replacement.isEmpty,
           var existing = entries.first(where: { $0.kind == .spelling && $0.replacement.caseInsensitiveCompare(replacement) == .orderedSame }) {
            if !normalizedHeard.isEmpty {
                existing.mergeVariations(from: normalizedHeard)
            }
            existing.replacement = replacement
            existing.caseSensitive = caseSensitive
            existing.enabled = true
            update(existing)
            flush()
        } else if !normalizedHeard.isEmpty,
                  var existing = entries.first(where: { $0.kind == kind && $0.heard.caseInsensitiveCompare(normalizedHeard) == .orderedSame }) {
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
        if result.error == nil { reloadError = nil }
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

    private func refreshError() { persistenceError = writeError ?? readError ?? reloadError }

    private func handleWatchEvent(_ event: DictionaryFileWatcher.Event) {
        guard enableFileWatching else { return }
        switch event {
        case .updated(let decoded):
            writer.cancel()
            reloadError = nil
            if entries != decoded {
                isReloadingFromDisk = true
                defer { isReloadingFromDisk = false }
                entries = decoded
            }
            refreshError()
        case .invalid(let message):
            // Keep in-memory entries intact and never quarantine or overwrite on transient external edits.
            reloadError = "External change to dictionary couldn't be read: \(message)"
            refreshError()
        }
    }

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
    private let onBeforeWrite: ((Data) -> Void)?
    private let onAfterWrite: ((Data, Bool) -> Void)?
    private let lock = NSLock()
    private var pending: Data?
    private var scheduled = false

    init(
        url: URL,
        onBeforeWrite: ((Data) -> Void)? = nil,
        onAfterWrite: ((Data, Bool) -> Void)? = nil
    ) {
        self.url = url
        self.onBeforeWrite = onBeforeWrite
        self.onAfterWrite = onAfterWrite
    }

    /// Stores the newest payload. Returns true when the caller must schedule a flush.
    func stage(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending = data
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    /// Drops any pending write that has not been flushed yet.
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        pending = nil
        scheduled = false
    }

    /// Writes the pending payload, if any.
    func flush() -> (wrote: Bool, error: String?) {
        lock.lock()
        let data = pending
        pending = nil
        scheduled = false
        lock.unlock()
        guard let data else { return (false, nil) }
        onBeforeWrite?(data)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            onAfterWrite?(data, true)
            return (true, nil)
        } catch {
            onAfterWrite?(data, false)
            return (true, error.localizedDescription)
        }
    }
}

/// Event-driven watcher for `dictionary.json` using kqueue (`DispatchSourceFileSystemObject`).
/// Watches both the parent directory (for atomic rename/replace and creation) and the file itself
/// (for non-atomic in-place writes), with zero polling timers.
private final class DictionaryFileWatcher: @unchecked Sendable {
    enum Event: Sendable {
        case updated([DictionaryEntry])
        case invalid(String)
    }

    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
    }

    private struct FileStat: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let fileURL: URL
    private let parentURL: URL
    private let debounce: TimeInterval
    private let queue = DispatchQueue(label: "com.corvanib.dictionary-watcher", qos: .utility)
    private let lock = NSLock()

    private var isActive = false
    private var dirSource: DispatchSourceFileSystemObject?
    private var watchedDirPath: String?
    private var watchedDirID: FileIdentity?
    private var fileSource: DispatchSourceFileSystemObject?
    private var watchedFileID: FileIdentity?
    private var debounceItem: DispatchWorkItem?
    private var fileEventPending = false
    private var inFlightWrite = false
    private var lastKnownData: Data?
    private var lastStat: FileStat?
    private var lastReadWasInvalid = false
    private var eventHandler: ((Event) -> Void)?

    init(fileURL: URL, initialData: Data?, debounce: TimeInterval = 0.25) {
        self.fileURL = fileURL
        self.parentURL = fileURL.deletingLastPathComponent()
        self.debounce = debounce
        self.lastKnownData = initialData
        self.lastStat = initialData != nil ? Self.fileStat(atPath: fileURL.path) : nil
    }

    deinit {
        stop()
    }

    func setEventHandler(_ handler: @escaping (Event) -> Void) {
        lock.lock()
        eventHandler = handler
        lock.unlock()
    }

    func start() {
        lock.lock()
        guard !isActive else { lock.unlock(); return }
        isActive = true
        let toCancel = attachLocked()
        lock.unlock()
        for source in toCancel { source.cancel() }
    }

    func stop() {
        lock.lock()
        isActive = false
        debounceItem?.cancel()
        debounceItem = nil
        fileEventPending = false
        let sources = [dirSource, fileSource].compactMap { $0 }
        dirSource = nil
        watchedDirPath = nil
        watchedDirID = nil
        fileSource = nil
        watchedFileID = nil
        lock.unlock()
        for source in sources { source.cancel() }
    }

    func beginOwnWrite(_ data: Data) {
        lock.lock()
        inFlightWrite = true
        lock.unlock()
    }

    func endOwnWrite(_ data: Data, succeeded: Bool) {
        lock.lock()
        inFlightWrite = false
        var toCancel: [DispatchSourceFileSystemObject] = []
        if succeeded {
            lastKnownData = data
            lastReadWasInvalid = false
            lastStat = Self.fileStat(atPath: fileURL.path)
            if isActive {
                toCancel = attachLocked()
            }
        }
        lock.unlock()
        for source in toCancel { source.cancel() }
    }

    private func handleDirectoryEvent() {
        lock.lock()
        guard isActive else { lock.unlock(); return }
        let targetParentPath = parentURL.standardizedFileURL.path
        if watchedDirPath != targetParentPath {
            // Watching an ancestor while parentURL doesn't exist yet; ignore unrelated sibling activity.
            let nearestPath = Self.nearestExistingDirectory(startingAt: parentURL)?.url.path
            if nearestPath == watchedDirPath {
                lock.unlock()
                return
            }
        }
        scheduleDebouncedEvaluateLocked()
        lock.unlock()
    }

    private func handleFileEvent() {
        lock.lock()
        guard isActive else { lock.unlock(); return }
        fileEventPending = true
        scheduleDebouncedEvaluateLocked()
        lock.unlock()
    }

    private func scheduleDebouncedEvaluateLocked() {
        guard isActive else { return }
        debounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.evaluate()
        }
        debounceItem = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    private func evaluate() {
        lock.lock()
        guard isActive else { lock.unlock(); return }
        debounceItem = nil
        if inFlightWrite {
            scheduleDebouncedEvaluateLocked()
            lock.unlock()
            return
        }
        let hadFileEvent = fileEventPending
        fileEventPending = false
        let toCancel = attachLocked()
        let currentStat = Self.fileStat(atPath: fileURL.path)
        let previousStat = lastStat
        let previousData = lastKnownData
        let previousWasInvalid = lastReadWasInvalid
        let handler = eventHandler
        lock.unlock()

        for source in toCancel { source.cancel() }

        guard let currentStat else {
            return
        }

        // Skip reading dictionary.json when a sibling file changed (e.g. stats.json) and our stat is unchanged.
        if !hadFileEvent, let previousStat, currentStat == previousStat {
            return
        }

        guard let diskData = try? Data(contentsOf: fileURL) else { return }

        if diskData == previousData && !previousWasInvalid {
            lock.lock()
            lastStat = currentStat
            lock.unlock()
            return
        }

        do {
            let decoded = try JSONDecoder().decode([DictionaryEntry].self, from: diskData)
            lock.lock()
            guard isActive else { lock.unlock(); return }
            if inFlightWrite || lastKnownData != previousData {
                lock.unlock()
                return
            }
            lastKnownData = diskData
            lastStat = currentStat
            lastReadWasInvalid = false
            lock.unlock()
            handler?(.updated(decoded))
        } catch {
            lock.lock()
            guard isActive else { lock.unlock(); return }
            if inFlightWrite || lastKnownData != previousData {
                lock.unlock()
                return
            }
            lastStat = currentStat
            lastReadWasInvalid = true
            lock.unlock()
            handler?(.invalid(error.localizedDescription))
        }
    }

    private func attachLocked() -> [DispatchSourceFileSystemObject] {
        var cancelled: [DispatchSourceFileSystemObject] = []

        if let targetDir = Self.nearestExistingDirectory(startingAt: parentURL) {
            if watchedDirPath != targetDir.url.path || watchedDirID != targetDir.identity || dirSource == nil {
                if let old = dirSource { cancelled.append(old) }
                dirSource = nil
                watchedDirPath = nil
                watchedDirID = nil

                let fd = open(targetDir.url.path, O_EVTONLY)
                if fd >= 0 {
                    let source = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: fd,
                        eventMask: [.write, .delete, .rename],
                        queue: queue
                    )
                    source.setEventHandler { [weak self] in
                        self?.handleDirectoryEvent()
                    }
                    source.setCancelHandler { Darwin.close(fd) }
                    dirSource = source
                    watchedDirPath = targetDir.url.path
                    watchedDirID = targetDir.identity
                    source.resume()
                }
            }
        } else if let old = dirSource {
            cancelled.append(old)
            dirSource = nil
            watchedDirPath = nil
            watchedDirID = nil
        }

        if let stat = Self.fileStat(atPath: fileURL.path) {
            let fileID = FileIdentity(dev: stat.dev, ino: stat.ino)
            if watchedFileID != fileID || fileSource == nil {
                if let old = fileSource { cancelled.append(old) }
                fileSource = nil
                watchedFileID = nil

                let fd = open(fileURL.path, O_EVTONLY)
                if fd >= 0 {
                    let source = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: fd,
                        eventMask: [.write, .extend, .delete, .rename, .attrib],
                        queue: queue
                    )
                    source.setEventHandler { [weak self] in
                        self?.handleFileEvent()
                    }
                    source.setCancelHandler { Darwin.close(fd) }
                    fileSource = source
                    watchedFileID = fileID
                    source.resume()
                }
            }
        } else if let old = fileSource {
            cancelled.append(old)
            fileSource = nil
            watchedFileID = nil
        }

        return cancelled
    }

    private static func fileStat(atPath path: String) -> FileStat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStat(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private static func directoryIdentity(atPath path: String) -> FileIdentity? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return FileIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    private static func nearestExistingDirectory(startingAt dir: URL) -> (url: URL, identity: FileIdentity)? {
        var candidate = dir.standardizedFileURL
        while true {
            if let identity = directoryIdentity(atPath: candidate.path) {
                return (candidate, identity)
            }
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return nil }
            candidate = parent
        }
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
        guard !text.isEmpty, !entries.isEmpty else { return (text, utf16Offsets) }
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
        guard !matches.isEmpty else { return (text, utf16Offsets) }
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

/// Compiled patterns keyed by (heard, caseSensitive). Bounded with generous capacity so large dictionaries never thrash.
private final class RegexCache: @unchecked Sendable {
    static let shared = RegexCache()
    private let lock = NSLock()
    private var storage: [String: NSRegularExpression] = [:]
    private let limit = 2048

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
    private static let nonAlphanumeric = CharacterSet.letters.union(.decimalDigits).inverted

    /// Unique words in order of first use, without outer punctuation; inner apostrophes and hyphens stay.
    public static func tokens(in text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let word = raw.trimmingCharacters(in: nonAlphanumeric)
            return word.isEmpty || !seen.insert(word.lowercased()).inserted ? nil : word
        }
    }
}
