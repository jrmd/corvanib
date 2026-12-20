import Foundation

/// Manages Quill's user-visible Markdown notes folder, atomic writes, Trash deletion, search, and live folder watching.
public final class NoteStore: @unchecked Sendable {
    public static let folderDefaultsKey = "quillNotesFolder"

    private struct CachedNoteEntry {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let summary: NoteSummary
        let body: String
    }

    private let lock = NSLock()
    private let defaultDirectory: URL?
    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private var fileCache: [String: CachedNoteEntry] = [:]

    public init(
        defaultDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.defaultDirectory = defaultDirectory
        self.userDefaults = userDefaults
        self.fileManager = fileManager
    }

    public var directory: URL {
        lock.withLock {
            if let custom = userDefaults.string(forKey: Self.folderDefaultsKey),
               !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return URL(fileURLWithPath: custom, isDirectory: true)
            }
            return defaultDirectory ?? AppStorage.shared.defaultNotesDirectory()
        }
    }

    public var isUsingCustomDirectory: Bool {
        lock.withLock {
            guard let custom = userDefaults.string(forKey: Self.folderDefaultsKey) else { return false }
            return !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public func setDirectory(_ url: URL?) {
        lock.withLock {
            if let url {
                userDefaults.set(url.standardizedFileURL.path, forKey: Self.folderDefaultsKey)
            } else {
                userDefaults.removeObject(forKey: Self.folderDefaultsKey)
            }
        }
        DiagnosticLog.log(.app, "quill notes folder updated custom=\(url != nil)")
    }

    public func ensureDirectoryExists() throws {
        let dir = directory
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Listing, Loading & Search

    /// Lists all `.md` files in the notes folder sorted pinned-first, then newest `updatedAt` first.
    /// Returns `[]` if the folder does not exist yet (without creating it).
    public func listNotes() throws -> [NoteSummary] {
        try listNotesWithFullText().summaries
    }

    /// Loads summaries and a full-text lookup dictionary (keyed by note ID) in a single pass for fast sidebar search.
    /// Uses per-file `(inode, size, mtime)` caching so unchanged `.md` files are not re-read or re-parsed on reloads.
    public func listNotesWithFullText() throws -> (summaries: [NoteSummary], fullTextByID: [UUID: String]) {
        let dir = directory
        guard fileManager.fileExists(atPath: dir.path) else {
            lock.withLock { fileCache.removeAll(keepingCapacity: false) }
            return ([], [:])
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        let items = try fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        let existingCache = lock.withLock { fileCache }
        var nextCache: [String: CachedNoteEntry] = [:]
        nextCache.reserveCapacity(items.count)

        var summaries: [NoteSummary] = []
        var fullTextByID: [UUID: String] = [:]
        summaries.reserveCapacity(items.count)
        fullTextByID.reserveCapacity(items.count)

        for url in items where url.pathExtension.lowercased() == "md" {
            let path = url.path
            var st = Darwin.stat()
            guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let inode = UInt64(st.st_ino)
            let size = Int64(st.st_size)
            let mtimeSec = st.st_mtimespec.tv_sec
            let mtimeNsec = st.st_mtimespec.tv_nsec

            if let cached = existingCache[path],
               cached.inode == inode,
               cached.size == size,
               cached.mtimeSec == mtimeSec,
               cached.mtimeNsec == mtimeNsec {
                nextCache[path] = cached
                summaries.append(cached.summary)
                fullTextByID[cached.summary.id] = cached.body
                continue
            }

            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let doc = NoteMarkdownCodec.decode(raw, fileURL: url)
            let modifiedAt = Date(timeIntervalSince1970: Double(mtimeSec) + Double(mtimeNsec) / 1_000_000_000.0)
            let summary = doc.makeSummary(fileURL: url, modifiedAt: modifiedAt)
            let entry = CachedNoteEntry(
                inode: inode,
                size: size,
                mtimeSec: mtimeSec,
                mtimeNsec: mtimeNsec,
                summary: summary,
                body: doc.body
            )
            nextCache[path] = entry
            summaries.append(summary)
            fullTextByID[doc.id] = doc.body
        }

        lock.withLock { fileCache = nextCache }
        summaries.sort(by: NoteSummary.defaultSortComparator)
        return (summaries, fullTextByID)
    }

    /// Searches notes on disk matching optional `selectedTag` and `query` across title, snippet, tags, and full body text.
    public func searchNotes(query: String, selectedTag: String? = nil) throws -> [NoteSummary] {
        let loaded = try listNotesWithFullText()
        return NoteSummary.filter(loaded.summaries, query: query, selectedTag: selectedTag, fullTextByID: loaded.fullTextByID)
    }

    public func load(at url: URL) throws -> NoteDocument {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return NoteMarkdownCodec.decode(raw, fileURL: url)
    }

    public func loadRawMarkdown(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - CRUD & Mutations

    /// Creates and immediately persists a new `.md` note in the notes directory.
    @discardableResult
    public func createNote(
        title: String = "",
        body: String = "",
        isPinned: Bool = false,
        tags: [String] = [],
        now: Date = Date()
    ) throws -> NoteDocument {
        let doc = NoteDocument(
            title: title,
            body: body,
            createdAt: now,
            updatedAt: now,
            isPinned: isPinned,
            tags: tags
        )
        return try save(doc)
    }

    /// Saves a `NoteDocument` atomically as `.md` on disk. Assigns a collision-safe filename if `fileURL` is `nil`.
    @discardableResult
    public func save(_ document: NoteDocument, touchUpdatedAt: Bool = false, now: Date = Date()) throws -> NoteDocument {
        try ensureDirectoryExists()
        var toSave = document
        if touchUpdatedAt {
            toSave.updatedAt = now
        }
        let targetURL = toSave.fileURL ?? uniqueFileURL(forTitle: toSave.displayTitle)
        let markdown = NoteMarkdownCodec.encode(toSave)
        let data = Data(markdown.utf8)
        try data.write(to: targetURL, options: .atomic)
        toSave.fileURL = targetURL
        DiagnosticLog.log(.app, "saved quill note bytes=\(data.count) pinned=\(toSave.isPinned)")
        return toSave
    }

    /// Generates a collision-safe `.md` URL in `folder` (`-2`, `-3`, … if the base filename already exists).
    public func uniqueFileURL(
        forTitle title: String,
        in folder: URL? = nil,
        excluding existingURL: URL? = nil
    ) -> URL {
        let dir = folder ?? directory
        let baseFilename = NoteMarkdownCodec.sanitizedFilename(title: title)
        let stem = (baseFilename as NSString).deletingPathExtension
        let ext = (baseFilename as NSString).pathExtension
        let excludedPath = existingURL?.standardizedFileURL.path

        let initial = dir.appendingPathComponent(baseFilename)
        if initial.standardizedFileURL.path == excludedPath || !fileManager.fileExists(atPath: initial.path) {
            return initial
        }

        var suffix = 2
        while true {
            let candidate = dir.appendingPathComponent("\(stem)-\(suffix).\(ext)")
            if candidate.standardizedFileURL.path == excludedPath || !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            suffix += 1
        }
    }

    /// Updates a note's title atomically (preserving unknown frontmatter & body) and renames its file on disk if safe.
    @discardableResult
    public func renameTitle(at url: URL, to newTitle: String, now: Date = Date()) throws -> NoteDocument {
        let original = try String(contentsOf: url, encoding: .utf8)
        let updatedMarkdown = NoteMarkdownCodec.renameTitle(in: original, newTitle: newTitle, updatedAt: now)
        try Data(updatedMarkdown.utf8).write(to: url, options: .atomic)

        let decoded = NoteMarkdownCodec.decode(updatedMarkdown, fileURL: url)
        let folder = url.deletingLastPathComponent()
        let desiredURL = uniqueFileURL(forTitle: decoded.displayTitle, in: folder, excluding: url)

        var finalURL = url
        if desiredURL.lastPathComponent != url.lastPathComponent {
            do {
                try fileManager.moveItem(at: url, to: desiredURL)
                finalURL = desiredURL
            } catch {
                DiagnosticLog.log(.app, "quill note file rename skipped: \(DiagnosticLog.describe(error))")
            }
        }

        var result = decoded
        result.fileURL = finalURL
        DiagnosticLog.log(.app, "renamed quill note moved=\(finalURL.lastPathComponent != url.lastPathComponent)")
        return result
    }

    /// Toggles a note's pinned state atomically while preserving unknown frontmatter and body content.
    @discardableResult
    public func setPinned(at url: URL, isPinned: Bool, now: Date = Date()) throws -> NoteDocument {
        let original = try String(contentsOf: url, encoding: .utf8)
        let updatedMarkdown = NoteMarkdownCodec.setPinned(in: original, isPinned: isPinned, updatedAt: now)
        try Data(updatedMarkdown.utf8).write(to: url, options: .atomic)
        DiagnosticLog.log(.app, "quill note pinned=\(isPinned)")
        return NoteMarkdownCodec.decode(updatedMarkdown, fileURL: url)
    }

    /// Updates a note's tags atomically (normalizing & deduplicating) while preserving unknown frontmatter and body content.
    @discardableResult
    public func setTags(at url: URL, tags: [String], now: Date = Date()) throws -> NoteDocument {
        let original = try String(contentsOf: url, encoding: .utf8)
        let updatedMarkdown = NoteMarkdownCodec.setTags(in: original, tags: tags, updatedAt: now)
        try Data(updatedMarkdown.utf8).write(to: url, options: .atomic)
        let decoded = NoteMarkdownCodec.decode(updatedMarkdown, fileURL: url)
        DiagnosticLog.log(.app, "quill note tags count=\(decoded.tags.count)")
        return decoded
    }

    /// Duplicates an existing note with a fresh UUID and collision-safe filename.
    @discardableResult
    public func duplicate(at url: URL, now: Date = Date()) throws -> NoteDocument {
        let existing = try load(at: url)
        let copyTitle = "\(existing.displayTitle) Copy"
        let copy = NoteDocument(
            id: UUID(),
            title: copyTitle,
            body: existing.body,
            createdAt: now,
            updatedAt: now,
            isPinned: false,
            tags: existing.tags,
            extraFrontmatterLines: existing.extraFrontmatterLines,
            fileURL: nil
        )
        return try save(copy)
    }

    /// Moves a note file to Trash (on macOS, system Trash; on iOS, `<directory>/.Trash/` with removal fallback).
    @discardableResult
    public func moveToTrash(at url: URL) throws -> URL? {
        #if os(iOS)
        let trashDir = directory.appendingPathComponent(".Trash", isDirectory: true)
        if !fileManager.fileExists(atPath: trashDir.path) {
            try fileManager.createDirectory(at: trashDir, withIntermediateDirectories: true)
        }
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var candidate = trashDir.appendingPathComponent(url.lastPathComponent)
        if fileManager.fileExists(atPath: candidate.path) {
            let uniqueName = ext.isEmpty
                ? "\(stem)-\(UUID().uuidString)"
                : "\(stem)-\(UUID().uuidString).\(ext)"
            candidate = trashDir.appendingPathComponent(uniqueName)
        }
        do {
            try fileManager.moveItem(at: url, to: candidate)
            DiagnosticLog.log(.app, "trashed quill note file to .Trash")
            return candidate
        } catch {
            try fileManager.removeItem(at: url)
            DiagnosticLog.log(.app, "removed quill note file after .Trash move failed")
            return nil
        }
        #else
        var trashedURL: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &trashedURL)
        DiagnosticLog.log(.app, "trashed quill note file")
        return trashedURL as URL?
        #endif
    }

    // MARK: - Folder Watcher

    /// Watches the notes directory for additions, deletions, renames, and in-place `.md` edits,
    /// coalescing bursts with `debounce` (default 250 ms).
    public func watchDirectory(debounce: TimeInterval = 0.25) -> AsyncStream<Void> {
        let targetDir = directory
        try? ensureDirectoryExists()
        return AsyncStream { continuation in
            let watcher = MarkdownDirectoryWatcher(
                directory: targetDir,
                queueLabel: "com.corvanib.note-store.watcher",
                debounce: max(0.01, debounce),
                onChange: { continuation.yield(()) }
            )
            watcher.start()
            continuation.onTermination = { _ in
                watcher.stop()
            }
        }
    }
}
