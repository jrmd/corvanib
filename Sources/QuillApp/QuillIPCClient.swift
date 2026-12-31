import AppKit
import CorvanibCore
import Foundation

/// Helper-side IPC bridge connecting `Quill.app` to `Corvanib.app` over the private Unix domain socket.
@MainActor
final class QuillIPCClient: ObservableObject {
    static let shared = QuillIPCClient()

    private struct PendingDictation {
        let requestID: UUID
        let noteID: UUID
        let onLiveUpdate: @MainActor (LiveTranscriptUpdate) -> Void
        let onComplete: @MainActor (String) -> Void
        let onError: @MainActor (String) -> Void
        let onCancel: @MainActor () -> Void
    }

    private struct PendingTidy {
        let continuation: CheckedContinuation<String, Error>
    }

    struct TidyError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - Synced Host State

    @Published private(set) var gitSyncState: WorkspaceGitSyncState = .disabled
    @Published private(set) var syncConflicts: [GitSyncConflictRecord] = []
    @Published private(set) var dictationShortcutLabel: String = ""
    @Published private(set) var tidierIsAvailable: Bool = NoteMarkdownTidier.currentAvailability().isAvailable
    @Published private(set) var tidierAvailabilityReason: String = NoteMarkdownTidier.currentAvailability().userFacingReason
    @Published private(set) var isConnected: Bool = false

    /// High-frequency microphone input level pushed from `Corvanib.app` during dictation.
    /// Intentionally NOT `@Published` so 60fps `DitheredAudioWave` reads never invalidate SwiftUI trees.
    var audioLevel: Float = 0

    // MARK: - Host Command Callbacks

    var onShow: (() -> Void)?
    var onFocus: (() -> Void)?
    var onToggle: (() -> Void)?
    var onClose: (() -> Void)?
    var onQuit: (() -> Void)?
    var onNewNote: ((Bool) -> Void)?
    var onOpenNote: ((UUID?, String?) -> Void)?
    var onReloadFromDisk: (() -> Void)?
    var onPreferencesUpdated: ((QuillPreferencesDTO) -> Void)?
    var onGlobalDictationHotkey: ((Bool) -> Void)?
    var onDictationPhasePushed: ((WorkspaceQuillDictationPhase) -> Void)?

    // MARK: - Internal IPC State

    private var client: WorkspaceIPCClient?
    private var watchdog: WorkspaceParentWatchdog?
    private var pendingDictation: PendingDictation?
    private var pendingTidies: [UUID: PendingTidy] = [:]
    private var isShuttingDown = false

    private init() {}

    func start(config: WorkspaceIPCLaunchConfig) {
        guard client == nil else { return }

        let parentPID: pid_t
        if let explicit = config.parentPID {
            parentPID = explicit
        } else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: config.parentBundleID).first {
            parentPID = running.processIdentifier
        } else {
            NSApp.terminate(nil)
            return
        }

        watchdog = WorkspaceParentWatchdog(parentPID: parentPID) { [weak self] in
            Task { @MainActor [weak self] in
                self?.prepareForTermination()
                NSApp.terminate(nil)
            }
        }

        let socketURL = config.socketPath.map { URL(fileURLWithPath: $0) }
            ?? WorkspaceIPCSocketPath.socketURL(bundleID: config.parentBundleID)

