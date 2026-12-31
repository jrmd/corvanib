import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if os(macOS)
import Darwin
#endif

// MARK: - Workspace Section

/// Standalone Corvanib workspaces hosted in their own embedded helper `.app` bundles
/// (`Contents/Helpers/{Conspiracy,Talon,Quill}.app`) for native per-process macOS window,
/// focus, activation, and ⌘-Tab isolation.
public enum WorkspaceSection: String, Codable, CaseIterable, Hashable, Sendable {
    case conspiracy
    case talon
    case quill

    public var displayName: String {
        switch self {
        case .conspiracy: "Conspiracy"
        case .talon: "Talon"
        case .quill: "Quill"
        }
    }

    public var bundleFileName: String {
        "\(displayName).app"
    }

    public static func infer(bundleIdentifier: String?, bundleName: String?) -> WorkspaceSection {
        let id = (bundleIdentifier ?? "").lowercased()
        if id.contains(".talon") { return .talon }
        if id.contains(".quill") { return .quill }
        if id.contains(".conspiracy") { return .conspiracy }
        let name = (bundleName ?? "").lowercased()
        if name.contains("talon") { return .talon }
        if name.contains("quill") { return .quill }
        return .conspiracy
    }
}

// MARK: - Launch Arguments

/// Parsed CLI arguments passed by `Corvanib.app` when launching a workspace helper `.app`.
public struct WorkspaceIPCLaunchConfig: Sendable, Equatable {
    public let socketPath: String?
    public let parentPID: pid_t?
    public let section: WorkspaceSection
    public let parentBundleID: String

    public init(
        socketPath: String?,
        parentPID: pid_t?,
        section: WorkspaceSection,
        parentBundleID: String
    ) {
        self.socketPath = socketPath
        self.parentPID = parentPID
        self.section = section
        self.parentBundleID = parentBundleID
    }

    public static func arguments(
        socketPath: String,
        parentPID: pid_t,
        section: WorkspaceSection,
        parentBundleID: String
    ) -> [String] {
        [
            "--ipc-socket", socketPath,
            "--parent-pid", String(parentPID),
            "--section", section.rawValue,
            "--parent-bundle-id", parentBundleID,
        ]
    }

    public static func parse(
        arguments: [String] = CommandLine.arguments,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        bundleName: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
    ) -> WorkspaceIPCLaunchConfig {
        var socketPath: String?
        var pid: pid_t?
        var sectionRaw: String?
        var bundleID: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            let next: String? = (index + 1 < arguments.count) ? arguments[index + 1] : nil
            switch arg {
            case "--ipc-socket":
                if let next, !next.isEmpty {
                    socketPath = next
                    index += 2
                    continue
                }
            case "--parent-pid":
                if let next, let parsed = pid_t(next), parsed > 0 {
                    pid = parsed
                    index += 2
                    continue
                }
            case "--section":
                if let next, !next.isEmpty {
                    sectionRaw = next.lowercased()
                    index += 2
                    continue
                }
            case "--parent-bundle-id":
                if let next, !next.isEmpty {
                    bundleID = next
                    index += 2
                    continue
                }
            default:
                break
            }
            index += 1
        }

        let section = sectionRaw.flatMap(WorkspaceSection.init(rawValue:))
            ?? WorkspaceSection.infer(bundleIdentifier: bundleIdentifier, bundleName: bundleName)

        let resolvedBundleID: String
        if let bundleID {
            resolvedBundleID = bundleID
        } else {
            let ownID = bundleIdentifier ?? ""
            resolvedBundleID = ownID.hasSuffix(".dev")
                ? "com.bonusobjective.murmur.dev"
                : "com.bonusobjective.murmur"
        }

        return WorkspaceIPCLaunchConfig(
            socketPath: socketPath,
            parentPID: pid,
            section: section,
            parentBundleID: resolvedBundleID
        )
    }
}

// MARK: - Socket Path & Private Directory Helpers

public enum WorkspaceIPCError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedPlatform
    case pathTooLong(actual: Int, max: Int)
    case directoryCreationFailed(String)
    case directorySecurityViolation(String)
    case socketCreateFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case connectFailed(Int32)
    case writeFailed(Int32)
    case frameTooLarge(Int)
    case invalidFrame(String)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            "Workspace IPC sockets are only supported on macOS."
        case .pathTooLong(let actual, let max):
            "Workspace IPC socket path is too long (\(actual) bytes; macOS sun_path max is \(max))."
        case .directoryCreationFailed(let detail):
            "Failed to create private IPC directory: \(detail)"
        case .directorySecurityViolation(let detail):
            "Workspace IPC directory security check failed: \(detail)"
        case .socketCreateFailed(let code):
            "Failed to create Unix domain socket (errno \(code))."
        case .bindFailed(let code):
            "Failed to bind Unix domain socket (errno \(code))."
        case .listenFailed(let code):
            "Failed to listen on Unix domain socket (errno \(code))."
        case .connectFailed(let code):
            "Failed to connect to Unix domain socket (errno \(code))."
        case .writeFailed(let code):
            "Failed to write IPC frame (errno \(code))."
        case .frameTooLarge(let size):
            "IPC frame exceeded maximum allowed size (\(size) bytes)."
        case .invalidFrame(let detail):
            "Invalid IPC frame: \(detail)"
        case .notConnected:
            "Workspace IPC client is not connected."
        }
    }
}

/// Computes short, `0700`-permission Unix domain socket paths safely within macOS's
/// 104-byte `sockaddr_un.sun_path` limit (e.g. `/tmp/corvanib-501-a1b2c3d4/ipc.sock`).
public enum WorkspaceIPCSocketPath {
    public static let maxSunPathBytes = 104
    public static let maxFrameBytes = 16 * 1024 * 1024

    public static func stableHash8(of string: String) -> String {
        // FNV-1a 64-bit, truncated to lower 32 bits as 8 lowercase hex characters.
        var hash: UInt64 = 14695981039346656037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%08x", UInt32(truncatingIfNeeded: hash))
    }

    public static func socketDirectory(
        uid: uid_t = defaultUID(),
        bundleID: String
    ) -> URL {
        let dirName = "corvanib-\(uid)-\(stableHash8(of: bundleID))"
        return URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent(dirName, isDirectory: true)
    }

    public static func socketURL(
        uid: uid_t = defaultUID(),
        bundleID: String
    ) -> URL {
        socketDirectory(uid: uid, bundleID: bundleID)
            .appendingPathComponent("ipc.sock", isDirectory: false)
    }

    /// Returns a private `0700` temp directory for exchanging large screenshot/display images
    /// across processes without pushing megabytes of pixel buffers through JSON frames.
    public static func tempMediaDirectory(
        uid: uid_t = defaultUID(),
        bundleID: String,
        purpose: String = "talon"
    ) -> URL {
        let safePurpose = purpose.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return socketDirectory(uid: uid, bundleID: bundleID)
            .appendingPathComponent(safePurpose.isEmpty ? "media" : safePurpose, isDirectory: true)
    }

