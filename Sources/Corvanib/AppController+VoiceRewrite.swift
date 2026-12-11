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
        DiagnosticLog.log(.hotkey, "rewrite shortcut \(edge) (\(mode.rawValue) mode) · status \(status)")
        switch (mode, edge) {
        case (.toggle, .pressed):
            enqueueFlow { await self.toggleRewriteRecording() }
        case (.hold, .pressed):
            enqueueFlow { await self.beginRewriteRecording() }
        case (.hold, .released):
            enqueueFlow { await self.finishRewriteRecording() }
        case (.toggle, .released):
            break
        }
    }

    func toggleRewriteRecording() async {
        switch status {
        case .listening:
            if pendingRewriteSelection != nil { await finishRewriteRecording() }
            else { await finishRecording() }
        case .idle, .error:
            await beginRewriteRecording()
        case .preparing, .transcribing, .tidying, .rewriting:
            break
        }
    }

    func beginRewriteRecording() async {
        guard permissionsReady else {
            DiagnosticLog.log(.app, "rewrite begin ignored: permissions missing (mic \(microphoneGranted), input monitoring \(inputMonitoringGranted), accessibility \(accessibilityGranted))")
            showOnboarding = true
            return
        }
        guard status == .idle || status == .error else {
            DiagnosticLog.log(.app, "rewrite begin ignored: busy (\(status))")
            return
        }
        clearTransientMessages()
        if !modelsReady && modelsSkipped {
            presentRewriteError(DictationError(.modelsNotReady, String(localized: "Download the models in Settings › Models to start dictating.", comment: "Error shown when the user skipped the model download and then presses the dictation shortcut.")))
            return
        }
        guard await pipeline.canRewrite else {
            DiagnosticLog.log(.app, "rewrite begin rejected: no rewrite backend available (apple: \(VoiceRewriteModelResolver.currentAppleAvailability()))")
            presentRewriteError(VoiceRewriteModelResolver.unavailableError)
            return
        }
        guard let selectedText = await TextContextReader.readSelectedText(),
              !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DiagnosticLog.log(.app, "rewrite begin rejected: no selected text")
            presentRewriteError(DictationError(.noSelectedText, "Select some text first, then use the Voice Rewrite shortcut."))
            return
        }
        guard !Task.isCancelled, mode == .toggle || rewriteTrigger.isActive else {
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
            guard pipelineLoaded, mode == .toggle || rewriteTrigger.isActive else {
                pendingRewriteSelection = nil
                return
            }
        }
        do {
            try await pipeline.start()
            guard !Task.isCancelled else { pendingRewriteSelection = nil; return }
            if mode == .hold && !rewriteTrigger.isActive {
                DiagnosticLog.log(.app, "rewrite shortcut released while the microphone was opening")
                await finishRewriteRecording()
            }
        } catch is CancellationError {
            pendingRewriteSelection = nil
            DiagnosticLog.log(.app, "rewrite begin cancelled")
        } catch {
            pendingRewriteSelection = nil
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
