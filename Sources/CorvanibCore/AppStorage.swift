import Foundation

/// Resolves Corvanib's folders under `~/Library/Application Support` and migrates data from the
/// pre-rename `Murmur` folders on first launch. If a move fails (for example due to permissions
/// or an open file), it falls back to the legacy folder so existing models and dictionaries keep working.
public final class AppStorage: @unchecked Sendable {
    public static let shared = AppStorage()

    public static let folderName = "Corvanib"
    public static let devFolderName = "Corvanib (dev)"
    public static let legacyFolderName = "Murmur"
    public static let legacyDevFolderName = "Murmur (dev)"
    public static let meetingsFolderName = "Corvanib Meetings"
    public static let devMeetingsFolderName = "Corvanib Meetings (dev)"
    public static let notesFolderName = "Corvanib Notes"
    public static let devNotesFolderName = "Corvanib Notes (dev)"
    public static let syncFolderName = "Corvanib Sync"
    public static let devSyncFolderName = "Corvanib Sync (dev)"

    /// Legacy local GGUF file names mapped to their current Corvanib names.
    public static let legacyModelFileNames: [(legacy: String, current: String)] = [
        ("murmur-clean-v2-q8_0.gguf", "corvanib-clean-v2-q8_0.gguf"),
        ("murmur-clean-1.7b-q8_0.gguf", "corvanib-clean-1.7b-q8_0.gguf"),
        ("murmur-clean-1.7b-q4_k_m.gguf", "corvanib-clean-1.7b-q4_k_m.gguf"),
        ("murmur-clean-q8_0.gguf", "corvanib-clean-q8_0.gguf"),
    ]

    public enum FolderOutcome: Equatable, Sendable {
        case current
        case migrated
        case merged
        case fallbackToLegacy(String)
    }

    public struct MigrationReport: Equatable, Sendable {
        public let sharedDirectory: URL
        public let sharedOutcome: FolderOutcome
        public let devDirectory: URL?
        public let devOutcome: FolderOutcome?
        public let renamedModelFiles: [String]
    }

    private let lock = NSLock()
    private let baseDirectoryProvider: () -> URL
    private let fileManager: FileManager
    private let mover: (URL, URL) throws -> Void
    private var resolvedSharedDirectory: URL?
    private var resolvedDevDirectory: URL?

    public init(
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default,
        mover: ((URL, URL) throws -> Void)? = nil
    ) {
        if let baseDirectory {
            self.baseDirectoryProvider = { baseDirectory }
        } else {
            self.baseDirectoryProvider = {
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            }
        }
        self.fileManager = fileManager
        self.mover = mover ?? { src, dst in try fileManager.moveItem(at: src, to: dst) }
    }