    public static func validateSocketPathLength(_ path: String) throws {
        let byteCount = path.utf8.count
        // Reserve 1 byte for the NUL terminator.
        guard byteCount < maxSunPathBytes else {
            throw WorkspaceIPCError.pathTooLong(actual: byteCount, max: maxSunPathBytes - 1)
        }
    }

    #if os(macOS)
    public static func defaultUID() -> uid_t { getuid() }

    /// Creates `url` with `0700` permissions if missing, refusing symlinks or directories owned
    /// by another user, and enforces `chmod 0700`.
    public static func ensurePrivateDirectory(at url: URL) throws {
        let path = url.path
        let fm = FileManager.default
        var st = stat()

        if lstat(path, &st) != 0 {
            if errno != ENOENT {
                throw WorkspaceIPCError.directoryCreationFailed("lstat errno \(errno)")
            }
            do {
                try fm.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
            } catch {
                throw WorkspaceIPCError.directoryCreationFailed(error.localizedDescription)
            }
            guard lstat(path, &st) == 0 else {
                throw WorkspaceIPCError.directoryCreationFailed("lstat after create errno \(errno)")
            }
        }

        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceIPCError.directorySecurityViolation("Path exists and is not a real directory: \(path)")
        }
        guard st.st_uid == getuid() else {
            throw WorkspaceIPCError.directorySecurityViolation("Directory owner uid \(st.st_uid) does not match \(getuid())")
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard chmod(path, 0o700) == 0 else {
                throw WorkspaceIPCError.directorySecurityViolation("chmod 0700 failed with errno \(errno)")
            }
        }
    }
    #else
    public static func defaultUID() -> uid_t { 0 }
    #endif
}

// MARK: - Geometry & Shared DTOs

public struct WorkspacePoint: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    #if canImport(CoreGraphics)
    public init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    #endif
}

public struct WorkspaceSize: Codable, Sendable, Equatable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    #if canImport(CoreGraphics)
    public init(_ size: CGSize) {
        self.width = Double(size.width)
        self.height = Double(size.height)
    }

    public var cgSize: CGSize { CGSize(width: width, height: height) }
    #endif
}

public struct WorkspaceRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    #if canImport(CoreGraphics)
    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    #endif
}

public enum WorkspaceSettingsTab: String, Codable, Sendable {
    case general
    case models
    case dictionary
    case modules
    case labs
    case about
    case sync
}

public enum WorkspaceTidyScope: String, Codable, Sendable {
    case fullNote
    case selection
}

public struct WorkspaceGitSyncState: Codable, Sendable, Equatable {
    public enum Activity: Codable, Sendable, Equatable {
        case disabled
        case idle
        case syncing
        case offline
        case pausedForActivity
        case error(String)
    }

    public var isEnabled: Bool
    public var syncNotes: Bool
    public var syncMeetings: Bool
    public var activity: Activity
    public var isSyncing: Bool
    public var unresolvedConflictCount: Int
    public var tooltipTitle: String
    public var tooltipDetail: String
    public var lastSyncedAt: Date?

    public init(
        isEnabled: Bool,
        syncNotes: Bool,
        syncMeetings: Bool,
        activity: Activity,
        isSyncing: Bool,
        unresolvedConflictCount: Int,
        tooltipTitle: String,
        tooltipDetail: String,
        lastSyncedAt: Date? = nil
    ) {
        self.isEnabled = isEnabled
        self.syncNotes = syncNotes
        self.syncMeetings = syncMeetings
        self.activity = activity
        self.isSyncing = isSyncing
        self.unresolvedConflictCount = unresolvedConflictCount
        self.tooltipTitle = tooltipTitle
        self.tooltipDetail = tooltipDetail
        self.lastSyncedAt = lastSyncedAt
    }

    public static let disabled = WorkspaceGitSyncState(
        isEnabled: false,
        syncNotes: false,
        syncMeetings: false,
        activity: .disabled,
        isSyncing: false,
        unresolvedConflictCount: 0,
        tooltipTitle: "Git Sync disabled",
        tooltipDetail: "",
        lastSyncedAt: nil
    )
}

public struct WorkspaceLiveTranscriptUpdate: Codable, Sendable, Equatable {
    public var committed: String
    public var volatile: String
    public var fullText: String
    public var isFinal: Bool

    public init(committed: String, volatile: String, fullText: String, isFinal: Bool = false) {
        self.committed = committed
        self.volatile = volatile
        self.fullText = fullText
        self.isFinal = isFinal
    }

    public init(_ update: LiveTranscriptUpdate) {
        self.committed = update.committed
        self.volatile = update.volatile
        self.fullText = update.fullText
        self.isFinal = update.isFinal
    }

    public var liveTranscriptUpdate: LiveTranscriptUpdate {
        LiveTranscriptUpdate(committed: committed, volatile: volatile, fullText: fullText, isFinal: isFinal)
    }
}

public enum WorkspaceQuillDictationPhase: String, Codable, Sendable, Equatable {
    case idle
    case recording
    case transcribing
}

public enum WorkspaceDiarizationModel: String, Codable, CaseIterable, Sendable, Equatable {
    case nemotron3Fast32
    case nemotron3Fast128
    case nemotron3Compact128

    public init(_ model: DiarizationModel) {
        switch model {
        case .nemotron3Fast32: self = .nemotron3Fast32
        case .nemotron3Fast128: self = .nemotron3Fast128
        case .nemotron3Compact128: self = .nemotron3Compact128
        }
    }

    public var diarizationModel: DiarizationModel {
        switch self {
        case .nemotron3Fast32: .nemotron3Fast32
        case .nemotron3Fast128: .nemotron3Fast128
        case .nemotron3Compact128: .nemotron3Compact128
        }
    }
}

public enum WorkspaceMeetingState: Codable, Sendable, Equatable {
    case idle
    case preparing
    case recording
    case paused
    case finalizing
    case error(String)

    #if os(macOS)
    public init(_ state: MeetingState) {
        switch state {
        case .idle: self = .idle
        case .preparing: self = .preparing
        case .recording: self = .recording
        case .paused: self = .paused
        case .finalizing: self = .finalizing
        case .error(let msg): self = .error(msg)
        }
    }

    public var meetingState: MeetingState {
        switch self {
        case .idle: .idle
        case .preparing: .preparing
        case .recording: .recording
        case .paused: .paused
        case .finalizing: .finalizing
        case .error(let msg): .error(msg)
        }
    }
    #endif
}

public struct WorkspaceMeetingLiveSnapshot: Codable, Sendable, Equatable {
    public var documentID: UUID
    public var title: String
    public var startedAt: Date
    public var elapsedSeconds: TimeInterval
    public var participants: [MeetingParticipant]
    public var turns: [MeetingTurn]
    public var draftFilePath: String?

