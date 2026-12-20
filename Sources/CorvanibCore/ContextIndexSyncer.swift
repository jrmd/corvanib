import CryptoKit
import Darwin
import Foundation

/// Incrementally synchronizes Corvanib's on-disk stores (`dictation-log.jsonl`, Meetings `.md`,
/// Quill `.md`, and saved Talon `.png` files) into `ContextIndexStore` using `(inode, size, mtime_ns)`.
public final class ContextIndexSyncer: @unchecked Sendable {
    public let store: ContextIndexStore
    public let dictationLogURL: URL
    public let meetingsDirectory: URL
    public let notesDirectory: URL
    public let screenshotsDirectory: URL
    public let talonCacheDirectory: URL?

    private let lock = NSLock()
    private let fileManager: FileManager
    private var lastSyncAt: Date?

    private static let dictationInodeKey = "dictation_log_inode"
    private static let dictationSizeKey = "dictation_log_size"
    private static let dictationMtimeKey = "dictation_log_mtime_ns"
    private static let lastSyncedAtKey = "last_synced_at"

    public init(
        store: ContextIndexStore,
        dictationLogURL: URL = AppStorage.shared.dictationLogURL(),
        meetingsDirectory: URL = AppStorage.shared.defaultMeetingsDirectory(),
        notesDirectory: URL = AppStorage.shared.defaultNotesDirectory(),
        screenshotsDirectory: URL = AppStorage.shared.defaultScreenshotsDirectory(),
        talonCacheDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.store = store
        self.dictationLogURL = dictationLogURL
        self.meetingsDirectory = meetingsDirectory
        self.notesDirectory = notesDirectory
        self.screenshotsDirectory = screenshotsDirectory
        if let talonCacheDirectory {
            self.talonCacheDirectory = talonCacheDirectory
        } else if store.databaseURL.path != ":memory:" {
            self.talonCacheDirectory = store.databaseURL
                .deletingLastPathComponent()
                .appendingPathComponent("talon-captures", isDirectory: true)
        } else {
            self.talonCacheDirectory = nil
        }
        self.fileManager = fileManager
    }

    /// Runs an incremental sync across all sources. When `force` is `false`, unchanged files are skipped.
    public func syncIncremental(force: Bool = false) throws {
        try lock.withLock {
            try syncDictationsLocked(force: force)
            try syncMeetingsLocked(force: force)
            try syncQuillNotesLocked(force: force)
            try syncTalonScreenshotsLocked()
            let now = Date()
            lastSyncAt = now
            store.setMetaValue(String(now.timeIntervalSince1970), forKey: Self.lastSyncedAtKey)
        }
    }

    /// Runs `syncIncremental(force: false)` only if at least `minInterval` seconds elapsed since the last sync.
    public func syncIfStale(minInterval: TimeInterval = 1.5) throws {
        let shouldSync = lock.withLock {
            guard let lastSyncAt else { return true }
            return Date().timeIntervalSince(lastSyncAt) >= minInterval
        }
        if shouldSync {
            try syncIncremental(force: false)
        }
    }

    /// Forces a full re-index of all sources and rebuilds every FTS5 virtual table.
    public func rebuildAll() throws {
        try lock.withLock {
            store.setMetaValue(nil, forKey: Self.dictationInodeKey)
            store.setMetaValue(nil, forKey: Self.dictationSizeKey)
            store.setMetaValue(nil, forKey: Self.dictationMtimeKey)
            try syncDictationsLocked(force: true)
            try syncMeetingsLocked(force: true)
            try syncQuillNotesLocked(force: true)
            try syncTalonScreenshotsLocked()
            try store.rebuild()
            let now = Date()
            lastSyncAt = now
            store.setMetaValue(String(now.timeIntervalSince1970), forKey: Self.lastSyncedAtKey)
        }
    }

    /// Incrementally syncs only `dictation-log.jsonl`.
    public func syncDictations(force: Bool = false) throws {
        try lock.withLock {
            try syncDictationsLocked(force: force)
            touchLastSyncedLocked()
        }
    }

    /// Incrementally syncs only Meetings `.md` files.
    public func syncMeetings(force: Bool = false) throws {
        try lock.withLock {
            try syncMeetingsLocked(force: force)
            touchLastSyncedLocked()
        }
    }

