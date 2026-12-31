import AppKit
import Combine
import CorvanibCore
import Foundation

extension AppController {
    struct PendingQuillDictation {
        let id: UUID
        let noteID: UUID
        let onLiveUpdate: @MainActor (LiveTranscriptUpdate) -> Void
        let onComplete: @MainActor (String) -> Void
        let onError: @MainActor (String) -> Void
        let onCancel: @MainActor () -> Void
    }

    @MainActor
    private enum QuillIPCHostState {
        static var installed = false
        static var cancellables = Set<AnyCancellable>()
        static var audioPumpTask: Task<Void, Never>?
        static var activeTidyCount = 0
    }

    var isQuillOverlaySuppressed: Bool {
        pendingQuillDictation != nil || isSuppressingOverlayForQuill
    }

    // MARK: - IPC Host Wiring

    func installQuillIPCIfNeeded() {
        guard !QuillIPCHostState.installed else { return }
        QuillIPCHostState.installed = true

        let manager = DockHelperManager.shared
        manager.startServerIfNeeded()
        manager.setMessageHandler(for: .quill) { [weak self] message in
            self?.handleQuillIPCMessage(message)
        }

        // Keep Quill.app synced whenever Git Sync state or conflicts change.
        gitSync.$config
            .combineLatest(gitSync.$activity, gitSync.$unresolvedConflicts, gitSync.$lastSyncedAt)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.pushQuillGitSyncStateToHelper()
            }
            .store(in: &QuillIPCHostState.cancellables)

