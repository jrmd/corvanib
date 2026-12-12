import AppKit
import CorvanibCore
import Foundation

extension AppController: ScreenshotVoiceBridge {
    struct PendingVoiceAnnotation {
        let id: UUID
        let onComplete: @MainActor (String) -> Void
        let onError: @MainActor (String) -> Void
        let onCancel: @MainActor () -> Void
    }

    enum VoiceAnnotationPhase: Equatable {
        case idle
        case recording
        case transcribing
    }

    var isRecordingVoiceAnnotation: Bool {
        pendingVoiceAnnotation != nil && voiceAnnotationPhase == .recording
    }

    var isTranscribingVoiceAnnotation: Bool {
        pendingVoiceAnnotation != nil && voiceAnnotationPhase == .transcribing
    }

    var voiceAudioLevel: Float {
        isRecordingVoiceAnnotation ? audioLevel : 0
    }

    var dictationShortcutLabel: String {
        ShortcutLabel.name(of: hotkey)
    }

    /// Starts an isolated on-device voice-annotation dictation for the Screenshot Editor,
    /// bypassing live-stream typing and external-app pasting.
    func startVoiceAnnotation(
        onComplete: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        if murderMode.isRecording {
            onError(String(localized: "Cannot record a voice annotation while Conspiracy is recording.", comment: "Error shown when starting a screenshot voice annotation during a Conspiracy meeting recording."))
            return
        }
        if pendingQuillDictation != nil {
            onError(String(localized: "Finish the active Quill dictation before recording a voice annotation.", comment: "Error shown when starting a screenshot voice annotation while Quill dictation is active."))
            return
        }
        if !modelsReady && modelsSkipped {
            onError(String(localized: "Download the models in Settings › Models to start dictating.", comment: "Error shown when the user skipped the model download and then presses the dictation shortcut."))
            return
        }

        // Replace an earlier in-flight voice annotation cleanly instead of rejecting.
        if let previous = pendingVoiceAnnotation {
            pendingVoiceAnnotation = nil
            voiceAnnotationPhase = .idle
            previous.onCancel()
            cancelActiveFlowForVoiceAnnotation()
            enqueueFlow { await self.pipeline.cancel() }
        } else if status != .idle && status != .error {
            onError(AppController.localizedMessage(for: DictationError(.busy, "Dictation is busy.")))
            return
        }

        beginVoiceAnnotationOverlaySuppression()
        let id = UUID()
        pendingVoiceAnnotation = PendingVoiceAnnotation(
            id: id,
            onComplete: onComplete,
            onError: onError,
            onCancel: onCancel
        )
        voiceAnnotationPhase = .recording
        enqueueFlow { await self.beginVoiceAnnotationRecording(id: id) }
    }

    /// Stops an active voice-annotation recording and transcribes it to `onComplete`.
    func stopVoiceAnnotation() {
        guard pendingVoiceAnnotation != nil, voiceAnnotationPhase == .recording else { return }
        voiceAnnotationPhase = .transcribing
        enqueueFlow { await self.finishVoiceAnnotationRecording() }
    }

    /// Abandons an active or pending voice-annotation recording without transcribing.
    func cancelVoiceAnnotation() {
        guard let pending = pendingVoiceAnnotation else { return }
        pendingVoiceAnnotation = nil
        voiceAnnotationPhase = .idle
        // Keep overlay suppression active until `pipeline.state` settles back to `.idle`
        // (or normal dictation begins) so in-flight `.listening`/`.transcribing`/`.error` events never pop the overlay.
        isSuppressingOverlayForVoiceAnnotation = true
        pending.onCancel()
        cancelActiveFlowForVoiceAnnotation()
        enqueueFlow { await self.pipeline.cancel() }
    }