    /// Incrementally syncs only Quill `.md` files.
    public func syncQuillNotes(force: Bool = false) throws {
        try lock.withLock {
            try syncQuillNotesLocked(force: force)
            touchLastSyncedLocked()
        }
    }

    /// Registers any saved Talon `.png` files not yet recorded in `talon_captures`.
    public func syncTalonScreenshots() throws {
        try lock.withLock {
            try syncTalonScreenshotsLocked()
            touchLastSyncedLocked()
        }
    }

    // MARK: - Private Sync Implementations

    private func touchLastSyncedLocked() {
        let now = Date()
        lastSyncAt = now
        store.setMetaValue(String(now.timeIntervalSince1970), forKey: Self.lastSyncedAtKey)
    }

    private func syncDictationsLocked(force: Bool) throws {
        guard let stamp = statRegularFile(at: dictationLogURL.path) else {
            let previouslySynced = store.metaValue(forKey: Self.dictationInodeKey) != nil
            if previouslySynced {
                try store.replaceDictations([])
                store.setMetaValue(nil, forKey: Self.dictationInodeKey)
                store.setMetaValue(nil, forKey: Self.dictationSizeKey)
                store.setMetaValue(nil, forKey: Self.dictationMtimeKey)
            }
            return
        }

        if !force,
           store.metaValue(forKey: Self.dictationInodeKey) == String(stamp.inode),
           store.metaValue(forKey: Self.dictationSizeKey) == String(stamp.size),
           store.metaValue(forKey: Self.dictationMtimeKey) == String(stamp.mtimeNs) {
            return
        }

        let logStore = DictationLogStore(fileURL: dictationLogURL)
        let entries = logStore.readEntries()
        let indexed = entries.map { IndexedDictation(entry: $0) }
        try store.replaceDictations(indexed)

        store.setMetaValue(String(stamp.inode), forKey: Self.dictationInodeKey)
        store.setMetaValue(String(stamp.size), forKey: Self.dictationSizeKey)
        store.setMetaValue(String(stamp.mtimeNs), forKey: Self.dictationMtimeKey)
    }

