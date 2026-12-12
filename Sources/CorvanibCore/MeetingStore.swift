import Foundation

/// Manages Corvanib's user-visible Meetings Markdown folder, atomic writes, Trash deletion, and live folder watching.
public final class MeetingStore: @unchecked Sendable {
    public static let folderDefaultsKey = "murderModeMeetingsFolder"

    private struct CachedMeetingEntry {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let summary: MeetingSummary
        let searchableText: String
    }

    private let lock = NSLock()
    private let defaultDirectory: URL?
    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private var fileCache: [String: CachedMeetingEntry] = [:]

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
            return defaultDirectory ?? AppStorage.shared.defaultMeetingsDirectory()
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
        DiagnosticLog.log(.meeting, "meetings folder updated custom=\(url != nil)")
    }

    public func ensureDirectoryExists() throws {
        let dir = directory
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Listing & Loading

    /// Lists all `.md` files in the meetings folder sorted newest-first. Returns `[]` if the folder does not exist yet.
    public func listMeetings() throws -> [MeetingSummary] {
        try listMeetingsWithFullText().summaries
    }

    /// Loads meeting summaries and lowercased full-text search strings in a single pass with `(inode, size, mtime)` caching.
    public func listMeetingsWithFullText() throws -> (summaries: [MeetingSummary], fullTextByID: [UUID: String]) {
        let dir = directory
        guard fileManager.fileExists(atPath: dir.path) else {
            lock.withLock { fileCache.removeAll(keepingCapacity: false) }
            return ([], [:])
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let items = try fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        let existingCache = lock.withLock { fileCache }
        var nextCache: [String: CachedMeetingEntry] = [:]
        nextCache.reserveCapacity(items.count)

        var summaries: [MeetingSummary] = []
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
                fullTextByID[cached.summary.id] = cached.searchableText
                continue
            }

            guard let markdown = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let doc = MeetingMarkdownCodec.decode(markdown, fileURL: url)
            let modifiedAt = Date(timeIntervalSince1970: Double(mtimeSec) + Double(mtimeNsec) / 1_000_000_000.0)
            let summary = MeetingSummary(
                id: doc.id,
                fileURL: url,
                title: doc.title,
                date: doc.date,
                durationSeconds: doc.durationSeconds,
                participantCount: doc.participants.count,
                participantNames: doc.participants.map(\.name),
                previewText: Self.makePreview(from: doc),
                modifiedAt: modifiedAt
            )
            let searchable = markdown.lowercased()
            let entry = CachedMeetingEntry(
                inode: inode,
                size: size,
                mtimeSec: mtimeSec,
                mtimeNsec: mtimeNsec,
                summary: summary,
                searchableText: searchable
            )
            nextCache[path] = entry
            summaries.append(summary)
            fullTextByID[doc.id] = searchable
        }

        lock.withLock { fileCache = nextCache }
        summaries.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.fileURL.lastPathComponent > rhs.fileURL.lastPathComponent
        }
        return (summaries, fullTextByID)
    }

    public func load(at url: URL) throws -> MeetingDocument {
        let markdown = try String(contentsOf: url, encoding: .utf8)
        return MeetingMarkdownCodec.decode(markdown, fileURL: url)
    }

    public func loadRawMarkdown(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - Saving & Mutating

    @discardableResult
    public func save(_ document: MeetingDocument) throws -> MeetingDocument {
        try ensureDirectoryExists()
        let targetURL = document.fileURL ?? uniqueFileURL(forDate: document.date, title: document.title)
        let markdown = MeetingMarkdownCodec.encode(document)
        let data = Data(markdown.utf8)
        try data.write(to: targetURL, options: .atomic)
        DiagnosticLog.log(
            .meeting,
            "saved meeting turns=\(document.turns.count) participants=\(document.participants.count) bytes=\(data.count)"
        )
        var saved = document
        saved.fileURL = targetURL
        return saved
    }

    /// Generates a collision-safe `.md` URL in `folder` (`-2`, `-3`, … if the base filename already exists).
    public func uniqueFileURL(
        forDate date: Date,
        title: String,
        in folder: URL? = nil,
        excluding existingURL: URL? = nil,
        timeZone: TimeZone = .current
    ) -> URL {
        let dir = folder ?? directory
        let baseFilename = MeetingMarkdownCodec.sanitizedFilename(date: date, title: title, timeZone: timeZone)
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

    /// Updates the title inside the Markdown file (preserving trailing sections) and renames the file on disk if safe.
    @discardableResult
    public func renameTitle(at url: URL, to newTitle: String) throws -> MeetingDocument {
        let original = try String(contentsOf: url, encoding: .utf8)
        let updatedMarkdown = MeetingMarkdownCodec.renameTitle(in: original, newTitle: newTitle)
        try Data(updatedMarkdown.utf8).write(to: url, options: .atomic)

        let decoded = MeetingMarkdownCodec.decode(updatedMarkdown, fileURL: url)
        let folder = url.deletingLastPathComponent()
        let desiredURL = uniqueFileURL(
            forDate: decoded.date,
            title: decoded.title,
            in: folder,
            excluding: url
        )

        var finalURL = url
        if desiredURL.lastPathComponent != url.lastPathComponent {
            do {
                try fileManager.moveItem(at: url, to: desiredURL)
                finalURL = desiredURL
            } catch {
                // Keep the updated content at the existing path rather than failing the title edit.
                DiagnosticLog.log(.meeting, "title file rename skipped: \(DiagnosticLog.describe(error))")
            }
        }

        var result = decoded
        result.fileURL = finalURL
        DiagnosticLog.log(.meeting, "renamed meeting title moved=\(finalURL.lastPathComponent != url.lastPathComponent)")
        return result
    }

    /// Renames a speaker across frontmatter and transcript headers atomically while preserving trailing sections.
    @discardableResult
    public func renameSpeaker(at url: URL, speakerID: MeetingSpeakerID, to newName: String) throws -> MeetingDocument {
        let original = try String(contentsOf: url, encoding: .utf8)
        let existing = MeetingMarkdownCodec.decode(original, fileURL: url)
        let oldName = existing.displayName(for: speakerID)
        let updatedMarkdown = MeetingMarkdownCodec.renameSpeaker(
            in: original,
            speakerID: speakerID,
            oldName: oldName,
            newName: newName
        )
        try Data(updatedMarkdown.utf8).write(to: url, options: .atomic)
        DiagnosticLog.log(.meeting, "renamed speaker id=\(speakerID.canonicalID)")
        return MeetingMarkdownCodec.decode(updatedMarkdown, fileURL: url)
    }

    /// Moves a meeting file to macOS Trash (never irreversible deletion).
    @discardableResult
    public func moveToTrash(at url: URL) throws -> URL? {
        var trashedURL: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &trashedURL)
        DiagnosticLog.log(.meeting, "trashed meeting file")
        return trashedURL as URL?
    }

    // MARK: - Folder Watcher

    /// Watches the meetings directory for additions, deletions, renames, and in-place `.md` edits,
    /// coalescing bursts with `debounce` (default 250 ms).
    public func watchDirectory(debounce: TimeInterval = 0.25) -> AsyncStream<Void> {
        let targetDir = directory
        try? ensureDirectoryExists()
        return AsyncStream { continuation in
            let watcher = MarkdownDirectoryWatcher(
                directory: targetDir,
                queueLabel: "com.corvanib.meeting-store.watcher",
                debounce: max(0.01, debounce),
                onChange: { continuation.yield(()) }
            )
            watcher.start()
            continuation.onTermination = { _ in
                watcher.stop()
            }
        }
    }

    private static func makePreview(from doc: MeetingDocument) -> String {
        let source: String
        if !doc.turns.isEmpty {
            source = doc.turns.prefix(3).map(\.text).joined(separator: " ")
        } else {
            source = doc.trailingMarkdown ?? ""
        }
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if collapsed.count <= 160 { return collapsed }
        return String(collapsed.prefix(160)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
