import AppKit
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

    var isQuillOverlaySuppressed: Bool {
        pendingQuillDictation != nil || isSuppressingOverlayForQuill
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
        QuillWindowPresenter.shared.show(controller: self)
        DispatchQueue.main.async { [weak self] in
            self?.quill.createNewNote(startDictating: true)
        }
    }

    func newVoiceNoteInQuill() {
        openQuillAndStartVoiceNote()
    }

    // MARK: - In-App Live Voice Transcription Bridge

    /// Starts live on-device voice transcription directly into the open Quill note,
    /// bypassing external-app pasting and suppressing the floating overlay.
    func startQuillDictation(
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
            quillTriggerMachine.reset()
            previous.onCancel()
            cancelActiveFlowForVoiceAnnotation()
            enqueueFlow { await self.pipeline.cancel() }
        } else if status != .idle && status != .error {
            onError(AppController.localizedMessage(for: DictationError(.busy, "Dictation is busy.")))
            return
        }

        beginQuillOverlaySuppression()
        let id = UUID()
        pendingQuillDictation = PendingQuillDictation(
            id: id,
            noteID: noteID,
            onLiveUpdate: onLiveUpdate,
            onComplete: onComplete,
            onError: onError,
            onCancel: onCancel
        )
        quillDictationPhase = .recording
        enqueueFlow { await self.beginQuillDictationRecording(id: id) }
    }

    func stopQuillDictation() {
        guard pendingQuillDictation != nil, quillDictationPhase == .recording else { return }
        quillDictationPhase = .transcribing
        quillTriggerMachine.reset()
        enqueueFlow { await self.finishQuillDictation() }
    }

    func cancelQuillDictation() {
        guard let pending = pendingQuillDictation else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quillTriggerMachine.reset()
        isSuppressingOverlayForQuill = true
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
        quillTriggerMachine.reset()
        pending.onCancel()
    }

    func handleQuillLiveTranscriptUpdate(_ update: LiveTranscriptUpdate) {
        guard let pending = pendingQuillDictation, quillDictationPhase == .recording else { return }
        pending.onLiveUpdate(update)
    }

    // MARK: - Global Hotkey Routing while Quill is Key

    /// Consumes Corvanib's global dictation hotkey when Quill is key or actively dictating,
    /// supporting the user's configured Hold, Toggle, or Hybrid dictation mode.
    func handleGlobalDictationForQuill(_ edge: ShortcutTrigger.Edge, at now: TimeInterval) -> Bool {
        if pendingQuillDictation != nil {
            if quillDictationPhase == .transcribing {
                return true
            }
            if quillDictationPhase == .recording {
                // If dictation was started via the in-window Dictate button (not the hotkey),
                // pressing the global hotkey stops and commits cleanly.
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
        let speakingDuration = listeningStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        do {
            let result = try await pipeline.stop()
            guard pendingQuillDictation?.id == pending.id else { return }
            pendingQuillDictation = nil
            quillDictationPhase = .idle
            quillTriggerMachine.reset()
            if status == .idle {
                clearQuillOverlaySuppression()
            }
            clearErrorMessage()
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
        quillTriggerMachine.reset()
        pending.onCancel()
    }

    private func finishQuillDictationWithError(id: UUID, message: String, fromPipelineError: Bool = false) {
        guard let pending = pendingQuillDictation, pending.id == id else { return }
        pendingQuillDictation = nil
        quillDictationPhase = .idle
        quillTriggerMachine.reset()
        if !fromPipelineError || quillDictationErrorConsumed {
            clearQuillOverlaySuppression()
        }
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