    public init(
        documentID: UUID,
        title: String,
        startedAt: Date,
        elapsedSeconds: TimeInterval,
        participants: [MeetingParticipant],
        turns: [MeetingTurn],
        draftFilePath: String? = nil
    ) {
        self.documentID = documentID
        self.title = title
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.participants = participants
        self.turns = turns
        self.draftFilePath = draftFilePath
    }

    #if os(macOS)
    public init(_ snapshot: MeetingLiveSnapshot) {
        self.documentID = snapshot.documentID
        self.title = snapshot.title
        self.startedAt = snapshot.startedAt
        self.elapsedSeconds = snapshot.elapsedSeconds
        self.participants = snapshot.participants
        self.turns = snapshot.turns
        self.draftFilePath = snapshot.draftFileURL?.path
    }

    public var meetingLiveSnapshot: MeetingLiveSnapshot {
        MeetingLiveSnapshot(
            documentID: documentID,
            title: title,
            startedAt: startedAt,
            elapsedSeconds: elapsedSeconds,
            participants: participants,
            turns: turns,
            draftFileURL: draftFilePath.map { URL(fileURLWithPath: $0) }
        )
    }
    #endif
}

// MARK: - Talon DTOs

public enum TalonCaptureModeDTO: String, Codable, CaseIterable, Sendable, Equatable {
    case region
    case window
    case scrolling
    case fullScreen
}

public struct TalonFrozenDisplayDTO: Codable, Sendable, Equatable {
    public var displayID: UInt32
    public var imagePath: String
    public var displayScale: Double
    public var displayFrame: WorkspaceRect
    public var screenFrame: WorkspaceRect

    public init(
        displayID: UInt32,
        imagePath: String,
        displayScale: Double,
        displayFrame: WorkspaceRect,
        screenFrame: WorkspaceRect
    ) {
        self.displayID = displayID
        self.imagePath = imagePath
        self.displayScale = displayScale
        self.displayFrame = displayFrame
        self.screenFrame = screenFrame
    }
}

public struct TalonWindowCandidateDTO: Codable, Sendable, Equatable {
    public var windowID: UInt32
    public var appKitFrame: WorkspaceRect
    public var title: String
    public var appName: String
    public var bundleID: String?

    public init(
        windowID: UInt32,
        appKitFrame: WorkspaceRect,
        title: String,
        appName: String,
        bundleID: String? = nil
    ) {
        self.windowID = windowID
        self.appKitFrame = appKitFrame
        self.title = title
        self.appName = appName
        self.bundleID = bundleID
    }
}

public struct TalonOverlayRequestDTO: Codable, Sendable, Equatable {
    public var requestID: UUID
    public var initialMode: TalonCaptureModeDTO
    public var frozenDisplays: [TalonFrozenDisplayDTO]
    public var windowCandidates: [TalonWindowCandidateDTO]
    public var sessionTempDir: String

    public init(
        requestID: UUID,
        initialMode: TalonCaptureModeDTO,
        frozenDisplays: [TalonFrozenDisplayDTO],
        windowCandidates: [TalonWindowCandidateDTO],
        sessionTempDir: String
    ) {
        self.requestID = requestID
        self.initialMode = initialMode
        self.frozenDisplays = frozenDisplays
        self.windowCandidates = windowCandidates
        self.sessionTempDir = sessionTempDir
    }
}

public enum TalonOverlayOutcomeDTO: Codable, Sendable, Equatable {
    case region(rect: WorkspaceRect, displayID: UInt32?)
    case window(windowID: UInt32)
    case scrolling(rect: WorkspaceRect, windowID: UInt32?, displayID: UInt32?)
    case fullScreen(displayID: UInt32)
    case cancelled
}

public struct TalonCapturedScreenshotDTO: Codable, Sendable, Equatable {
    public var captureID: UUID
    public var imagePath: String
    public var displayScale: Double
    public var logicalSize: WorkspaceSize
    public var sourceScreenFrame: WorkspaceRect
    public var notice: String?
    public var capturedAt: Date
    public var captureMode: TalonCaptureModeDTO
    public var sourceAppName: String?
    public var sourceBundleID: String?
    public var sourceWindowTitle: String?
    public var cleanupFileOnClose: Bool

    public init(
        captureID: UUID,
        imagePath: String,
        displayScale: Double,
        logicalSize: WorkspaceSize,
        sourceScreenFrame: WorkspaceRect,
        notice: String? = nil,
        capturedAt: Date = Date(),
        captureMode: TalonCaptureModeDTO = .region,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        sourceWindowTitle: String? = nil,
        cleanupFileOnClose: Bool = true
    ) {
        self.captureID = captureID
        self.imagePath = imagePath
        self.displayScale = displayScale
        self.logicalSize = logicalSize
        self.sourceScreenFrame = sourceScreenFrame
        self.notice = notice
        self.capturedAt = capturedAt
        self.captureMode = captureMode
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.sourceWindowTitle = sourceWindowTitle
        self.cleanupFileOnClose = cleanupFileOnClose
    }
}

public struct TalonPreferencesDTO: Codable, Sendable, Equatable {
    public var saveDirectoryPath: String
    public var defaultFont: String
    public var defaultFontSize: Double
    public var dictationShortcutLabel: String
    public var corvidSpecies: String

    public init(
        saveDirectoryPath: String,
        defaultFont: String,
        defaultFontSize: Double,
        dictationShortcutLabel: String,
        corvidSpecies: String
    ) {
        self.saveDirectoryPath = saveDirectoryPath
        self.defaultFont = defaultFont
        self.defaultFontSize = defaultFontSize
        self.dictationShortcutLabel = dictationShortcutLabel
        self.corvidSpecies = corvidSpecies
    }
}

// MARK: - Quill DTOs

public struct QuillPreferencesDTO: Codable, Sendable, Equatable {
    public var notesDirectoryPath: String
    public var isUsingCustomDirectory: Bool
    public var autoTidyVoiceNotes: Bool
    public var corvidSpecies: String
    public var dictationShortcutLabel: String
    public var tidierIsAvailable: Bool
    public var tidierAvailabilityRaw: String
    public var tidierAvailabilityReason: String

    public init(
        notesDirectoryPath: String,
        isUsingCustomDirectory: Bool,
        autoTidyVoiceNotes: Bool,
        corvidSpecies: String,
        dictationShortcutLabel: String,
        tidierIsAvailable: Bool,
        tidierAvailabilityRaw: String,
        tidierAvailabilityReason: String
    ) {
        self.notesDirectoryPath = notesDirectoryPath
        self.isUsingCustomDirectory = isUsingCustomDirectory
        self.autoTidyVoiceNotes = autoTidyVoiceNotes
        self.corvidSpecies = corvidSpecies
        self.dictationShortcutLabel = dictationShortcutLabel
        self.tidierIsAvailable = tidierIsAvailable
        self.tidierAvailabilityRaw = tidierAvailabilityRaw
        self.tidierAvailabilityReason = tidierAvailabilityReason
    }
}