    private func syncMeetingsLocked(force: Bool) throws {
        let resolvedDir = meetingsDirectory.resolvingSymlinksInPath()
        guard fileManager.fileExists(atPath: resolvedDir.path) else {
            try store.deleteMeetingsNotIn(paths: [])
            return
        }

        let items = try fileManager.contentsOfDirectory(
            at: resolvedDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        let existingCache = store.meetingFileCache()
        var seenPaths = Set<String>()
        seenPaths.reserveCapacity(items.count)

        for url in items where url.pathExtension.lowercased() == "md" {
            let path = url.path
            guard let stamp = statRegularFile(at: path) else { continue }
            seenPaths.insert(path)

            if !force, existingCache[path] == stamp {
                continue
            }

            guard let markdown = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let doc = MeetingMarkdownCodec.decode(markdown, fileURL: url)
            let modifiedAt = Date(timeIntervalSince1970: Double(stamp.mtimeNs) / 1_000_000_000.0)
            let summary = IndexedMeetingSummary(
                id: doc.id.uuidString,
                filePath: path,
                title: doc.title,
                date: doc.date,
                durationSeconds: doc.durationSeconds,
                participants: doc.participants.map(\.name),
                preview: Self.makeMeetingPreview(from: doc),
                modifiedAt: modifiedAt
            )
            try store.upsertMeeting(
                summary,
                fullBody: markdown,
                inode: stamp.inode,
                size: stamp.size,
                mtimeNs: stamp.mtimeNs
            )
        }

        try store.deleteMeetingsNotIn(paths: seenPaths)
    }

    private func syncQuillNotesLocked(force: Bool) throws {
        let resolvedDir = notesDirectory.resolvingSymlinksInPath()
        guard fileManager.fileExists(atPath: resolvedDir.path) else {
            try store.deleteQuillNotesNotIn(paths: [])
            return
        }

        let items = try fileManager.contentsOfDirectory(
            at: resolvedDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        let existingCache = store.quillNoteFileCache()
        var seenPaths = Set<String>()
        seenPaths.reserveCapacity(items.count)

        for url in items where url.pathExtension.lowercased() == "md" {
            let path = url.path
            guard let stamp = statRegularFile(at: path) else { continue }
            seenPaths.insert(path)

            if !force, existingCache[path] == stamp {
                continue
            }

            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let doc = NoteMarkdownCodec.decode(raw, fileURL: url)
            let modifiedAt = Date(timeIntervalSince1970: Double(stamp.mtimeNs) / 1_000_000_000.0)
            let note = IndexedQuillNote(
                id: doc.id.uuidString,
                filePath: path,
                title: doc.title,
                snippet: doc.previewSnippet,
                tags: doc.tags,
                isPinned: doc.isPinned,
                wordCount: doc.wordCount,
                createdAt: doc.createdAt,
                updatedAt: doc.updatedAt,
                modifiedAt: modifiedAt,
                body: doc.body
            )
            try store.upsertQuillNote(
                note,
                inode: stamp.inode,
                size: stamp.size,
                mtimeNs: stamp.mtimeNs
            )
        }

        try store.deleteQuillNotesNotIn(paths: seenPaths)
    }

    private func syncTalonScreenshotsLocked() throws {
        var knownCanonicalPaths = Set(store.existingTalonPaths().map(Self.canonicalPath))

        let resolvedScreenshotsDir = screenshotsDirectory.resolvingSymlinksInPath()
        if fileManager.fileExists(atPath: resolvedScreenshotsDir.path) {
            let items = try fileManager.contentsOfDirectory(
                at: resolvedScreenshotsDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )

            for url in items where url.pathExtension.lowercased() == "png" {
                let path = Self.canonicalPath(url.path)
                guard !knownCanonicalPaths.contains(path),
                      let stamp = statRegularFile(at: path) else { continue }

                let dims = Self.readPNGDimensions(at: URL(fileURLWithPath: path))
                let capturedAt = Date(timeIntervalSince1970: Double(stamp.mtimeNs) / 1_000_000_000.0)
                let record = TalonCaptureRecord(
                    id: Self.deterministicScreenshotID(forPath: path),
                    capturedAt: capturedAt,
                    captureMode: "saved",
                    pixelWidth: dims?.width ?? 0,
                    pixelHeight: dims?.height ?? 0,
                    scaleFactor: 1.0,
                    filePath: path,
                    wasCopied: false,
                    wasSaved: true,
                    annotationText: ""
                )
                try store.upsertTalonCapture(record)
                knownCanonicalPaths.insert(path)
            }
        }

        if let talonCacheDirectory {
            let resolvedCacheDir = talonCacheDirectory.resolvingSymlinksInPath()
            if fileManager.fileExists(atPath: resolvedCacheDir.path) {
                let items = try fileManager.contentsOfDirectory(
                    at: resolvedCacheDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )

                for url in items where url.pathExtension.lowercased() == "png" {
                    let path = Self.canonicalPath(url.path)
                    guard !knownCanonicalPaths.contains(path),
                          let stamp = statRegularFile(at: path) else { continue }

                    let dims = Self.readPNGDimensions(at: URL(fileURLWithPath: path))
                    let capturedAt = Date(timeIntervalSince1970: Double(stamp.mtimeNs) / 1_000_000_000.0)
                    let stem = url.deletingPathExtension().lastPathComponent
                    let captureID = UUID(uuidString: stem)?.uuidString ?? Self.deterministicScreenshotID(forPath: path)
                    let record = TalonCaptureRecord(
                        id: captureID,
                        capturedAt: capturedAt,
                        captureMode: "cached",
                        pixelWidth: dims?.width ?? 0,
                        pixelHeight: dims?.height ?? 0,
                        scaleFactor: 1.0,
                        filePath: nil,
                        cachePath: path,
                        wasCopied: false,
                        wasSaved: false,
                        annotationText: ""
                    )
                    try store.upsertTalonCapture(record)
                    knownCanonicalPaths.insert(path)
                }
            }
        }
    }

    // MARK: - Helpers

    private func statRegularFile(at path: String) -> FileStatStamp? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return FileStatStamp(
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeNs: mtimeNs
        )
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func makeMeetingPreview(from doc: MeetingDocument) -> String {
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

    private static func deterministicScreenshotID(forPath path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return "file-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads width and height directly from a PNG's 24-byte header without decoding pixel data.
    private static func readPNGDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 24), header.count == 24 else { return nil }
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard header.prefix(8).elementsEqual(signature) else { return nil }
        let width = header[16..<20].reduce(0) { ($0 << 8) | Int($1) }
        let height = header[20..<24].reduce(0) { ($0 << 8) | Int($1) }
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }
}
