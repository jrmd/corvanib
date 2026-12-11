import Darwin
import Foundation

/// Manages Corvanib's user-visible Meetings Markdown folder, atomic writes, Trash deletion, and live folder watching.
public final class MeetingStore: @unchecked Sendable {
    public static let folderDefaultsKey = "murderModeMeetingsFolder"

    private let lock = NSLock()
    private let defaultDirectory: URL?
    private let userDefaults: UserDefaults
    private let fileManager: FileManager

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
        let dir = directory
        guard fileManager.fileExists(atPath: dir.path) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let items = try fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        var summaries: [MeetingSummary] = []
        for url in items where url.pathExtension.lowercased() == "md" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            guard let markdown = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let doc = MeetingMarkdownCodec.decode(markdown, fileURL: url)
            let modifiedAt = values?.contentModificationDate ?? doc.date
            summaries.append(MeetingSummary(
                id: doc.id,
                fileURL: url,
                title: doc.title,
                date: doc.date,
                durationSeconds: doc.durationSeconds,
                participantCount: doc.participants.count,
                participantNames: doc.participants.map(\.name),
                previewText: Self.makePreview(from: doc),
                modifiedAt: modifiedAt
            ))
        }

        summaries.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.fileURL.lastPathComponent > rhs.fileURL.lastPathComponent
        }
        return summaries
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
            let watcher = DirectoryWatcher(
                directory: targetDir,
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

/// Watches a directory vnode and up to 256 `.md` file vnodes inside it so both atomic writes and
/// in-place appends by external agents fire debounced notifications without leaking file descriptors.
private final class DirectoryWatcher: @unchecked Sendable {
    private static let maxWatchedFiles = 256

    private let directory: URL
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.corvanib.meeting-store.watcher")
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSources: [String: DispatchSourceFileSystemObject] = [:]
    private var pendingEmit: DispatchWorkItem?
    private var stopped = false

    init(directory: URL, debounce: TimeInterval, onChange: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.debounce = debounce
        self.onChange = onChange
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func startOnQueue() {
        guard !stopped else { return }
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.refreshFileWatchersOnQueue()
            self.scheduleEmitOnQueue()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        dirSource = source
        source.resume()
        refreshFileWatchersOnQueue()
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        pendingEmit?.cancel()
        pendingEmit = nil
        dirSource?.cancel()
        dirSource = nil
        for source in fileSources.values {
            source.cancel()
        }
        fileSources.removeAll()
    }

    private func refreshFileWatchersOnQueue() {
        guard !stopped else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let entries = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        let markdownFiles = entries
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }
            .prefix(Self.maxWatchedFiles)

        let wantedPaths = Set(markdownFiles.map(\.path))
        for (path, source) in fileSources where !wantedPaths.contains(path) {
            source.cancel()
            fileSources.removeValue(forKey: path)
        }

        for url in markdownFiles where fileSources[url.path] == nil {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let path = url.path
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .attrib],
                queue: queue
            )
            source.setEventHandler { [weak self] in
                guard let self, !self.stopped else { return }
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.fileSources.removeValue(forKey: path)?.cancel()
                    self.refreshFileWatchersOnQueue()
                }
                self.scheduleEmitOnQueue()
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            fileSources[path] = source
            source.resume()
        }
    }

    private func scheduleEmitOnQueue() {
        guard !stopped else { return }
        pendingEmit?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pendingEmit = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }
}