public enum QuillNoteChangeKind: String, Codable, Sendable, Equatable {
    case created
    case updated
    case renamed
    case deleted
    case folderChanged
}

public struct QuillNoteChangedDTO: Codable, Sendable, Equatable {
    public var kind: QuillNoteChangeKind
    public var noteID: UUID?
    public var filePath: String?

    public init(kind: QuillNoteChangeKind, noteID: UUID? = nil, filePath: String? = nil) {
        self.kind = kind
        self.noteID = noteID
        self.filePath = filePath
    }
}

public struct QuillActiveNoteDTO: Codable, Sendable, Equatable {
    public var id: String?
    public var title: String?
    public var filePath: String?
    public var tags: [String]
    public var isPinned: Bool
    public var wordCount: Int
    public var bodyPreview: String
    public var updatedAt: Date?

    public init(
        id: String?,
        title: String?,
        filePath: String?,
        tags: [String] = [],
        isPinned: Bool = false,
        wordCount: Int = 0,
        bodyPreview: String = "",
        updatedAt: Date? = nil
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

// MARK: - Conspiracy DTOs

public struct ConspiracyStateSnapshotDTO: Codable, Sendable, Equatable {
    public var meetings: [MeetingSummary]
    public var selectedMeetingID: UUID?
    public var activeDocument: MeetingDocument?
    public var rawMarkdown: String
    public var recordingState: WorkspaceMeetingState
    public var elapsedSeconds: Double
    public var liveSnapshot: WorkspaceMeetingLiveSnapshot?
    public var systemAudioSilentWarning: Bool
    public var isMicMuted: Bool
    public var activeMicrophoneName: String
    public var activeSpeechModelName: String
    public var isSpeechModelReady: Bool
    public var isMicrophoneGranted: Bool
    public var diarizationModel: WorkspaceDiarizationModel
    public var isDiarizerInstalled: Bool
    public var installedDiarizerModels: [WorkspaceDiarizationModel]
    public var isPreparingDiarizer: Bool
    public var preparingDiarizerModel: WorkspaceDiarizationModel?
    public var diarizerDownloadProgress: Double?
    public var diarizerErrorMessage: String?
    public var systemAudioGranted: Bool
    public var systemAudioDenied: Bool
    public var meetingsFolderPath: String
    public var isUsingCustomFolder: Bool
    public var corvidSpecies: String
    public var gitSync: WorkspaceGitSyncState
    public var errorMessage: String?
    public var flockTransitionToken: Int
    public var holdingPreLiveView: Bool

    public init(
        meetings: [MeetingSummary],
        selectedMeetingID: UUID?,
        activeDocument: MeetingDocument?,
        rawMarkdown: String,
        recordingState: WorkspaceMeetingState,
        elapsedSeconds: Double,
        liveSnapshot: WorkspaceMeetingLiveSnapshot?,
        systemAudioSilentWarning: Bool,
        isMicMuted: Bool,
        activeMicrophoneName: String,
        activeSpeechModelName: String,
        isSpeechModelReady: Bool,
        isMicrophoneGranted: Bool,
        diarizationModel: WorkspaceDiarizationModel,
        isDiarizerInstalled: Bool,
        installedDiarizerModels: [WorkspaceDiarizationModel],
        isPreparingDiarizer: Bool,
        preparingDiarizerModel: WorkspaceDiarizationModel?,
        diarizerDownloadProgress: Double?,
        diarizerErrorMessage: String?,
        systemAudioGranted: Bool,
        systemAudioDenied: Bool,
        meetingsFolderPath: String,
        isUsingCustomFolder: Bool,
        corvidSpecies: String,
        gitSync: WorkspaceGitSyncState,
        errorMessage: String?,
        flockTransitionToken: Int,
        holdingPreLiveView: Bool
    ) {
        self.meetings = meetings
        self.selectedMeetingID = selectedMeetingID
        self.activeDocument = activeDocument
        self.rawMarkdown = rawMarkdown
        self.recordingState = recordingState
        self.elapsedSeconds = elapsedSeconds
        self.liveSnapshot = liveSnapshot
        self.systemAudioSilentWarning = systemAudioSilentWarning
        self.isMicMuted = isMicMuted
        self.activeMicrophoneName = activeMicrophoneName
        self.activeSpeechModelName = activeSpeechModelName
        self.isSpeechModelReady = isSpeechModelReady
        self.isMicrophoneGranted = isMicrophoneGranted
        self.diarizationModel = diarizationModel
        self.isDiarizerInstalled = isDiarizerInstalled
        self.installedDiarizerModels = installedDiarizerModels
        self.isPreparingDiarizer = isPreparingDiarizer
        self.preparingDiarizerModel = preparingDiarizerModel
        self.diarizerDownloadProgress = diarizerDownloadProgress
        self.diarizerErrorMessage = diarizerErrorMessage
        self.systemAudioGranted = systemAudioGranted
        self.systemAudioDenied = systemAudioDenied
        self.meetingsFolderPath = meetingsFolderPath
        self.isUsingCustomFolder = isUsingCustomFolder
        self.corvidSpecies = corvidSpecies
        self.gitSync = gitSync
        self.errorMessage = errorMessage
        self.flockTransitionToken = flockTransitionToken
        self.holdingPreLiveView = holdingPreLiveView
    }
}

// MARK: - Protocol Envelope & Messages

public struct WorkspaceIPCEnvelope: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let seq: UInt64
    public let message: WorkspaceIPCMessage

    public init(version: Int = WorkspaceIPCEnvelope.currentVersion, seq: UInt64, message: WorkspaceIPCMessage) {
        self.version = version
        self.seq = seq
        self.message = message
    }
}

public enum WorkspaceIPCMessage: Codable, Sendable, Equatable {
    // Handshake & health
    case hello(section: WorkspaceSection, pid: Int32, bundleID: String)
    case helloAck(hostPID: Int32, hostBundleID: String)
    case ping
    case pong

    // Common workspace lifecycle & actions
    case show
    case focus
    case toggle
    case close
    case quit
    case openSettings(tab: WorkspaceSettingsTab?)
    case corvidSpeciesChanged(species: String)
    case gitSyncState(WorkspaceGitSyncState)
    case gitSyncNow
    case helperReady(section: WorkspaceSection)
    case helperClosing(section: WorkspaceSection)

    // Talon (Host -> Helper)
    case talonPreferences(TalonPreferencesDTO)
    case talonPresentOverlay(TalonOverlayRequestDTO)
    case talonCancelOverlay(requestID: UUID?)
    case talonOpenEditor(TalonCapturedScreenshotDTO)
    case talonFocusEditor
    case talonCloseEditor
    case talonGlobalDictationHotkey(pressed: Bool)
    case talonVoiceAudioLevel(Float)
    case talonVoiceCompleted(requestID: UUID, text: String)
    case talonVoiceError(requestID: UUID, message: String)
    case talonVoiceCancelled(requestID: UUID)
    case talonCaptureFailure(message: String)
    case talonDictationShortcutLabel(String)

