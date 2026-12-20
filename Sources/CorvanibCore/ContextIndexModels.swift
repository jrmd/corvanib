import CryptoKit
import Foundation

/// Privacy and scope configuration controlling which local Corvanib data MCP agents may access.
public struct MCPPrivacyConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var allowDictations: Bool
    public var allowMeetings: Bool
    public var allowTalonCaptures: Bool
    public var allowQuillNotes: Bool
    public var allowQuillWrites: Bool

    public init(
        enabled: Bool = false,
        allowDictations: Bool = true,
        allowMeetings: Bool = true,
        allowTalonCaptures: Bool = true,
        allowQuillNotes: Bool = true,
        allowQuillWrites: Bool = true
    ) {
        self.enabled = enabled
        self.allowDictations = allowDictations
        self.allowMeetings = allowMeetings
        self.allowTalonCaptures = allowTalonCaptures
        self.allowQuillNotes = allowQuillNotes
        self.allowQuillWrites = allowQuillWrites
    }

    /// Loads the privacy configuration from `url`, returning a default disabled configuration
    /// if the file is missing, unreadable, or invalid.
    public static func load(from url: URL) -> MCPPrivacyConfig {
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(MCPPrivacyConfig.self, from: data) else {
            return MCPPrivacyConfig()
        }
        return config
    }

    /// Atomically writes the privacy configuration to `url`, creating parent directories
    /// and restricting permissions to `0o600`.
    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Errors thrown by `ContextIndexStore` and `ContextIndexSyncer`.
public enum ContextIndexError: Error, LocalizedError, Equatable, Sendable {
    case openFailed(path: String, message: String)
    case prepareFailed(message: String)
    case stepFailed(message: String)
    case executionFailed(message: String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let message):
            return "Failed to open context index at \(path): \(message)"
        case .prepareFailed(let message):
            return "Failed to prepare SQLite statement: \(message)"
        case .stepFailed(let message):
            return "Failed to execute SQLite statement: \(message)"
        case .executionFailed(let message):
            return "SQLite error: \(message)"
        }
    }
}

/// File metadata stamp used for incremental `(inode, size, mtime_ns)` indexing.
public struct FileStatStamp: Equatable, Sendable {
    public let inode: UInt64
    public let size: Int64
    public let mtimeNs: Int64

    public init(inode: UInt64, size: Int64, mtimeNs: Int64) {
        self.inode = inode
        self.size = size
        self.mtimeNs = mtimeNs
    }
}

/// Well-known keys stored in the `active_state` table.
public enum ActiveStateKey {
    public static let activeMeeting = "active_meeting"
    public static let activeQuillNote = "active_quill_note"
}

/// Indexed dictation transcript entry stored in `dictations`.
public struct IndexedDictation: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let timestamp: Date
    public let raw: String
    public let afterDictionary: String?
    public let final: String
    public let language: String?
    public let speechModel: String?
    public let cleanupModel: String?
    public let wasCleaned: Bool
    public let sourceApp: String?
    public let sourceBundleID: String?

    public init(
        id: String,
        timestamp: Date,
        raw: String,
        afterDictionary: String? = nil,
        final: String,
        language: String? = nil,
        speechModel: String? = nil,
        cleanupModel: String? = nil,
        wasCleaned: Bool = false,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.raw = raw
        self.afterDictionary = afterDictionary
        self.final = final
        self.language = language
        self.speechModel = speechModel
        self.cleanupModel = cleanupModel
        self.wasCleaned = wasCleaned
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
    }

    public init(
        entry: DictationLogEntry,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil
    ) {
        self.init(
            id: Self.deterministicID(for: entry),
            timestamp: entry.timestamp,
            raw: entry.raw,
            afterDictionary: entry.afterDictionary,
            final: entry.final,
            language: entry.language,
            speechModel: entry.speechModel,
            cleanupModel: entry.cleanupModel,
            wasCleaned: entry.wasCleaned,
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID
        )
    }

    /// Computes a deterministic SHA-256 hex ID from the entry's ISO-8601 timestamp, `raw`, and `final`
    /// so re-importing `dictation-log.jsonl` is 100% idempotent.
    public static func deterministicID(for entry: DictationLogEntry) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let payload = "\(formatter.string(from: entry.timestamp))\0\(entry.raw)\0\(entry.final)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Indexed meeting summary returned from `meetings` queries.
public struct IndexedMeetingSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let filePath: String
    public let title: String
    public let date: Date
    public let durationSeconds: Double
    public let participants: [String]
    public let preview: String
    public let modifiedAt: Date
    public let snippet: String?

    public init(
        id: String,
        filePath: String,
        title: String,
        date: Date,
        durationSeconds: Double,
        participants: [String],
        preview: String,
        modifiedAt: Date,
        snippet: String? = nil
    ) {
        self.id = id
        self.filePath = filePath
        self.title = title
        self.date = date
        self.durationSeconds = durationSeconds
        self.participants = participants
        self.preview = preview
        self.modifiedAt = modifiedAt
        self.snippet = snippet
    }
}

