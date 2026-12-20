import AppKit
import CorvanibCore

extension AppController {
    /// True when Apple Foundation Models or an installed custom GGUF model can run Voice Rewrite.
    var hasRewriteModel: Bool {
        _ = storageRevision
        return VoiceRewriteModelResolver.resolve() != nil
    }

    /// Which backend currently powers Voice Rewrite, or `nil` if neither Apple Intelligence nor a custom model is available.
    var rewriteBackend: VoiceRewriteBackend? {
        _ = storageRevision
        return VoiceRewriteModelResolver.resolve()
    }

    func handleRewriteShortcut(_ tracker: ShortcutTracker) {
        guard let edge = rewriteTrigger.update(rewriteHotkey, with: tracker) else { return }
        handleRewriteEdge(edge, at: ProcessInfo.processInfo.systemUptime)
    }

    private func handleRewriteEdge(_ edge: ShortcutTrigger.Edge, at now: TimeInterval) {
        if edge == .pressed && dictationTriggerMachine.isLatched {
            DiagnosticLog.log(.hotkey, "rewrite shortcut pressed while dictation is latched; stopping dictation")
            dictationTriggerMachine.reset()
            syncTriggerState()
            enqueueFlow { await self.finishRecording() }
            return
        }
        if dictationTriggerMachine.isHolding { return }

        let canStart = status == .idle || status == .error
        let previousPhase = rewriteTriggerMachine.phase
        let action = rewriteTriggerMachine.handle(edge, mode: mode, at: now, canStart: canStart)
        syncTriggerState()
        DiagnosticLog.log(.hotkey, "rewrite shortcut \(edge) (\(mode.rawValue) mode, \(previousPhase) -> \(rewriteTriggerMachine.phase), action \(action)) · status \(status)")
        switch action {
        case .start:
            enqueueFlow { await self.beginRewriteRecording() }
        case .stop:
            enqueueFlow { await self.finishRewriteRecording() }
        case .none:
            break
        }
    }

    func toggleRewriteRecording() async {
        switch status {
        case .listening:
            resetTriggerSessions()
            if pendingRewriteSelection != nil { await finishRewriteRecording() }
            else { await finishRecording() }
        case .idle, .error:
            rewriteTriggerMachine.beginExternalSession()
            syncTriggerState()
            await beginRewriteRecording()
        case .preparing, .transcribing, .tidying, .rewriting:
            break
        }
    }

    func beginRewriteRecording() async {
        guard permissionsReady else {
            DiagnosticLog.log(.app, "rewrite begin ignored: permissions missing (mic \(microphoneGranted), input monitoring \(inputMonitoringGranted), accessibility \(accessibilityGranted))")
            resetTriggerSessions()
            showOnboarding = true
            return
        }
        guard status == .idle || status == .error else {
            DiagnosticLog.log(.app, "rewrite begin ignored: busy (\(status))")
            rewriteTriggerMachine.reset()
            syncTriggerState()
            return
        }
        clearVoiceAnnotationOverlaySuppression()
        resetPipelineErrorSuppression()
        clearTransientMessages()
        if !modelsReady && modelsSkipped {
            resetTriggerSessions()
            presentRewriteError(DictationError(.modelsNotReady, String(localized: "Download the models in Settings › Models to start dictating.", comment: "Error shown when the user skipped the model download and then presses the dictation shortcut.")))
            return
        }
        guard await pipeline.canRewrite else {
            DiagnosticLog.log(.app, "rewrite begin rejected: no rewrite backend available (apple: \(VoiceRewriteModelResolver.currentAppleAvailability()))")
            resetTriggerSessions()
            presentRewriteError(VoiceRewriteModelResolver.unavailableError)
            return
        }
        guard let selectedText = await TextContextReader.readSelectedText(),
              !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DiagnosticLog.log(.app, "rewrite begin rejected: no selected text")
            resetTriggerSessions()
            presentRewriteError(DictationError(.noSelectedText, "Select some text first, then use the Voice Rewrite shortcut."))
            return
        }
        guard !Task.isCancelled, rewriteTriggerMachine.isSessionActive else {
            DiagnosticLog.log(.app, "rewrite shortcut released while reading selection")
            return
        }
        pendingRewriteSelection = selectedText
        if !pipelineLoaded {
            DiagnosticLog.log(.app, "rewrite begin: models not loaded in this process yet, preparing first")
            let coldReload = modelsOnDisk
            if coldReload {
                setReloadingForDictation(true)
            }
            await prepare()
            if coldReload {
                setReloadingForDictation(false)
            }
            guard pipelineLoaded, rewriteTriggerMachine.isSessionActive else {
                pendingRewriteSelection = nil
                if !pipelineLoaded { resetTriggerSessions() }
                return
            }
        }
        guard rewriteTriggerMachine.isSessionActive else {
            pendingRewriteSelection = nil
            return
        }
        do {
            disableLiveStreamForRewrite()
            try await pipeline.start(liveStreaming: false)
            guard !Task.isCancelled else { pendingRewriteSelection = nil; resetTriggerSessions(); return }
            if !rewriteTriggerMachine.isSessionActive {
                DiagnosticLog.log(.app, "rewrite shortcut released while the microphone was opening")
                await finishRewriteRecording()
            }
        } catch is CancellationError {
            pendingRewriteSelection = nil
            resetTriggerSessions()
            DiagnosticLog.log(.app, "rewrite begin cancelled")
        } catch {
            pendingRewriteSelection = nil
            resetTriggerSessions()
            DiagnosticLog.log(.app, "rewrite begin failed: \(DiagnosticLog.describe(error))")
            presentRewriteError(error)
        }
    }

    func finishRewriteRecording() async {
        guard let selectedText = pendingRewriteSelection else { return }
        pendingRewriteSelection = nil
        clearLastError()
        do {
            let result = try await pipeline.stopAndRewrite(selectedText: selectedText)
            clearErrorMessage()
            guard !result.final.isEmpty else {
                DiagnosticLog.log(.app, "rewrite finish: nothing to replace")
                return
            }
            recordCompletedResult(result)
            deliver(
                result.final,
                seconds: result.cleanupDuration,
                adjustForContext: false,
                pasteVerb: String(localized: "Rewritten", comment: "Overlay label after selected text was rewritten and pasted in place.")
            )
        } catch is CancellationError {
            DiagnosticLog.log(.app, "rewrite finish cancelled")
        } catch {
            DiagnosticLog.log(.app, "rewrite finish failed: \(DiagnosticLog.describe(error))")
            presentRewriteError(error)
        }
    }
}