    // Talon (Helper -> Host)
    case talonOverlayPresented(requestID: UUID)
    case talonOverlayOutcome(requestID: UUID, outcome: TalonOverlayOutcomeDTO)
    case talonVoiceStart(requestID: UUID)
    case talonVoiceStop(requestID: UUID)
    case talonVoiceCancel(requestID: UUID)
    case talonEditorVisibilityChanged(visible: Bool)
    case talonCaptureExported(captureID: UUID, savedFilePath: String?, wasCopied: Bool, wasSaved: Bool, annotationText: String)
    case talonSaveDirectoryChooseRequest
    case talonSaveDirectoryChanged(path: String)
    case talonTypographyDefaultsChanged(font: String, fontSize: Double)

    // Quill (Host -> Helper)
    case quillPreferences(QuillPreferencesDTO)
    case quillNewNote(startDictating: Bool)
    case quillOpenNote(id: UUID?, filePath: String?)
    case quillReloadFromDisk
    case quillHotkeyLabel(String)
    case quillGlobalDictationHotkey(pressed: Bool)
    case quillDictationState(phase: WorkspaceQuillDictationPhase)
    case quillDictationTranscript(requestID: UUID, update: WorkspaceLiveTranscriptUpdate)
    case quillDictationCompleted(requestID: UUID, text: String)
    case quillDictationError(requestID: UUID, message: String)
    case quillDictationCancelled(requestID: UUID)
    case quillAudioLevel(Float)
    case quillTidyMarkdownResult(requestID: UUID, text: String?, error: String?)

    // Quill (Helper -> Host)
    case quillDictationStart(requestID: UUID, noteID: UUID)
    case quillDictationStop(requestID: UUID)
    case quillDictationCancel(requestID: UUID)
    case quillTidyMarkdown(requestID: UUID, text: String, scope: WorkspaceTidyScope, title: String?)
    case quillSyncConflicts([GitSyncConflictRecord])
    case quillOpenConflict(id: UUID)
    case quillDismissConflict(id: UUID)
    case quillNoteChanged(QuillNoteChangedDTO)
    case quillActiveNoteChanged(QuillActiveNoteDTO)
    case quillAutoTidyChanged(Bool)
    case quillNotesDirectoryChanged(path: String?)
    case quillPruneConflictsRequest

    // Conspiracy (Host -> Helper)
    case conspiracySnapshot(ConspiracyStateSnapshotDTO)
    case conspiracyMeetingState(state: WorkspaceMeetingState, elapsedSeconds: Double, errorMessage: String?)
    case conspiracyLiveSnapshot(WorkspaceMeetingLiveSnapshot?)
    case conspiracyAudioLevels(mic: Float, remote: Float)
    case conspiracySystemAudioSilentWarning(Bool)
    case conspiracyActiveDocument(meetingID: UUID?, document: MeetingDocument?, rawMarkdown: String)
    case conspiracyError(String?)
    case conspiracyDiarizerProgress(
        isPreparing: Bool,
        model: WorkspaceDiarizationModel?,
        progress: Double?,
        error: String?,
        isInstalled: Bool
    )

    // Conspiracy (Helper -> Host)
    case conspiracyRequestSnapshot
    case conspiracyStartMeeting
    case conspiracyPauseOrResume
    case conspiracyStopAndSave
    case conspiracyCancelAndDiscard
    case conspiracyToggleMicMute
    case conspiracySelectMeeting(id: UUID?)
    case conspiracyUpdateActiveTitle(title: String)
    case conspiracyRenameMeeting(id: UUID, title: String)
    case conspiracyRenameSpeaker(speaker: MeetingSpeakerID, name: String, isLive: Bool, meetingID: UUID?)
    case conspiracyDeleteMeeting(id: UUID)
    case conspiracyChooseMeetingsFolder
    case conspiracySetMeetingsDirectory(path: String?)
    case conspiracyResetMeetingsFolder
    case conspiracyRevealMeetingsFolder
    case conspiracyRequestSystemAudioAccess
    case conspiracyOpenSystemAudioSettings
    case conspiracyDownloadDiarizerModel(WorkspaceDiarizationModel)
    case conspiracyCancelDiarizerDownload
    case conspiracySelectDiarizationModel(WorkspaceDiarizationModel)
    case conspiracyRemoveDiarizationModel(WorkspaceDiarizationModel)
    case conspiracyOpenQuickDictionary(text: String)
    case conspiracyCopyMarkdown(meetingID: UUID?)
    case conspiracyCopyFilePath(meetingID: UUID?)
    case conspiracyRevealInFinder(meetingID: UUID?)
    case conspiracyOpenInDefaultEditor(meetingID: UUID?)
}

// MARK: - Length-Prefixed Framing

public enum WorkspaceIPCFraming {
    public static let headerSize = 4

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encodeFrame(_ envelope: WorkspaceIPCEnvelope, encoder: JSONEncoder = makeEncoder()) throws -> Data {
        let payload = try encoder.encode(envelope)
        guard payload.count <= WorkspaceIPCSocketPath.maxFrameBytes else {
            throw WorkspaceIPCError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(capacity: headerSize + payload.count)
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    /// Extracts all complete length-prefixed envelopes from `buffer`, mutating `buffer` to drop consumed bytes.
    public static func drainFrames(
        from buffer: inout Data,
        decoder: JSONDecoder = makeDecoder()
    ) throws -> [WorkspaceIPCEnvelope] {
        var envelopes: [WorkspaceIPCEnvelope] = []
        while buffer.count >= headerSize {
            let length: Int = buffer.withUnsafeBytes { raw in
                let b0 = UInt32(raw[0])
                let b1 = UInt32(raw[1])
                let b2 = UInt32(raw[2])
                let b3 = UInt32(raw[3])
                return Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            }
            guard length > 0, length <= WorkspaceIPCSocketPath.maxFrameBytes else {
                throw WorkspaceIPCError.frameTooLarge(length)
            }
            let totalSize = headerSize + length
            guard buffer.count >= totalSize else { break }
            let startIndex = buffer.index(buffer.startIndex, offsetBy: headerSize)
            let endIndex = buffer.index(startIndex, offsetBy: length)
            let payload = buffer[startIndex..<endIndex]
            let envelope = try decoder.decode(WorkspaceIPCEnvelope.self, from: payload)
            buffer.removeSubrange(buffer.startIndex..<endIndex)
            envelopes.append(envelope)
        }
        return envelopes
    }
}

// MARK: - Unix Domain Socket Transport (macOS)

#if os(macOS)

private func fillSockAddrUn(_ addr: inout sockaddr_un, path: String) throws {
    try WorkspaceIPCSocketPath.validateSocketPathLength(path)
    addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    let maxCapacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxCapacity else {
        throw WorkspaceIPCError.pathTooLong(actual: pathBytes.count, max: maxCapacity - 1)
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: UInt8.self, capacity: maxCapacity) { bytes in
            for (i, b) in pathBytes.enumerated() {
                bytes[i] = b
            }
            bytes[pathBytes.count] = 0
        }
    }
}

private func suppressSIGPIPE(fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

private func setNonBlocking(fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}

private func readPeerIdentity(fd: Int32) -> (uid: uid_t?, pid: pid_t?) {
    var uid: uid_t = 0
    var gid: gid_t = 0
    let peerUID: uid_t? = (getpeereid(fd, &uid, &gid) == 0) ? uid : nil

    var pid: pid_t = 0
    var pidSize = socklen_t(MemoryLayout<pid_t>.size)
    let peerPID: pid_t? = (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0 && pid > 0) ? pid : nil
    return (peerUID, peerPID)
}

private func writeAllBytes(fd: Int32, data: Data) -> Int32? {
    data.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var written = 0
        let total = rawBuffer.count
        var retries = 0
        while written < total {
            let n = Darwin.send(fd, base.advanced(by: written), total - written, 0)
            if n > 0 {
                written += n
                retries = 0
                continue
            }
            if n == -1 && (errno == EINTR) {
                continue
            }
            if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) && retries < 200 {
                retries += 1
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&pfd, 1, 25)
                continue
            }
            return n == -1 ? errno : EPIPE
        }
        return nil
    }
}