/// Indexed Quill note returned from `quill_notes` queries.
public struct IndexedQuillNote: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let filePath: String
    public let title: String
    public let snippet: String
    public let tags: [String]
    public let isPinned: Bool
    public let wordCount: Int
    public let createdAt: Date
    public let updatedAt: Date
    public let modifiedAt: Date
    public let body: String?

    public init(
        id: String,
        filePath: String,
        title: String,
        snippet: String,
        tags: [String],
        isPinned: Bool,
        wordCount: Int,
        createdAt: Date,
        updatedAt: Date,
        modifiedAt: Date,
        body: String? = nil
    ) {
        self.id = id
        self.filePath = filePath
        self.title = title
        self.snippet = snippet
        self.tags = tags
        self.isPinned = isPinned
        self.wordCount = wordCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.modifiedAt = modifiedAt
        self.body = body
    }
}

/// Indexed Talon screenshot capture record stored in `talon_captures`.
public struct TalonCaptureRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let capturedAt: Date
    public let captureMode: String
    public let sourceApp: String?
    public let sourceBundleID: String?
    public let windowTitle: String?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
    public let filePath: String?
    public let cachePath: String?
    public let wasCopied: Bool
    public let wasSaved: Bool
    public let annotationText: String

    public init(
        id: String,
        capturedAt: Date,
        captureMode: String,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        scaleFactor: Double = 1.0,
        filePath: String? = nil,
        cachePath: String? = nil,
        wasCopied: Bool = false,
        wasSaved: Bool = false,
        annotationText: String = ""
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.captureMode = captureMode
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
        self.filePath = filePath
        self.cachePath = cachePath
        self.wasCopied = wasCopied
        self.wasSaved = wasSaved
        self.annotationText = annotationText
    }
}

/// A recent transcript turn included inside `ActiveMeetingSnapshot`.
public struct ActiveMeetingTurn: Codable, Equatable, Sendable {
    public let speaker: String
    public let startSeconds: Double
    public let text: String
    public let isTentative: Bool

    public init(
        speaker: String,
        startSeconds: Double,
        text: String,
        isTentative: Bool = false
    ) {
        self.speaker = speaker
        self.startSeconds = startSeconds
        self.text = text
        self.isTentative = isTentative
    }
}

/// Snapshot of an in-progress Conspiracy (Murder Mode) meeting recording.
public struct ActiveMeetingSnapshot: Codable, Equatable, Sendable {
    public let isRecording: Bool
    public let isPaused: Bool
    public let title: String
    public let startedAt: Date
    public let elapsedSeconds: Double
    public let recentTurns: [ActiveMeetingTurn]

    public init(
        isRecording: Bool,
        isPaused: Bool,
        title: String,
        startedAt: Date,
        elapsedSeconds: Double,
        recentTurns: [ActiveMeetingTurn]
    ) {
        self.isRecording = isRecording
        self.isPaused = isPaused
        self.title = title
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.recentTurns = recentTurns
    }
}

/// Snapshot of the currently active note in Quill.
public struct ActiveQuillSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let filePath: String?
    public let tags: [String]
    public let isPinned: Bool
    public let wordCount: Int
    public let bodyPreview: String
    public let updatedAt: Date

    public init(
        id: String,
        title: String,
        filePath: String? = nil,
        tags: [String] = [],
        isPinned: Bool = false,
        wordCount: Int = 0,
        bodyPreview: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.filePath = filePath
        self.tags = tags
        self.isPinned = isPinned
        self.wordCount = wordCount
        self.bodyPreview = bodyPreview
        self.updatedAt = updatedAt
    }
}

/// Combined active context payload returned by the `get_active_context` MCP tool.
public struct ActiveContextBundle: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let windowMinutes: Int
    public let activeMeeting: ActiveMeetingSnapshot?
    public let activeQuillNote: ActiveQuillSnapshot?
    public let recentDictations: [IndexedDictation]
    public let recentTalonCaptures: [TalonCaptureRecord]
    public let disabledModules: [String]

    public init(
        generatedAt: Date = Date(),
        windowMinutes: Int,
        activeMeeting: ActiveMeetingSnapshot? = nil,
        activeQuillNote: ActiveQuillSnapshot? = nil,
        recentDictations: [IndexedDictation] = [],
        recentTalonCaptures: [TalonCaptureRecord] = [],
        disabledModules: [String] = []
    ) {
        self.generatedAt = generatedAt
        self.windowMinutes = windowMinutes
        self.activeMeeting = activeMeeting
        self.activeQuillNote = activeQuillNote
        self.recentDictations = recentDictations
        self.recentTalonCaptures = recentTalonCaptures
        self.disabledModules = disabledModules
    }
}

/// Aggregate row counts and disk usage for the local context index.
public struct ContextIndexStats: Codable, Equatable, Sendable {
    public let dictationCount: Int
    public let meetingCount: Int
    public let noteCount: Int
    public let captureCount: Int
    public let databaseBytes: Int64
    public let lastSyncedAt: Date?

    public static let empty = ContextIndexStats()

    public init(
        dictationCount: Int = 0,
        meetingCount: Int = 0,
        noteCount: Int = 0,
        captureCount: Int = 0,
        databaseBytes: Int64 = 0,
        lastSyncedAt: Date? = nil
    ) {
        self.dictationCount = dictationCount
        self.meetingCount = meetingCount
        self.noteCount = noteCount
        self.captureCount = captureCount
        self.databaseBytes = databaseBytes
        self.lastSyncedAt = lastSyncedAt
    }
}