    private func beginVoiceAnnotationRecording(id: UUID) async {
        guard let pending = pendingVoiceAnnotation, pending.id == id else { return }
        guard !murderMode.isRecording else {
            finishVoiceAnnotationWithError(
                id: id,
                message: String(localized: "Cannot record a voice annotation while Conspiracy is recording.", comment: "Error shown when starting a screenshot voice annotation during a Conspiracy meeting recording.")
            )
            return
        }
        guard pendingQuillDictation == nil else {
            finishVoiceAnnotationWithError(
                id: id,
                message: String(localized: "Finish the active Quill dictation before recording a voice annotation.", comment: "Error shown when starting a screenshot voice annotation while Quill dictation is active.")
            )
            return
        }

        if !pipelineLoaded {
            DiagnosticLog.log(.app, "voice annotation begin: models not loaded in this process yet, preparing first")
            let coldReload = modelsOnDisk
            if coldReload { setReloadingForDictation(true) }
            await prepare()
            if coldReload { setReloadingForDictation(false) }
            guard pendingVoiceAnnotation?.id == id else { return }
            guard pipelineLoaded else {
                let message = modelErrorMessage
                    ?? AppController.localizedMessage(for: DictationError(.modelsNotReady, "Prepare models before recording."))
                finishVoiceAnnotationWithError(id: id, message: message)
                return
            }
        }

        guard pendingVoiceAnnotation?.id == id else { return }

        do {
            disableLiveStreamForRewrite()
            try await pipeline.start(liveStreaming: false)
            guard !Task.isCancelled else {
                cancelPendingVoiceAnnotationIfMatching(id: id)
                return
            }
            if pendingVoiceAnnotation?.id != id {
                await pipeline.cancel()
            }
        } catch is CancellationError {
            cancelPendingVoiceAnnotationIfMatching(id: id)
            DiagnosticLog.log(.app, "voice annotation begin cancelled")
        } catch {
            DiagnosticLog.log(.app, "voice annotation begin failed: \(DiagnosticLog.describe(error))")
            finishVoiceAnnotationWithError(id: id, message: AppController.localizedMessage(for: error), fromPipelineError: true)
        }
    }

    func finishVoiceAnnotationRecording() async {
        guard let pending = pendingVoiceAnnotation else { return }
        clearLastError()
        voiceAnnotationPhase = .transcribing
        do {
            let result = try await pipeline.stop()
            guard pendingVoiceAnnotation?.id == pending.id else { return }
            pendingVoiceAnnotation = nil
            voiceAnnotationPhase = .idle
            if status == .idle {
                clearVoiceAnnotationOverlaySuppression()
            }
            clearErrorMessage()
            let trimmed = result.final.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                DiagnosticLog.log(.app, "voice annotation finish: nothing transcribed")
                pending.onCancel()
                return
            }
            recordDictationLog(for: result)
            pending.onComplete(trimmed)
        } catch is CancellationError {
            cancelPendingVoiceAnnotationIfMatching(id: pending.id)
            DiagnosticLog.log(.app, "voice annotation finish cancelled")
        } catch {
            DiagnosticLog.log(.app, "voice annotation finish failed: \(DiagnosticLog.describe(error))")
            finishVoiceAnnotationWithError(id: pending.id, message: AppController.localizedMessage(for: error), fromPipelineError: true)
        }
    }

    func cancelPendingVoiceAnnotationIfActive() {
        guard let pending = pendingVoiceAnnotation else { return }
        pendingVoiceAnnotation = nil
        voiceAnnotationPhase = .idle
        pending.onCancel()
    }

    private func cancelPendingVoiceAnnotationIfMatching(id: UUID) {
        guard let pending = pendingVoiceAnnotation, pending.id == id else { return }
        pendingVoiceAnnotation = nil
        voiceAnnotationPhase = .idle
        pending.onCancel()
    }

    private func finishVoiceAnnotationWithError(id: UUID, message: String, fromPipelineError: Bool = false) {
        guard let pending = pendingVoiceAnnotation, pending.id == id else { return }
        pendingVoiceAnnotation = nil
        voiceAnnotationPhase = .idle
        if !fromPipelineError || voiceAnnotationErrorConsumed {
            clearVoiceAnnotationOverlaySuppression()
        }
        pending.onError(message)
    }
}