private final class SendResultBox: @unchecked Sendable {
    var ok = false
}

private final class IPCConnection: @unchecked Sendable {
    let id: UUID
    let fd: Int32
    let peerPID: pid_t?
    var section: WorkspaceSection?
    var announcedPID: Int32?
    var announcedBundleID: String?

    private let readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var decoder = WorkspaceIPCFraming.makeDecoder()
    private var closed = false
    private let lock = NSLock()

    var onEnvelope: (@Sendable (IPCConnection, WorkspaceIPCEnvelope) -> Void)?
    var onClose: (@Sendable (IPCConnection) -> Void)?

    init(id: UUID = UUID(), fd: Int32, peerPID: pid_t?, labelPrefix: String) {
        self.id = id
        self.fd = fd
        self.peerPID = peerPID
        self.readQueue = DispatchQueue(label: "\(labelPrefix).read.\(id.uuidString.prefix(8))", qos: .userInteractive)
        self.writeQueue = DispatchQueue(label: "\(labelPrefix).write.\(id.uuidString.prefix(8))", qos: .userInteractive)
    }

    func start() {
        suppressSIGPIPE(fd: fd)
        setNonBlocking(fd: fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        source.setCancelHandler { [weak self] in
            self?.finalizeClose()
        }
        lock.lock()
        readSource = source
        lock.unlock()
        source.resume()
    }

    func send(_ data: Data, completion: (@Sendable (Bool) -> Void)? = nil) {
        writeQueue.async { [weak self] in
            guard let self, !self.isClosed else {
                completion?(false)
                return
            }
            if let _ = writeAllBytes(fd: self.fd, data: data) {
                self.close()
                completion?(false)
            } else {
                completion?(true)
            }
        }
    }

    /// Blocks up to `timeout` seconds until all previously enqueued frames have been written.
    func flush(timeout: TimeInterval = 0.25) {
        let sem = DispatchSemaphore(value: 0)
        writeQueue.async {
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + max(0.01, timeout))
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let source = readSource
        readSource = nil
        lock.unlock()

        if let source {
            source.cancel()
        } else {
            finalizeClose()
        }
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func handleReadable() {
        var scratch = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.recv(fd, &scratch, scratch.count, 0)
            if n > 0 {
                readBuffer.append(contentsOf: scratch[0..<n])
                continue
            }
            if n == 0 {
                close()
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            close()
            return
        }

        do {
            let envelopes = try WorkspaceIPCFraming.drainFrames(from: &readBuffer, decoder: decoder)
            for envelope in envelopes {
                onEnvelope?(self, envelope)
            }
        } catch {
            close()
        }
    }

    private func finalizeClose() {
        let cb: (@Sendable (IPCConnection) -> Void)?
        lock.lock()
        closed = true
        cb = onClose
        onClose = nil
        onEnvelope = nil
        lock.unlock()
        Darwin.close(fd)
        cb?(self)
    }
}

/// Host-side Unix domain socket server hosted inside `Corvanib.app`.
/// Enforces `0700` directory + `0600` socket permissions, validates peer UID matches `getuid()`
/// and peer PID via `LOCAL_PEERPID`, and routes length-prefixed JSON envelopes per `WorkspaceSection`.
public final class WorkspaceIPCServer: @unchecked Sendable {
    public struct PeerInfo: Sendable, Equatable {
        public let connectionID: UUID
        public let section: WorkspaceSection
        public let pid: pid_t
        public let bundleID: String
    }

    public let socketURL: URL
    public var allowedPeerPIDValidator: (@Sendable (pid_t) -> Bool)?
    public var onPeerConnected: (@Sendable (PeerInfo) -> Void)?
    public var onMessage: (@Sendable (PeerInfo, WorkspaceIPCEnvelope) -> Void)?
    public var onPeerDisconnected: (@Sendable (PeerInfo) -> Void)?

    private let acceptQueue = DispatchQueue(label: "com.corvanib.ipc.server.accept", qos: .userInteractive)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [UUID: IPCConnection] = [:]
    private var sectionConnections: [WorkspaceSection: UUID] = [:]
    private var nextSeq: UInt64 = 1
    private let encoder = WorkspaceIPCFraming.makeEncoder()
    private let encoderLock = NSLock()
    private var started = false

    public init(socketURL: URL) {
        self.socketURL = socketURL
    }

    deinit {
        stop()
    }

    public func start() throws {
        stateLock.lock()
        if started {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let dirURL = socketURL.deletingLastPathComponent()
        try WorkspaceIPCSocketPath.ensurePrivateDirectory(at: dirURL)
        try WorkspaceIPCSocketPath.validateSocketPathLength(socketURL.path)

        // Remove stale socket file from a prior crashed instance.
        var st = stat()
        if lstat(socketURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw WorkspaceIPCError.directorySecurityViolation("Existing socket path is not a socket: \(socketURL.path)")
            }
            guard st.st_uid == getuid() else {
                throw WorkspaceIPCError.directorySecurityViolation("Existing socket owned by uid \(st.st_uid)")
            }
            _ = unlink(socketURL.path)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw WorkspaceIPCError.socketCreateFailed(errno)
        }

        var addr = sockaddr_un()
        do {
            try fillSockAddrUn(&addr, path: socketURL.path)
        } catch {
            Darwin.close(fd)
            throw error
        }

        // Restrict socket creation mode to 0600 immediately, then chmod explicitly as defense-in-depth.
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw WorkspaceIPCError.bindFailed(err)
        }

        guard chmod(socketURL.path, 0o600) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = unlink(socketURL.path)
            throw WorkspaceIPCError.directorySecurityViolation("chmod 0600 on socket failed with errno \(err)")
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = unlink(socketURL.path)
            throw WorkspaceIPCError.listenFailed(err)
        }

        setNonBlocking(fd: fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        stateLock.lock()
        listenFD = fd
        acceptSource = source
        started = true
        stateLock.unlock()

        source.resume()
    }

    public func stop() {
        let sourceToCancel: DispatchSourceRead?
        let connsToClose: [IPCConnection]
        let shouldUnlink: Bool

        stateLock.lock()
        shouldUnlink = started
        started = false
        sourceToCancel = acceptSource
        acceptSource = nil
        listenFD = -1
        connsToClose = Array(connections.values)
        connections.removeAll()
        sectionConnections.removeAll()
        stateLock.unlock()

        sourceToCancel?.cancel()
        for conn in connsToClose {
            conn.close()
        }
        if shouldUnlink {
            _ = unlink(socketURL.path)
        }
    }

    public func isConnected(_ section: WorkspaceSection) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let id = sectionConnections[section] else { return false }
        return connections[id] != nil
    }