        let ipc = WorkspaceIPCClient(
            socketURL: socketURL,
            section: .quill,
            bundleID: Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur.helper.quill",
            expectedHostPID: parentPID
        )
        ipc.onConnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isConnected = true
                ipc.send(.helperReady(section: .quill))
            }
        }
        ipc.onDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isConnected = false
                self.audioLevel = 0
                if let pending = self.pendingDictation {
                    self.pendingDictation = nil
                    pending.onError(String(localized: "Lost connection to Corvanib while dictating.", comment: "Error shown in Quill when IPC disconnects during dictation."))
                }
                self.failAllPendingTidies(with: String(localized: "Lost connection to Corvanib.", comment: "Error shown in Quill when IPC disconnects during Markdown tidy."))
            }
        }
        ipc.onMessage = { [weak self] envelope in
            Task { @MainActor [weak self] in
                self?.handleMessage(envelope.message)
            }
        }
        ipc.connect()
        self.client = ipc
    }

    func prepareForTermination() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        if let pending = pendingDictation {
            pendingDictation = nil
            client?.send(.quillDictationCancel(requestID: pending.requestID))
        }
        failAllPendingTidies(with: "Quill is closing.")
        _ = client?.sendAndFlush(.helperClosing(section: .quill))
        client?.disconnect()
        watchdog?.cancel()
        watchdog = nil
    }

    func notifyClosingAndTerminate() {
        prepareForTermination()
        NSApp.terminate(nil)
    }

    // MARK: - Outgoing Host Notifications & Commands

    func requestFocusOrShowFromReopen() {
        client?.send(.focus)
    }

    func sendNoteChanged(_ kind: QuillNoteChangeKind, noteID: UUID? = nil, fileURL: URL? = nil) {
        client?.send(.quillNoteChanged(QuillNoteChangedDTO(kind: kind, noteID: noteID, filePath: fileURL?.path)))
    }

    func sendActiveNoteChanged(_ dto: QuillActiveNoteDTO) {
        client?.send(.quillActiveNoteChanged(dto))
    }

    func sendAutoTidyChanged(_ enabled: Bool) {
        client?.send(.quillAutoTidyChanged(enabled))
    }

    func sendNotesDirectoryChanged(_ url: URL?) {
        client?.send(.quillNotesDirectoryChanged(path: url?.standardizedFileURL.path))
    }

    func sendPruneConflictsRequest() {
        client?.send(.quillPruneConflictsRequest)
    }

    func requestSyncNow() {
        client?.send(.gitSyncNow)
    }

    func requestOpenSyncSettings() {
        client?.send(.openSettings(tab: .sync))
    }

    func requestOpenConflict(_ conflict: GitSyncConflictRecord) {
        client?.send(.quillOpenConflict(id: conflict.id))
    }

    func requestDismissConflict(_ conflict: GitSyncConflictRecord) {
        client?.send(.quillDismissConflict(id: conflict.id))
    }

    // MARK: - Dictation RPC

    func startDictation(
        noteID: UUID,
        onLiveUpdate: @escaping @MainActor (LiveTranscriptUpdate) -> Void,
        onComplete: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        guard let client else {
            onError(String(localized: "Corvanib is not connected.", comment: "Error shown in Quill when host IPC is unavailable."))
            return
        }
        if let previous = pendingDictation {
            pendingDictation = nil
            client.send(.quillDictationCancel(requestID: previous.requestID))
            previous.onCancel()
        }
        let requestID = UUID()
        pendingDictation = PendingDictation(
            requestID: requestID,
            noteID: noteID,
            onLiveUpdate: onLiveUpdate,
            onComplete: onComplete,
            onError: onError,
            onCancel: onCancel
        )
        audioLevel = 0
        if !client.send(.quillDictationStart(requestID: requestID, noteID: noteID)) {
            pendingDictation = nil
            onError(String(localized: "Could not reach Corvanib to start dictation.", comment: "Error shown in Quill when sending dictation start over IPC fails."))
        }
    }

    func stopDictation() {
        guard let pending = pendingDictation else { return }
        client?.send(.quillDictationStop(requestID: pending.requestID))
    }

    func cancelDictation() {
        guard let pending = pendingDictation else { return }
        pendingDictation = nil
        audioLevel = 0
        client?.send(.quillDictationCancel(requestID: pending.requestID))
        pending.onCancel()
    }

    // MARK: - Tidy Markdown RPC

    func tidyMarkdown(text: String, scope: WorkspaceTidyScope, title: String?) async throws -> String {
        guard let client, isConnected else {
            throw TidyError(message: String(localized: "Corvanib is not connected.", comment: "Error shown when Markdown tidy cannot reach Corvanib."))
        }
        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingTidies[requestID] = PendingTidy(continuation: continuation)
                if !client.send(.quillTidyMarkdown(requestID: requestID, text: text, scope: scope, title: title)) {
                    pendingTidies.removeValue(forKey: requestID)
                    continuation.resume(throwing: TidyError(message: String(localized: "Could not send Markdown tidy request.", comment: "Error shown when IPC send fails for Markdown tidy.")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let pending = self?.pendingTidies.removeValue(forKey: requestID) {
                    pending.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    // MARK: - Incoming Message Dispatch

    private func handleMessage(_ message: WorkspaceIPCMessage) {
        switch message {
        case .show:
            onShow?()
        case .focus:
            onFocus?()
        case .toggle:
            onToggle?()
        case .close:
            onClose?()
        case .quit:
            onQuit?()
        case .quillPreferences(let prefs):
            dictationShortcutLabel = prefs.dictationShortcutLabel
            tidierIsAvailable = prefs.tidierIsAvailable
            tidierAvailabilityReason = prefs.tidierAvailabilityReason
            onPreferencesUpdated?(prefs)
        case .quillNewNote(let startDictating):
            onNewNote?(startDictating)
        case .quillOpenNote(let id, let filePath):
            onOpenNote?(id, filePath)
        case .quillReloadFromDisk:
            onReloadFromDisk?()
        case .quillHotkeyLabel(let label):
            dictationShortcutLabel = label
        case .quillGlobalDictationHotkey(let pressed):
            onGlobalDictationHotkey?(pressed)
        case .quillDictationState(let phase):
            onDictationPhasePushed?(phase)
        case .quillDictationTranscript(let requestID, let update):
            guard let pending = pendingDictation, pending.requestID == requestID else { return }
            pending.onLiveUpdate(update.liveTranscriptUpdate)
        case .quillDictationCompleted(let requestID, let text):
            guard let pending = pendingDictation, pending.requestID == requestID else { return }
            pendingDictation = nil
            audioLevel = 0
            pending.onComplete(text)
        case .quillDictationError(let requestID, let message):
            guard let pending = pendingDictation, pending.requestID == requestID else { return }
            pendingDictation = nil
            audioLevel = 0
            pending.onError(message)
        case .quillDictationCancelled(let requestID):
            guard let pending = pendingDictation, pending.requestID == requestID else { return }
            pendingDictation = nil
            audioLevel = 0
            pending.onCancel()
        case .quillAudioLevel(let level):
            audioLevel = level
        case .quillTidyMarkdownResult(let requestID, let text, let error):
            guard let pending = pendingTidies.removeValue(forKey: requestID) else { return }
            if let text {
                pending.continuation.resume(returning: text)
            } else {
                pending.continuation.resume(throwing: TidyError(message: error ?? "Markdown tidy failed."))
            }
        case .gitSyncState(let state):
            gitSyncState = state
        case .quillSyncConflicts(let conflicts):
            syncConflicts = conflicts
        default:
            break
        }
    }

    private func failAllPendingTidies(with message: String) {
        let all = pendingTidies
        pendingTidies.removeAll()
        for (_, pending) in all {
            pending.continuation.resume(throwing: TidyError(message: message))
        }
    }
}