    public static var isDevBundle: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }

    /// Runs the one-time migration from `Murmur` -> `Corvanib` (and `Murmur (dev)` -> `Corvanib (dev)`
    /// in debug builds), plus renames any downloaded `murmur-clean-*.gguf` files in `models/`.
    @discardableResult
    public func migrateIfNeeded(isDev: Bool = AppStorage.isDevBundle) -> MigrationReport {
        lock.lock()
        defer { lock.unlock() }
        return migrateLocked(isDev: isDev)
    }

    /// The active shared directory (`.../Corvanib`, or `.../Murmur` if migration failed).
    public var sharedDirectory: URL {
        lock.lock()
        defer { lock.unlock() }
        if let resolvedSharedDirectory { return resolvedSharedDirectory }
        return migrateLocked(isDev: false).sharedDirectory
    }

    /// Folder for clean-up GGUF models, shared between Release and Debug builds.
    public var modelsDirectory: URL {
        sharedDirectory.appendingPathComponent("models")
    }

    /// Folder holding `dictionary.json` (separate for Debug builds so testing never edits the real dictionary).
    public func dictionaryDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        lock.lock()
        defer { lock.unlock() }
        if isDev {
            if let resolvedDevDirectory { return resolvedDevDirectory }
            return migrateLocked(isDev: true).devDirectory ?? baseDirectoryProvider().appendingPathComponent(Self.devFolderName)
        }
        if let resolvedSharedDirectory { return resolvedSharedDirectory }
        return migrateLocked(isDev: false).sharedDirectory
    }

    /// Folder holding `stats.json` (separate for Debug builds, matching `dictionary.json`).
    public func statsDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        dictionaryDirectory(isDev: isDev)
    }

    /// File holding the opt-in local dictation JSONL log (separate for Debug builds, matching `dictionary.json`).
    public func dictationLogURL(isDev: Bool = AppStorage.isDevBundle) -> URL {
        dictionaryDirectory(isDev: isDev).appendingPathComponent("dictation-log.jsonl")
    }

    /// Local SQLite context index (WAL + FTS5) for MCP/agent integration (separate for Debug builds).
    public func contextIndexURL(isDev: Bool = AppStorage.isDevBundle) -> URL {
        dictionaryDirectory(isDev: isDev).appendingPathComponent("context-index.sqlite")
    }

    /// Privacy and scope configuration for local MCP agent access (separate for Debug builds).
    public func mcpConfigURL(isDev: Bool = AppStorage.isDevBundle) -> URL {
        dictionaryDirectory(isDev: isDev).appendingPathComponent("mcp-config.json")
    }

    /// Rolling PNG cache directory for Talon captures exposed to local MCP agents (separate for Debug builds).
    public func talonCaptureCacheDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        dictionaryDirectory(isDev: isDev).appendingPathComponent("talon-captures", isDirectory: true)
    }

    /// Default user-visible folder for saved screenshots (`~/Pictures/Corvanib` or `Corvanib (dev)`).
    public func defaultScreenshotsDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        #if os(macOS)
        let pictures = fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        #else
        let pictures = fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        #endif
        return pictures.appendingPathComponent(isDev ? Self.devFolderName : Self.folderName, isDirectory: true)
    }

    /// Default user-visible folder for saved Murder Mode meeting Markdown files.
    public func defaultMeetingsDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        let documents = userDocumentsDirectory()
        return documents.appendingPathComponent(isDev ? Self.devMeetingsFolderName : Self.meetingsFolderName, isDirectory: true)
    }

    /// Default user-visible folder for saved Quill Markdown notes.
    public func defaultNotesDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        let documents = userDocumentsDirectory()
        return documents.appendingPathComponent(isDev ? Self.devNotesFolderName : Self.notesFolderName, isDirectory: true)
    }

    /// Default user-visible folder for Corvanib's local Git Sync repository (`~/Documents/Corvanib Sync`).
    public func defaultSyncDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        let documents = userDocumentsDirectory()
        return documents.appendingPathComponent(isDev ? Self.devSyncFolderName : Self.syncFolderName, isDirectory: true)
    }

    /// Temporary crash-recovery audio scratch directory under `~/Library/Caches/Corvanib`, deleted on save.
    public func meetingScratchDirectory(isDev: Bool = AppStorage.isDevBundle) -> URL {
        #if os(macOS)
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        #else
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        #endif
        return caches
            .appendingPathComponent(Self.folderName, isDirectory: true)
            .appendingPathComponent(isDev ? "murder-mode-active-dev" : "murder-mode-active", isDirectory: true)
    }

    private func userDocumentsDirectory() -> URL {
        #if os(macOS)
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        #else
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        #endif
    }

    private func migrateLocked(isDev: Bool) -> MigrationReport {
        let base = baseDirectoryProvider()
        let (sharedDir, sharedOutcome): (URL, FolderOutcome)
        if let existing = resolvedSharedDirectory {
            (sharedDir, sharedOutcome) = (existing, .current)
        } else {
            (sharedDir, sharedOutcome) = migrateFolder(
                legacy: base.appendingPathComponent(Self.legacyFolderName),
                current: base.appendingPathComponent(Self.folderName)
            )
            resolvedSharedDirectory = sharedDir
        }

        let renamedFiles = migrateLegacyModelFiles(in: sharedDir.appendingPathComponent("models"))

        var devDir: URL?
        var devOutcome: FolderOutcome?
        if isDev {
            if let existing = resolvedDevDirectory {
                devDir = existing
                devOutcome = .current
            } else {
                let result = migrateFolder(
                    legacy: base.appendingPathComponent(Self.legacyDevFolderName),
                    current: base.appendingPathComponent(Self.devFolderName)
                )
                resolvedDevDirectory = result.directory
                devDir = result.directory
                devOutcome = result.outcome
            }
        }

        return MigrationReport(
            sharedDirectory: sharedDir,
            sharedOutcome: sharedOutcome,
            devDirectory: devDir,
            devOutcome: devOutcome,
            renamedModelFiles: renamedFiles
        )
    }

    private func migrateFolder(legacy: URL, current: URL) -> (directory: URL, outcome: FolderOutcome) {
        let legacyExists = fileManager.fileExists(atPath: legacy.path)
        let currentExists = fileManager.fileExists(atPath: current.path)

        guard legacyExists else { return (current, .current) }

        if !currentExists {
            do {
                try mover(legacy, current)
                return (current, .migrated)
            } catch {
                // Keep the legacy folder active rather than stranding the user's dictionary and models.
                return (legacy, .fallbackToLegacy(error.localizedDescription))
            }
        }

        // Both folders exist (for example after an interrupted move or an earlier dev launch):
        // move any missing items into the new folder without overwriting newer files.
        mergeMissingContents(from: legacy, into: current)
        removeIfEmpty(legacy)
        return (current, .merged)
    }

    private func mergeMissingContents(from source: URL, into destination: URL) {
        guard let items = try? fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for item in items {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            if !fileManager.fileExists(atPath: target.path) {
                try? mover(item, target)
            } else if isDirectory(item) && isDirectory(target) {
                mergeMissingContents(from: item, into: target)
                removeIfEmpty(item)
            }
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func removeIfEmpty(_ directory: URL) {
        guard let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty else { return }
        try? fileManager.removeItem(at: directory)
    }

    private func migrateLegacyModelFiles(in modelsDir: URL) -> [String] {
        guard fileManager.fileExists(atPath: modelsDir.path) else { return [] }
        var renamed: [String] = []
        for pair in Self.legacyModelFileNames {
            for suffix in ["", ".part"] {
                let legacyFile = modelsDir.appendingPathComponent(pair.legacy + suffix)
                let currentFile = modelsDir.appendingPathComponent(pair.current + suffix)
                guard fileManager.fileExists(atPath: legacyFile.path),
                      !fileManager.fileExists(atPath: currentFile.path) else { continue }
                if (try? mover(legacyFile, currentFile)) != nil {
                    renamed.append(pair.current + suffix)
                }
            }
        }
        return renamed
    }
}