    public func connectedPeer(for section: WorkspaceSection) -> PeerInfo? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let id = sectionConnections[section], let conn = connections[id], let pid = conn.peerPID else {
            return nil
        }
        return PeerInfo(
            connectionID: conn.id,
            section: section,
            pid: pid,
            bundleID: conn.announcedBundleID ?? ""
        )
    }

    @discardableResult
    public func send(_ message: WorkspaceIPCMessage, to section: WorkspaceSection) -> Bool {
        stateLock.lock()
        guard let id = sectionConnections[section], let conn = connections[id] else {
            stateLock.unlock()
            return false
        }
        stateLock.unlock()
        guard let data = encodeEnvelope(message) else { return false }
        conn.send(data)
        return true
    }

    /// Sends `message` and waits up to `timeout` seconds for the frame to be flushed to the socket.
    @discardableResult
    public func sendAndFlush(_ message: WorkspaceIPCMessage, to section: WorkspaceSection, timeout: TimeInterval = 0.25) -> Bool {
        stateLock.lock()
        guard let id = sectionConnections[section], let conn = connections[id] else {
            stateLock.unlock()
            return false
        }
        stateLock.unlock()
        guard let data = encodeEnvelope(message) else { return false }
        let sem = DispatchSemaphore(value: 0)
        let box = SendResultBox()
        conn.send(data) { success in
            box.ok = success
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + max(0.01, timeout))
        return box.ok
    }

    public func broadcast(_ message: WorkspaceIPCMessage) {
        guard let data = encodeEnvelope(message) else { return }
        stateLock.lock()
        let targets = Array(connections.values)
        stateLock.unlock()
        for conn in targets {
            conn.send(data)
        }
    }

    private func encodeEnvelope(_ message: WorkspaceIPCMessage) -> Data? {
        encoderLock.lock()
        let seq = nextSeq
        nextSeq &+= 1
        let envelope = WorkspaceIPCEnvelope(seq: seq, message: message)
        let data = try? WorkspaceIPCFraming.encodeFrame(envelope, encoder: encoder)
        encoderLock.unlock()
        return data
    }

    private func acceptPendingConnections() {
        while true {
            stateLock.lock()
            let fd = listenFD
            stateLock.unlock()
            guard fd >= 0 else { return }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(fd, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                return
            }

            let identity = readPeerIdentity(fd: clientFD)
            guard identity.uid == getuid(), let peerPID = identity.pid else {
                Darwin.close(clientFD)
                continue
            }
            if let validator = allowedPeerPIDValidator, !validator(peerPID) {
                Darwin.close(clientFD)
                continue
            }

            let conn = IPCConnection(fd: clientFD, peerPID: peerPID, labelPrefix: "com.corvanib.ipc.srv")
            conn.onEnvelope = { [weak self] connection, envelope in
                self?.handleEnvelope(envelope, from: connection)
            }
            conn.onClose = { [weak self] connection in
                self?.handleClosed(connection)
            }

            stateLock.lock()
            connections[conn.id] = conn
            stateLock.unlock()

            conn.start()
        }
    }

    private func handleEnvelope(_ envelope: WorkspaceIPCEnvelope, from conn: IPCConnection) {
        if case .hello(let section, let announcedPID, let bundleID) = envelope.message {
            guard let peerPID = conn.peerPID, peerPID == announcedPID else {
                conn.close()
                return
            }

            let replacedConnection: IPCConnection?
            stateLock.lock()
            conn.section = section
            conn.announcedPID = announcedPID
            conn.announcedBundleID = bundleID
            if let oldID = sectionConnections[section], oldID != conn.id {
                replacedConnection = connections[oldID]
            } else {
                replacedConnection = nil
            }
            sectionConnections[section] = conn.id
            stateLock.unlock()

            replacedConnection?.close()

            if let ackData = encodeEnvelope(.helloAck(
                hostPID: ProcessInfo.processInfo.processIdentifier,
                hostBundleID: Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur"
            )) {
                conn.send(ackData)
            }

            let info = PeerInfo(connectionID: conn.id, section: section, pid: peerPID, bundleID: bundleID)
            onPeerConnected?(info)
            onMessage?(info, envelope)
            return
        }

        if case .ping = envelope.message {
            if let pongData = encodeEnvelope(.pong) {
                conn.send(pongData)
            }
            return
        }

        guard let section = conn.section, let peerPID = conn.peerPID else {
            // Require handshake before processing any other message.
            conn.close()
            return
        }
        let info = PeerInfo(connectionID: conn.id, section: section, pid: peerPID, bundleID: conn.announcedBundleID ?? "")
        onMessage?(info, envelope)
    }

    private func handleClosed(_ conn: IPCConnection) {
        var disconnectedPeer: PeerInfo?
        stateLock.lock()
        connections.removeValue(forKey: conn.id)
        if let section = conn.section {
            if sectionConnections[section] == conn.id {
                sectionConnections.removeValue(forKey: section)
            }
            if let peerPID = conn.peerPID {
                disconnectedPeer = PeerInfo(
                    connectionID: conn.id,
                    section: section,
                    pid: peerPID,
                    bundleID: conn.announcedBundleID ?? ""
                )
            }
        }
        stateLock.unlock()

        if let disconnectedPeer {
            onPeerDisconnected?(disconnectedPeer)
        }
    }
}

/// Helper-side Unix domain socket client hosted inside `Talon.app`, `Quill.app`, and `Conspiracy.app`.
/// Automatically sends `hello(section, pid, bundleID)`, validates the host peer UID/PID,
/// and supports clean shutdown or capped exponential reconnect.
public final class WorkspaceIPCClient: @unchecked Sendable {
    public let socketURL: URL
    public let section: WorkspaceSection
    public let bundleID: String
    public let expectedHostPID: pid_t?

    public var autoReconnect: Bool = true
    public var onConnected: (@Sendable () -> Void)?
    public var onMessage: (@Sendable (WorkspaceIPCEnvelope) -> Void)?
    public var onDisconnected: (@Sendable () -> Void)?