        $hotkey
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newHotkey in
                guard DockHelperManager.shared.isConnected(.quill) else { return }
                DockHelperManager.shared.send(.quillHotkeyLabel(ShortcutLabel.name(of: newHotkey)), to: .quill)
            }
            .store(in: &QuillIPCHostState.cancellables)

        $corvidSpecies
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] species in
                guard self != nil, DockHelperManager.shared.isConnected(.quill) else { return }
                self?.pushQuillPreferencesToHelper()
            }
            .store(in: &QuillIPCHostState.cancellables)
    }

    func pushQuillPreferencesToHelper() {
        guard DockHelperManager.shared.isConnected(.quill) else { return }
        let availability = NoteMarkdownTidier.currentAvailability()
        let autoTidy = UserDefaults.standard.bool(forKey: QuillController.autoTidyVoiceDefaultsKey)
        let prefs = QuillPreferencesDTO(
            notesDirectoryPath: quill.store.directory.path,
            isUsingCustomDirectory: quill.store.isUsingCustomDirectory,
            autoTidyVoiceNotes: autoTidy,
            corvidSpecies: corvidSpecies.rawValue,
            dictationShortcutLabel: ShortcutLabel.name(of: hotkey),
            tidierIsAvailable: availability.isAvailable,
            tidierAvailabilityRaw: String(describing: availability),
            tidierAvailabilityReason: availability.userFacingReason
        )
        DockHelperManager.shared.send(.quillPreferences(prefs), to: .quill)
    }

    func pushQuillGitSyncStateToHelper() {
        guard DockHelperManager.shared.isConnected(.quill) else { return }
        let mappedActivity: WorkspaceGitSyncState.Activity
        switch gitSync.activity {
        case .disabled: mappedActivity = .disabled
        case .idle: mappedActivity = .idle
        case .syncing: mappedActivity = .syncing
        case .offline: mappedActivity = .offline
        case .pausedForActivity: mappedActivity = .pausedForActivity
        case .error(let msg): mappedActivity = .error(msg)
        }
        let state = WorkspaceGitSyncState(
            isEnabled: gitSync.config.isEnabled,
            syncNotes: gitSync.config.syncNotes,
            syncMeetings: gitSync.config.syncMeetings,
            activity: mappedActivity,
            isSyncing: gitSync.isSyncing,
            unresolvedConflictCount: gitSync.unresolvedConflicts.count,
            tooltipTitle: gitSync.tooltipTitle,
            tooltipDetail: gitSync.tooltipDetail,
            lastSyncedAt: gitSync.lastSyncedAt
        )
        DockHelperManager.shared.send(.gitSyncState(state), to: .quill)
        DockHelperManager.shared.send(.quillSyncConflicts(gitSync.notesConflicts), to: .quill)
    }

    private func handleQuillIPCMessage(_ message: WorkspaceIPCMessage) {
        switch message {
        case .helperReady:
            pushQuillPreferencesToHelper()
            pushQuillGitSyncStateToHelper()

        case .helperClosing:
            stopQuillAudioLevelPump()
            cancelQuillDictationIfActive()
            quill.clearRemoteActiveNote()

        case .quillDictationStart(let requestID, let noteID):
            startQuillDictation(
                id: requestID,
                noteID: noteID,
                onLiveUpdate: { update in
                    DockHelperManager.shared.send(
                        .quillDictationTranscript(requestID: requestID, update: WorkspaceLiveTranscriptUpdate(update)),
                        to: .quill
                    )
                },
                onComplete: { text in
                    DockHelperManager.shared.send(
                        .quillDictationCompleted(requestID: requestID, text: text),
                        to: .quill
                    )
                },
                onError: { message in
                    DockHelperManager.shared.send(
                        .quillDictationError(requestID: requestID, message: message),
                        to: .quill
                    )
                },
                onCancel: {
                    DockHelperManager.shared.send(
                        .quillDictationCancelled(requestID: requestID),
                        to: .quill
                    )
                }
            )

        case .quillDictationStop:
            stopQuillDictation()

        case .quillDictationCancel:
            cancelQuillDictation()

        case .quillTidyMarkdown(let requestID, let text, let scope, let title):
            handleQuillTidyRequest(requestID: requestID, text: text, scope: scope, title: title)

        case .quillNoteChanged:
            gitSync.noteLocalChange(section: .notes)
            quill.handleRemoteNoteChanged()

        case .quillActiveNoteChanged(let dto):
            quill.applyRemoteActiveNote(dto)

        case .quillAutoTidyChanged(let enabled):
            UserDefaults.standard.set(enabled, forKey: QuillController.autoTidyVoiceDefaultsKey)

        case .quillNotesDirectoryChanged(let path):
            let url = path.map { URL(fileURLWithPath: $0, isDirectory: true) }
            quill.setNotesDirectory(url, pushToHelper: false)
            gitSync.noteLocalChange(section: .notes)
            quill.handleRemoteNoteChanged()

        case .quillPruneConflictsRequest:
            gitSync.pruneDeletedConflicts(persist: true)
            pushQuillGitSyncStateToHelper()

        case .gitSyncNow:
            gitSync.syncNow()

        case .openSettings:
            openSyncSettings()

        case .quillOpenConflict(let id):
            if let conflict = gitSync.notesConflicts.first(where: { $0.id == id }) {
                gitSync.openConflictInQuill(conflict)
            }

        case .quillDismissConflict(let id):
            if let conflict = gitSync.notesConflicts.first(where: { $0.id == id }) {
                gitSync.dismissConflict(conflict)
                pushQuillGitSyncStateToHelper()
            }

        default:
            break
        }
    }

    private func handleQuillTidyRequest(
        requestID: UUID,
        text: String,
        scope: WorkspaceTidyScope,
        title: String?
    ) {
        let entries = dictionary.entries
        QuillIPCHostState.activeTidyCount += 1
        quill.setTidyingMarkdown(true)
        Task { @MainActor [weak self] in
            defer {
                QuillIPCHostState.activeTidyCount = max(0, QuillIPCHostState.activeTidyCount - 1)
                self?.quill.setTidyingMarkdown(QuillIPCHostState.activeTidyCount > 0)
            }
            do {
                let tidied: String
                switch scope {
                case .selection:
                    tidied = try await NoteMarkdownTidier.shared.tidySelection(text, dictionary: entries)
                case .fullNote:
                    tidied = try await NoteMarkdownTidier.shared.tidyNote(text, title: title, dictionary: entries)
                }
                DockHelperManager.shared.send(
                    .quillTidyMarkdownResult(requestID: requestID, text: tidied, error: nil),
                    to: .quill
                )
            } catch {
                DockHelperManager.shared.send(
                    .quillTidyMarkdownResult(requestID: requestID, text: nil, error: error.localizedDescription),
                    to: .quill
                )
            }
        }
    }

    private func startQuillAudioLevelPump() {
        stopQuillAudioLevelPump()
        QuillIPCHostState.audioPumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.pendingQuillDictation != nil, self.quillDictationPhase == .recording else {
                    break
                }
                DockHelperManager.shared.send(.quillAudioLevel(self.audioLevel), to: .quill)
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopQuillAudioLevelPump() {
        QuillIPCHostState.audioPumpTask?.cancel()
        QuillIPCHostState.audioPumpTask = nil
    }

    // MARK: - Window Entry Points

    func openQuill() {
        guard quillEnabled else { return }
        dismissMenuBarWindowIfOpen()
        QuillWindowPresenter.shared.show(controller: self)
    }

    func toggleQuill() {
        guard quillEnabled else { return }
        dismissMenuBarWindowIfOpen()
        QuillWindowPresenter.shared.toggle(controller: self)
    }

    func openQuillAndStartVoiceNote() {
        guard quillEnabled else { return }
        dismissMenuBarWindowIfOpen()
        installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .quillNewNote(startDictating: true))
    }

    func newVoiceNoteInQuill() {
        openQuillAndStartVoiceNote()
    }

    // MARK: - In-App Live Voice Transcription Bridge

    /// Starts live on-device voice transcription directly into the open Quill note in `Quill.app`,
    /// bypassing external-app pasting and suppressing the floating overlay.
    func startQuillDictation(
        id: UUID = UUID(),
        noteID: UUID,
        onLiveUpdate: @escaping @MainActor (LiveTranscriptUpdate) -> Void,
        onComplete: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        if murderMode.isRecording {
            onError(String(localized: "Cannot dictate in Quill while Conspiracy is recording.", comment: "Error shown when starting Quill dictation during a Conspiracy meeting recording."))
            return
        }
        if pendingVoiceAnnotation != nil {
            onError(String(localized: "Finish the active Talon voice annotation before dictating in Quill.", comment: "Error shown when starting Quill dictation while a Talon voice annotation is active."))
            return
        }
        if !modelsReady && modelsSkipped {
            onError(String(localized: "Download the models in Settings › Models to start dictating.", comment: "Error shown when the user skipped the model download and then presses the dictation shortcut."))
            return
        }

        if let previous = pendingQuillDictation {
            pendingQuillDictation = nil
            quillDictationPhase = .idle
            quill.setDictating(false)
            stopQuillAudioLevelPump()
            quillTriggerMachine.reset()
            previous.onCancel()
            cancelActiveFlowForVoiceAnnotation()
            enqueueFlow { await self.pipeline.cancel() }
        } else if status != .idle && status != .error {
            onError(AppController.localizedMessage(for: DictationError(.busy, "Dictation is busy.")))
            return
        }

        beginQuillOverlaySuppression()
        pendingQuillDictation = PendingQuillDictation(
            id: id,
            noteID: noteID,
            onLiveUpdate: onLiveUpdate,
            onComplete: onComplete,
            onError: onError,
            onCancel: onCancel
        )
        quillDictationPhase = .recording
        quill.setDictationPhase(.recording)
        DockHelperManager.shared.send(.quillDictationState(phase: .recording), to: .quill)
        startQuillAudioLevelPump()
        enqueueFlow { await self.beginQuillDictationRecording(id: id) }
    }

    func stopQuillDictation() {
        guard pendingQuillDictation != nil, quillDictationPhase == .recording else { return }
        quillDictationPhase = .transcribing
        quill.setDictationPhase(.transcribing)
        stopQuillAudioLevelPump()
        quillTriggerMachine.reset()
        DockHelperManager.shared.send(.quillDictationState(phase: .transcribing), to: .quill)
        enqueueFlow { await self.finishQuillDictation() }
    }

    func cancelQuillDictation() {
        guard let pending = pendingQuillDictation else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quill.setDictating(false)
        stopQuillAudioLevelPump()
        quillTriggerMachine.reset()
        isSuppressingOverlayForQuill = true
        DockHelperManager.shared.send(.quillDictationState(phase: .idle), to: .quill)
        pending.onCancel()
        cancelActiveFlowForVoiceAnnotation()
        enqueueFlow { await self.pipeline.cancel() }
    }

    func cancelQuillDictationIfActive() {
        guard pendingQuillDictation != nil else { return }
        cancelQuillDictation()
    }

    func cancelPendingQuillDictationIfActive() {
        guard let pending = pendingQuillDictation else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quill.setDictating(false)
        stopQuillAudioLevelPump()
        quillTriggerMachine.reset()
        DockHelperManager.shared.send(.quillDictationState(phase: .idle), to: .quill)
        pending.onCancel()
    }

    func handleQuillLiveTranscriptUpdate(_ update: LiveTranscriptUpdate) {
        guard let pending = pendingQuillDictation, quillDictationPhase == .recording else { return }
        pending.onLiveUpdate(update)
    }

    // MARK: - Global Hotkey Routing while Quill.app is Frontmost

    /// Consumes Corvanib's global dictation hotkey when Quill.app is frontmost or actively dictating,
    /// supporting the user's configured Hold, Toggle, or Hybrid dictation mode.
    func handleGlobalDictationForQuill(_ edge: ShortcutTrigger.Edge, at now: TimeInterval) -> Bool {
        if pendingQuillDictation != nil {
            if quillDictationPhase == .transcribing {
                return true
            }
            if quillDictationPhase == .recording {
                if !quillTriggerMachine.isSessionActive {
                    if edge == .pressed {
                        quill.stopDictation()
                    }
                    return true
                }
                let action = quillTriggerMachine.handle(edge, mode: mode, at: now, canStart: false)
                if action == .stop {
                    quill.stopDictation()
                }
                return true
            }
            return true
        }

        guard QuillWindowPresenter.shared.isKeyWindow else {
            return false
        }
        if rewriteTriggerMachine.isHolding || rewriteTriggerMachine.isLatched {
            return false
        }

        let canStart = (status == .idle || status == .error) && !murderMode.isRecording && pendingVoiceAnnotation == nil
        let action = quillTriggerMachine.handle(edge, mode: mode, at: now, canStart: canStart)
        switch action {
        case .start:
            quill.startDictation()
        case .stop:
            quill.stopDictation()
        case .none:
            break
        }
        return true
    }

    // MARK: - Pipeline Flow Implementation

    private func beginQuillDictationRecording(id: UUID) async {
        guard let pending = pendingQuillDictation, pending.id == id else { return }
        guard !murderMode.isRecording else {
            finishQuillDictationWithError(
                id: id,
                message: String(localized: "Cannot dictate in Quill while Conspiracy is recording.", comment: "Error shown when starting Quill dictation during a Conspiracy meeting recording.")
            )
            return
        }

        if !pipelineLoaded {
            DiagnosticLog.log(.app, "quill dictation begin: models not loaded in this process yet, preparing first")
            let coldReload = modelsOnDisk
            if coldReload { setReloadingForDictation(true) }
            await prepare()
            if coldReload { setReloadingForDictation(false) }
            guard pendingQuillDictation?.id == id else { return }
            guard pipelineLoaded else {
                let message = modelErrorMessage
                    ?? AppController.localizedMessage(for: DictationError(.modelsNotReady, "Prepare models before recording."))
                finishQuillDictationWithError(id: id, message: message)
                return
            }
        }

        guard pendingQuillDictation?.id == id else { return }

        do {
            disableLiveStreamForRewrite()
            try await pipeline.start(liveStreaming: true)
            guard !Task.isCancelled else {
                cancelPendingQuillDictationIfMatching(id: id)
                return
            }
            if pendingQuillDictation?.id != id {
                await pipeline.cancel()
            }
        } catch is CancellationError {
            cancelPendingQuillDictationIfMatching(id: id)
            DiagnosticLog.log(.app, "quill dictation begin cancelled")
        } catch {
            DiagnosticLog.log(.app, "quill dictation begin failed: \(DiagnosticLog.describe(error))")
            finishQuillDictationWithError(id: id, message: AppController.localizedMessage(for: error), fromPipelineError: true)
        }
    }

    func finishQuillDictation() async {
        guard let pending = pendingQuillDictation else { return }
        clearLastError()
        quillDictationPhase = .transcribing
        quill.setDictationPhase(.transcribing)
        stopQuillAudioLevelPump()
        let speakingDuration = listeningStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        do {
            let result = try await pipeline.stop()
            guard pendingQuillDictation?.id == pending.id else { return }
            pendingQuillDictation = nil
            quillDictationPhase = .idle
            quill.setDictating(false)
            quillTriggerMachine.reset()
            if status == .idle {
                clearQuillOverlaySuppression()
            }
            clearErrorMessage()
            DockHelperManager.shared.send(.quillDictationState(phase: .idle), to: .quill)
            let trimmed = result.final.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                DiagnosticLog.log(.app, "quill dictation finish: nothing transcribed")
                pending.onCancel()
                return
            }
            recordDictationStats(text: trimmed, speakingDuration: speakingDuration)
            recordDictationLog(for: result)
            pending.onComplete(trimmed)
        } catch is CancellationError {
            cancelPendingQuillDictationIfMatching(id: pending.id)
            DiagnosticLog.log(.app, "quill dictation finish cancelled")
        } catch {
            DiagnosticLog.log(.app, "quill dictation finish failed: \(DiagnosticLog.describe(error))")
            finishQuillDictationWithError(id: pending.id, message: AppController.localizedMessage(for: error), fromPipelineError: true)
        }
    }

    private func cancelPendingQuillDictationIfMatching(id: UUID) {
        guard let pending = pendingQuillDictation, pending.id == id else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quill.setDictating(false)
        stopQuillAudioLevelPump()
        quillTriggerMachine.reset()
        DockHelperManager.shared.send(.quillDictationState(phase: .idle), to: .quill)
        pending.onCancel()
    }

    private func finishQuillDictationWithError(id: UUID, message: String, fromPipelineError: Bool = false) {
        guard let pending = pendingQuillDictation, pending.id == id else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quill.setDictating(false)
        stopQuillAudioLevelPump()
        quillTriggerMachine.reset()
        if !fromPipelineError || quillDictationErrorConsumed {
            clearQuillOverlaySuppression()
        }
        DockHelperManager.shared.send(.quillDictationState(phase: .idle), to: .quill)
        pending.onError(message)
    }

    func beginQuillOverlaySuppression() {
        isSuppressingOverlayForQuill = true
        quillDictationErrorConsumed = false
    }

    func clearQuillOverlaySuppression() {
        isSuppressingOverlayForQuill = false
        quillDictationErrorConsumed = false
    }
}