    private let lifecycleQueue = DispatchQueue(label: "com.corvanib.ipc.client.lifecycle", qos: .userInitiated)
    private let stateLock = NSLock()
    private var connection: IPCConnection?
    private var shouldRun = false
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var nextSeq: UInt64 = 1
    private let encoder = WorkspaceIPCFraming.makeEncoder()
    private let encoderLock = NSLock()

    public init(
        socketURL: URL,
        section: WorkspaceSection,
        bundleID: String = Bundle.main.bundleIdentifier ?? "",
        expectedHostPID: pid_t? = nil
    ) {
        self.socketURL = socketURL
        self.section = section
        self.bundleID = bundleID
        self.expectedHostPID = expectedHostPID
    }

    deinit {
        disconnect()
    }

    public var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connection != nil
    }

    public func connect() {
        stateLock.lock()
        shouldRun = true
        reconnectAttempt = 0
        stateLock.unlock()
        lifecycleQueue.async { [weak self] in
            self?.attemptConnect()
        }
    }

    public func disconnect() {
        let existing: IPCConnection?
        let workItem: DispatchWorkItem?
        stateLock.lock()
        shouldRun = false
        workItem = reconnectWorkItem
        reconnectWorkItem = nil
        existing = connection
        connection = nil
        stateLock.unlock()
        workItem?.cancel()
        existing?.close()
    }

    @discardableResult
    public func send(_ message: WorkspaceIPCMessage) -> Bool {
        stateLock.lock()
        guard let conn = connection else {
            stateLock.unlock()
            return false
        }
        stateLock.unlock()
        guard let data = encodeEnvelope(message) else { return false }
        conn.send(data)
        return true
    }

    /// Sends `message` and waits up to `timeout` seconds for it to be written to the socket,
    /// avoiding lost final messages (e.g. `.helperClosing`) right before `disconnect()` / exit.
    @discardableResult
    public func sendAndFlush(_ message: WorkspaceIPCMessage, timeout: TimeInterval = 0.25) -> Bool {
        stateLock.lock()
        guard let conn = connection else {
            stateLock.unlock()
            return false
        }
        stateLock.unlock()
        guard let data = encodeEnvelope(message) else { return false }
        let sem = DispatchSemaphore(value: 0)
        let box = SendResultBox()
        conn.send(data) { success in
            box.ok = success
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + max(0.01, timeout))
        return box.ok
    }

    /// Waits up to `timeout` seconds for any previously queued outbound frames to finish writing.
    public func flush(timeout: TimeInterval = 0.25) {
        stateLock.lock()
        let conn = connection
        stateLock.unlock()
        conn?.flush(timeout: timeout)
    }

    private func encodeEnvelope(_ message: WorkspaceIPCMessage) -> Data? {
        encoderLock.lock()
        let seq = nextSeq
        nextSeq &+= 1
        let envelope = WorkspaceIPCEnvelope(seq: seq, message: message)
        let data = try? WorkspaceIPCFraming.encodeFrame(envelope, encoder: encoder)
        encoderLock.unlock()
        return data
    }

    private func attemptConnect() {
        stateLock.lock()
        let running = shouldRun
        let alreadyConnected = (connection != nil)
        stateLock.unlock()
        guard running, !alreadyConnected else { return }

        do {
            try WorkspaceIPCSocketPath.validateSocketPathLength(socketURL.path)
            var st = stat()
            guard lstat(socketURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFSOCK,
                  st.st_uid == getuid() else {
                scheduleReconnect()
                return
            }

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                scheduleReconnect()
                return
            }

            var addr = sockaddr_un()
            do {
                try fillSockAddrUn(&addr, path: socketURL.path)
            } catch {
                Darwin.close(fd)
                return
            }

            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard res == 0 else {
                Darwin.close(fd)
                scheduleReconnect()
                return
            }

            let peer = readPeerIdentity(fd: fd)
            guard peer.uid == getuid() else {
                Darwin.close(fd)
                scheduleReconnect()
                return
            }
            if let expected = expectedHostPID, let peerPID = peer.pid, peerPID != expected {
                Darwin.close(fd)
                return
            }

            let conn = IPCConnection(fd: fd, peerPID: peer.pid, labelPrefix: "com.corvanib.ipc.cli")
            conn.onEnvelope = { [weak self] _, envelope in
                guard let self else { return }
                if case .ping = envelope.message {
                    _ = self.send(.pong)
                    return
                }
                self.onMessage?(envelope)
            }
            conn.onClose = { [weak self] closedConn in
                self?.handleClosed(closedConn)
            }

            stateLock.lock()
            guard shouldRun else {
                stateLock.unlock()
                conn.close()
                return
            }
            connection = conn
            reconnectAttempt = 0
            stateLock.unlock()

            conn.start()

            if let helloData = encodeEnvelope(.hello(
                section: section,
                pid: ProcessInfo.processInfo.processIdentifier,
                bundleID: bundleID
            )) {
                conn.send(helloData)
            }
            onConnected?()
        } catch {
            scheduleReconnect()
        }
    }

    private func handleClosed(_ conn: IPCConnection) {
        let wasActive: Bool
        stateLock.lock()
        if connection?.id == conn.id {
            connection = nil
            wasActive = true
        } else {
            wasActive = false
        }
        stateLock.unlock()

        if wasActive {
            onDisconnected?()
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        stateLock.lock()
        guard shouldRun, autoReconnect else {
            stateLock.unlock()
            return
        }
        let attempt = reconnectAttempt
        reconnectAttempt = min(reconnectAttempt + 1, 6)
        reconnectWorkItem?.cancel()
        let delay = min(2.0, 0.05 * pow(1.8, Double(attempt)))
        let item = DispatchWorkItem { [weak self] in
            self?.attemptConnect()
        }
        reconnectWorkItem = item
        stateLock.unlock()
        lifecycleQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

/// Watches the parent `Corvanib.app` PID via `DispatchSourceProcess` so no orphan helper app
/// survives if the host quits or crashes unexpectedly.
public final class WorkspaceParentWatchdog {
    private var source: DispatchSourceProcess?
    private let onParentExit: () -> Void
    private var fired = false

    public init(parentPID: pid_t, onParentExit: @escaping () -> Void) {
        self.onParentExit = onParentExit
        guard parentPID > 0 else { return }

        if !Self.isProcessAlive(parentPID) {
            fired = true
            DispatchQueue.main.async { [onParentExit] in onParentExit() }
            return
        }

        let src = DispatchSource.makeProcessSource(identifier: parentPID, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            self?.triggerExit()
        }
        self.source = src
        src.resume()

        // Close the TOCTOU window in case the parent exited while installing the dispatch source.
        if !Self.isProcessAlive(parentPID) {
            triggerExit()
        }
    }

    deinit {
        cancel()
    }

    public func cancel() {
        source?.cancel()
        source = nil
    }

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func triggerExit() {
        guard !fired else { return }
        fired = true
        cancel()
        onParentExit()
    }
}

#endif
