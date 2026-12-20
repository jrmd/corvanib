import AppKit
import ApplicationServices
import CorvanibCore

/// Drives live in-field text streaming and in-place revisions for a single dictation session.
///
/// Uses a 3-tier strategy:
/// - **Tier 1 (Verified AX)**: Minimal-span `kAXSelectedTextRangeAttribute` + `kAXSelectedTextAttribute` replacement,
///   verified via readback on the first write.
/// - **Tier 2 (Bounded `CGEvent`)**: Grapheme-safe Backspace + Unicode suffix diffing for editable web/Electron fields
///   where AX writes are unavailable or silently no-op, with strict newline/cap/drift guards.
/// - **Tier 3 (Fallback / Bailout)**: Defers to Corvanib's existing live preview overlay and standard final paste/copy
///   for terminals, secure fields, non-editable focus, Voice Rewrite, Copy mode, or mid-session user interruption.
@MainActor
final class LiveTextStreamSession {
    enum Mode: Equatable {
        case inactive
        case tier1AX(verified: Bool)
        case tier2Keystrokes
        case fallback(reason: String)
        case bailedOut(reason: String)
    }

    enum FinishOutcome: Equatable {
        /// Final text is already cleanly applied in place inside the target input box.
        case appliedInPlace(appName: String?)
        /// Session never wrote to the field; caller should perform standard `TextInserter.insert`.
        case useStandardInsertion
        /// Partial text had already been written before bailout or an unsafe final diff;
        /// caller should copy the complete final text to the clipboard with a clear notice.
        case bailedOutCopyFallback(reason: String)
    }

    /// Short coalescing window for rapid consecutive Tier 2 backspace revisions; first write and pure appends flush immediately (0ms).
    private static let tier2RevisionDebounceInterval: TimeInterval = 0.06
    private static let tailVerificationGraphemeLimit = 12
    /// Maximum backspaces allowed during one-shot Tier 2 final polish at `finish()` (strictly suffix-only, never full select+paste).
    private static let tier2FinalMaxBackspaces = 120
    /// Maximum backspaces allowed for safe AX-confirmed Esc cancel erase in Tier 2.
    private static let maxSafeCancelBackspaces = LiveTextPatcher.defaultMaxBackspaces

    private(set) var mode: Mode = .inactive
    private(set) var targetPID: pid_t?
    private(set) var targetAppName: String?

    private var targetElement: AXUIElement?
    private var anchorStartUTF16: Int?
    private var initialContext: TextContext?
    private var smartSpacingAndCasing = true
    private var renderedText = ""
    /// True once any live write succeeded or may have altered the target field (even if verification mismatched),
    /// ensuring `finish()` never double-pastes on top of an already-mutated field.
    private var mayHaveMutatedField = false
    /// True once a Tier 1 AX non-empty replacement (`patch.length > 0`) has been verified via readback.
    private var tier1VerifiedReplacement = false

    private var pendingDesiredText: String?
    private var debounceTask: Task<Void, Never>?
    private var lastKeystrokePatchUptime: TimeInterval = 0
    private var sessionStartUptime: TimeInterval = 0
    private var loggedFirstUpdate = false
    private var loggedFirstWrite = false
    private var onBailOutHandler: (() -> Void)?

    /// True while the session is actively mutating the focused input box.
    var isActivelyStreaming: Bool {
        switch mode {
        case .tier1AX, .tier2Keystrokes: true
        case .inactive, .fallback, .bailedOut: false
        }
    }

    /// True once at least one character has been (or may have been) written into the target input box.
    var hasWrittenToField: Bool { mayHaveMutatedField || !renderedText.isEmpty }

    /// Probes the focused app/element at recording start and selects Tier 1, Tier 2, or Tier 3 fallback.
    @discardableResult
    func begin(
        enabled: Bool,
        outputMode: OutputMode,
        isVoiceRewrite: Bool,
        isPracticing: Bool,
        smartSpacingAndCasing: Bool,
        hasFocusedOwnTextInput: Bool = false,
        targetApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        onBailOut: (() -> Void)? = nil
    ) -> Mode {
        reset()
        let beginStarted = ProcessInfo.processInfo.systemUptime
        sessionStartUptime = beginStarted
        self.smartSpacingAndCasing = smartSpacingAndCasing
        self.onBailOutHandler = onBailOut

        guard enabled else { return enterFallback("disabled") }
        guard outputMode == .paste else { return enterFallback("copy mode") }
        guard !isVoiceRewrite else { return enterFallback("voice rewrite") }
        guard !isPracticing else { return enterFallback("practice mode") }
        guard AXIsProcessTrusted() else { return enterFallback("accessibility unavailable") }
        guard let app = targetApp else { return enterFallback("no frontmost app") }

        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier && !hasFocusedOwnTextInput {
            return enterFallback("self frontmost without text input")
        }
        if LiveStreamPolicy.isBlockedTerminal(bundleIdentifier: app.bundleIdentifier) {
            return enterFallback("blocked terminal (\(app.bundleIdentifier ?? "unknown"))")
        }

        guard let element = TextContextReader.focusedElement() else {
            return enterFallback("no focused AX element")
        }
        let role = TextContextReader.copyStringAttribute(element, kAXRoleAttribute as CFString)
        let subrole = TextContextReader.copyStringAttribute(element, kAXSubroleAttribute as CFString)
        if subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField" {
            return enterFallback("secure text field")
        }
        let probe = probeEditability(element, role: role, subrole: subrole)
        guard probe.isEditable else {
            return enterFallback("non-editable focused element")
        }

        let initialRange = TextContextReader.selectedRange(of: element)
        if let initialRange, initialRange.length > 0 {
            // Preserve active text selections until the user finishes speaking instead of clobbering them on tentative words.
            return enterFallback("active text selection")
        }

        targetPID = app.processIdentifier
        targetAppName = app.localizedName
        targetElement = element
        anchorStartUTF16 = initialRange?.location
        if smartSpacingAndCasing, let initialRange {
            initialContext = TextContextReader.readContext(for: element, range: initialRange)
        } else {
            initialContext = nil
        }

        let isWebOrDOM = isWebOrDOMElement(element, role: role)
        let textSettable = isWebOrDOM ? false : (probe.selectedTextSettable ?? isAttributeSettable(element, kAXSelectedTextAttribute as CFString))
        let rangeSettable = textSettable ? isAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString) : false
        let canReadBack = (rangeSettable && textSettable && initialRange != nil) ? canReadBackText(from: element) : false
        let probeMs = Int(((ProcessInfo.processInfo.systemUptime - beginStarted) * 1000).rounded())

        if rangeSettable && textSettable && canReadBack {
            mode = .tier1AX(verified: false)
            DiagnosticLog.log(.insert, "live stream begin · tier1AX (pending verify) · app \(targetAppName ?? "unknown") · anchor \(initialRange?.location ?? -1) · probe \(probeMs) ms")
        } else {
            // Tier 2 never relies on AX range-setting; clear anchor so custom/non-AppKit toolkits (Rust/GPUI, Electron)
            // with stale or non-UTF-16 AX offsets do not falsely bail out mid-dictation.
            anchorStartUTF16 = nil
            mode = .tier2Keystrokes
            DiagnosticLog.log(.insert, "live stream begin · tier2Keystrokes\(isWebOrDOM ? " (web/DOM)" : "") · app \(targetAppName ?? "unknown") · probe \(probeMs) ms")
        }
        return mode
    }

    /// Applies an incremental live transcript update to the focused input box.
    func apply(_ update: LiveTranscriptUpdate, dictionary: [DictionaryEntry]) {
        guard isActivelyStreaming else { return }
        let raw = update.fullText
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && renderedText.isEmpty {
            return
        }
        if !loggedFirstUpdate {
            loggedFirstUpdate = true
            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - sessionStartUptime) * 1000).rounded())
            DiagnosticLog.log(.insert, "live stream first update received · +\(elapsedMs) ms · \(raw.count) chars")
        }

        let desired = adjustedText(raw, dictionary: dictionary)
        switch mode {
        case .tier1AX:
            guard desired != renderedText else { return }
            _ = applyTier1Patch(to: desired, isFinal: false)
        case .tier2Keystrokes:
            scheduleTier2Patch(desired: desired)
        case .inactive, .fallback, .bailedOut:
            break
        }
    }

    /// Cancels any queued debounced live patch (e.g. while `pipeline.stop()` finalizes transcription/clean-up)
    /// while keeping `mode`, `renderedText`, and bailout state active until `finish(...)` runs.
    func pausePendingLiveUpdates() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingDesiredText = nil
    }

    /// Immediately detaches live in-field mutations (e.g. on app switch, mouse click, manual keystroke, or caret drift).
    func bailOut(reason: String) {
        guard isActivelyStreaming else { return }
        pausePendingLiveUpdates()
        mode = .bailedOut(reason: reason)
        DiagnosticLog.log(.insert, "live stream bailed out (\(reason)) · rendered \(renderedText.count) chars")
        let handler = onBailOutHandler
        onBailOutHandler = nil
        handler?()
    }

    /// Finalizes the session with the authoritative post-processed transcript (including LLM clean-up / multiline snippets).
    func finish(finalText: String, dictionary: [DictionaryEntry]) -> FinishOutcome {
        debounceTask?.cancel()
        debounceTask = nil
        pendingDesiredText = nil
        onBailOutHandler = nil

        defer { reset() }

        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if !renderedText.isEmpty {
                eraseStreamedTextIfSafe()
            }
            return .useStandardInsertion
        }

        let adjustedFinal = adjustedText(finalText, dictionary: dictionary)

        switch mode {
        case .inactive, .fallback:
            return .useStandardInsertion

        case .bailedOut(let reason):
            return !mayHaveMutatedField ? .useStandardInsertion : .bailedOutCopyFallback(reason: reason)

        case .tier1AX:
            if adjustedFinal == renderedText && !renderedText.isEmpty {
                DiagnosticLog.log(.insert, "live stream finish · tier1AX already up to date (\(renderedText.count) chars)")
                return .appliedInPlace(appName: targetAppName)
            }
            if renderedText.isEmpty {
                if applyTier1Patch(to: adjustedFinal, isFinal: true), case .tier1AX = mode {
                    DiagnosticLog.log(.insert, "live stream finish · tier1AX applied final (\(adjustedFinal.count) chars)")
                    return .appliedInPlace(appName: targetAppName)
                }
                return !mayHaveMutatedField ? .useStandardInsertion : .bailedOutCopyFallback(reason: "AX final update failed")
            }
            if applyTier1Patch(to: adjustedFinal, isFinal: true) {
                if case .tier2Keystrokes = mode {
                    return finishTier2(adjustedFinal: adjustedFinal)
                }
                DiagnosticLog.log(.insert, "live stream finish · tier1AX finalized in place (\(adjustedFinal.count) chars)")
                return .appliedInPlace(appName: targetAppName)
            }
            return .bailedOutCopyFallback(reason: "AX final polish failed")

        case .tier2Keystrokes:
            return finishTier2(adjustedFinal: adjustedFinal)
        }
    }

    /// Finalizes a Tier 2 session using strictly bounded suffix-only Backspace + Unicode typing (or suffix-only paste
    /// when the new suffix contains newlines). Never attempts unverified full-text select+paste, preventing duplicate pastes.
    private func finishTier2(adjustedFinal: String) -> FinishOutcome {
        if adjustedFinal == renderedText && !renderedText.isEmpty {
            DiagnosticLog.log(.insert, "live stream finish · tier2 already up to date (\(renderedText.count) chars)")
            return .appliedInPlace(appName: targetAppName)
        }
        if renderedText.isEmpty {
            return !mayHaveMutatedField ? .useStandardInsertion : .bailedOutCopyFallback(reason: "field may have been mutated")
        }
        guard verifyAnchor(requireAX: false) else {
            return .bailedOutCopyFallback(reason: "focus or caret changed before final polish")
        }

        var patch = LiveTextPatcher.keystrokePatch(
            from: renderedText,
            to: adjustedFinal,
            sanitizeNewlines: false,
            maxBackspaces: Self.tier2FinalMaxBackspaces,
            allowTailContinuation: false,
            maxBacktrackBackspaces: LiveTextPatcher.defaultMaxBacktrackBackspaces
        )
        if patch.exceededSafetyCap {
            // If an earlier locked-prefix revision (e.g. Cohere comma/casing >120 chars back) blocks a full diff,
            // fall back to tail-anchored continuation so the final spoken words and ending punctuation still land cleanly,
            // unless the locked prefix lost substantial content (e.g. an unapplied backtrack).
            let tailPatch = LiveTextPatcher.keystrokePatch(
                from: renderedText,
                to: adjustedFinal,
                sanitizeNewlines: false,
                maxBackspaces: Self.tier2FinalMaxBackspaces,
                allowTailContinuation: true
            )
            if tailPatch.exceededSafetyCap || !LiveTextPatcher.isAcceptableFinalTailDivergence(
                resultingText: tailPatch.sanitizedFullText,
                authoritativeFinal: adjustedFinal
            ) {
                DiagnosticLog.log(.insert, "live stream finish · tier2 final diff exceeded safe cap (rendered \(renderedText.count) -> final \(adjustedFinal.count))")
                return .bailedOutCopyFallback(reason: "final rewrite exceeded safe suffix edit cap")
            }
            DiagnosticLog.log(.insert, "live stream finish · tier2 applied tail-anchored final patch (bs \(tailPatch.backspaceCount), +\(tailPatch.insertedText.count) chars)")
            patch = tailPatch
        }
        if patch.isNoOp {
            return .appliedInPlace(appName: targetAppName)
        }

        let insertedHasNewlines = patch.insertedText.contains(where: \.isNewline)
        if insertedHasNewlines {
            TextInserter.restorePendingNow()
            guard PasteboardSnapshot().canRestore else {
                return .bailedOutCopyFallback(reason: "clipboard cannot be snapshotted for multiline final suffix")
            }
            if patch.backspaceCount > 0 {
                guard TextInserter.postBackspaces(patch.backspaceCount) else {
                    return .bailedOutCopyFallback(reason: "synthetic backspace post failed")
                }
                mayHaveMutatedField = true
                // Brief settle so Electron/Chromium finishes applying backspaces before ⌘V pastes the new suffix.
                usleep(15_000)
            }
            guard TextInserter.insert(patch.insertedText) else {
                return .bailedOutCopyFallback(reason: "multiline final suffix paste failed")
            }
            mayHaveMutatedField = true
            renderedText = patch.sanitizedFullText
            DiagnosticLog.log(.insert, "live stream finish · tier2 suffix paste (bs \(patch.backspaceCount), +\(patch.insertedText.count) chars)")
            return .appliedInPlace(appName: targetAppName)
        }

        if patch.backspaceCount > 0 {
            guard TextInserter.postBackspaces(patch.backspaceCount) else {
                return .bailedOutCopyFallback(reason: "synthetic backspace post failed")
            }
            mayHaveMutatedField = true
        }
        if !patch.insertedText.isEmpty {
            guard TextInserter.typeUnicodeText(patch.insertedText) else {
                return .bailedOutCopyFallback(reason: "keystroke final polish failed")
            }
            mayHaveMutatedField = true
        }
        renderedText = patch.sanitizedFullText
        DiagnosticLog.log(.insert, "live stream finish · tier2 patched final (bs \(patch.backspaceCount), +\(patch.insertedText.count) chars)")
        return .appliedInPlace(appName: targetAppName)
    }

    /// Cancels an active session (e.g. Esc), safely erasing streamed text only when AX confirms zero drift.
    func cancel() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingDesiredText = nil
        onBailOutHandler = nil

        if !renderedText.isEmpty {
            eraseStreamedTextIfSafe()
        }
        reset()
    }

    /// Resets all session state without touching the target application.
    func reset() {
        debounceTask?.cancel()
        debounceTask = nil
        pendingDesiredText = nil
        onBailOutHandler = nil
        mode = .inactive
        targetPID = nil
        targetAppName = nil
        targetElement = nil
        anchorStartUTF16 = nil
        initialContext = nil
        renderedText = ""
        mayHaveMutatedField = false
        tier1VerifiedReplacement = false
        lastKeystrokePatchUptime = 0
        sessionStartUptime = 0
        loggedFirstUpdate = false
        loggedFirstWrite = false
    }

    // MARK: - Tier 1 (Verified AX)

    private func applyTier1Patch(to desired: String, isFinal: Bool) -> Bool {
        guard desired != renderedText else { return true }
        guard verifyAnchor(requireAX: true),
              let element = targetElement,
              let anchor = anchorStartUTF16 else {
            return false
        }

        let patch = LiveTextPatcher.axPatch(from: renderedText, to: desired)
        if patch.isNoOp { return true }

        let writeStarted = ProcessInfo.processInfo.systemUptime
        let targetRangeLocation = anchor + patch.location
        guard setSelectedRange(element, location: targetRangeLocation, length: patch.length) else {
            if renderedText.isEmpty, case .tier1AX(verified: false) = mode {
                downgradeTier1ToTier2(desired: desired, isFinal: isFinal)
                return !isFinal
            }
            bailOut(reason: "AX range selection failed")
            return false
        }

        // Before replacing existing text (`patch.length > 0`), verify the app actually applied our selection range.
        // Some custom/web editors return `.success` on range-set without selecting, which would otherwise append a duplicate copy.
        if patch.length > 0 {
            let appliedRange = TextContextReader.selectedRange(of: element)
            guard appliedRange?.location == targetRangeLocation && appliedRange?.length == patch.length else {
                let endLocation = anchor + (renderedText as NSString).length
                _ = setSelectedRange(element, location: endLocation, length: 0)
                DiagnosticLog.log(.insert, "live stream tier1AX selection did not stick (wanted \(targetRangeLocation)+\(patch.length), got \(appliedRange.map { "\($0.location)+\($0.length)" } ?? "nil")); downgrading to tier2Keystrokes")
                anchorStartUTF16 = nil
                mode = .tier2Keystrokes
                if !isFinal {
                    applyTier2PatchNow(desired: desired)
                }
                return true
            }
        }

        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, patch.replacement as CFTypeRef) == .success else {
            if renderedText.isEmpty, case .tier1AX(verified: false) = mode {
                downgradeTier1ToTier2(desired: desired, isFinal: isFinal)
                return !isFinal
            }
            bailOut(reason: "AX attribute write failed")
            return false
        }
        _ = setSelectedRange(element, location: anchor + patch.resultingUTF16Length, length: 0)

        if case .tier1AX(verified: false) = mode {
            let readback = readRange(element, location: anchor, length: patch.resultingUTF16Length)
            if readback == desired {
                mode = .tier1AX(verified: true)
                renderedText = desired
                mayHaveMutatedField = true
                logFirstWriteIfNeeded(writeStarted: writeStarted, tier: "tier1AX", charCount: desired.count)
                DiagnosticLog.log(.insert, "live stream tier1AX verified (\(desired.count) chars)")
                return true
            }
            if renderedText.isEmpty {
                // Confirm the field did not silently receive a partial/corrupted write before downgrading.
                let rangeAfter = TextContextReader.selectedRange(of: element)
                if rangeAfter?.location == anchor && rangeAfter?.length == 0 {
                    downgradeTier1ToTier2(desired: desired, isFinal: isFinal)
                    return !isFinal
                }
            }
            mayHaveMutatedField = true
            bailOut(reason: "AX write verification mismatch")
            return false
        }

        // Verify the first non-empty AX replacement actually replaced the range rather than appending.
        if patch.length > 0 && !tier1VerifiedReplacement {
            let readback = readRange(element, location: anchor, length: patch.resultingUTF16Length)
            if readback == desired {
                tier1VerifiedReplacement = true
            } else {
                mayHaveMutatedField = true
                bailOut(reason: "AX replacement verification mismatch")
                return false
            }
        }

        renderedText = desired
        mayHaveMutatedField = true
        logFirstWriteIfNeeded(writeStarted: writeStarted, tier: "tier1AX", charCount: desired.count)
        return true
    }

    private func downgradeTier1ToTier2(desired: String, isFinal: Bool) {
        DiagnosticLog.log(.insert, "live stream tier1AX did not apply; downgrading to tier2Keystrokes")
        anchorStartUTF16 = nil
        mode = .tier2Keystrokes
        if !isFinal {
            applyTier2PatchNow(desired: desired)
        }
    }

    // MARK: - Tier 2 (Bounded CGEvent Suffix Diff)

    private func scheduleTier2Patch(desired: String) {
        pendingDesiredText = desired
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastKeystrokePatchUptime
        // First write and pure appends (no backspaces needed) flush immediately with 0ms delay.
        // Only rapid consecutive backspace revisions are coalesced over the short 60ms window.
        let sanitized = LiveTextPatcher.sanitizeForLiveKeystrokes(desired)
        let isPureAppend = renderedText.isEmpty || sanitized.hasPrefix(renderedText)
        if isPureAppend || elapsed >= Self.tier2RevisionDebounceInterval {
            debounceTask?.cancel()
            debounceTask = nil
            flushPendingTier2Patch()
            return
        }

        guard debounceTask == nil else { return }
        let remaining = max(0.015, Self.tier2RevisionDebounceInterval - elapsed)
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            self.flushPendingTier2Patch()
        }
    }

    private func flushPendingTier2Patch() {
        guard case .tier2Keystrokes = mode, let desired = pendingDesiredText else { return }
        pendingDesiredText = nil
        applyTier2PatchNow(desired: desired)
    }

    private func applyTier2PatchNow(desired: String) {
        guard case .tier2Keystrokes = mode else { return }
        guard verifyAnchor(requireAX: false) else { return }

        let patch = LiveTextPatcher.keystrokePatch(
            from: renderedText,
            to: desired,
            sanitizeNewlines: true,
            allowTailContinuation: true,
            maxBacktrackBackspaces: LiveTextPatcher.defaultMaxBacktrackBackspaces
        )
        if patch.exceededSafetyCap {
            // Completely unrelated rewrite with no shared tail anchor; skip without stalling future updates.
            DiagnosticLog.log(.insert, "live stream tier2 skipped unanchored live diff (rendered \(renderedText.count) -> desired \(desired.count))")
            return
        }
        guard !patch.isNoOp else { return }

        let writeStarted = ProcessInfo.processInfo.systemUptime
        guard TextInserter.postBackspaces(patch.backspaceCount) else {
            bailOut(reason: "synthetic backspace post failed")
            return
        }
        if patch.backspaceCount > 0 { mayHaveMutatedField = true }
        guard TextInserter.typeUnicodeText(patch.insertedText) else {
            bailOut(reason: "synthetic keystroke post failed")
            return
        }
        if !patch.insertedText.isEmpty { mayHaveMutatedField = true }
        renderedText = patch.sanitizedFullText
        lastKeystrokePatchUptime = ProcessInfo.processInfo.systemUptime
        logFirstWriteIfNeeded(writeStarted: writeStarted, tier: "tier2Keystrokes", charCount: renderedText.count)
    }

    // MARK: - Safe Esc Cancellation Erase

    private func eraseStreamedTextIfSafe() {
        guard !renderedText.isEmpty,
              let targetPID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
              let element = targetElement else {
            return
        }

        switch mode {
        case .tier1AX(verified: true):
            guard let anchor = anchorStartUTF16 else { return }
            let renderedUTF16 = (renderedText as NSString).length
            guard let range = TextContextReader.selectedRange(of: element),
                  range.length == 0,
                  range.location == anchor + renderedUTF16,
                  readRange(element, location: anchor, length: renderedUTF16) == renderedText else {
                DiagnosticLog.log(.insert, "live stream cancel: skipped tier1AX erase (drift detected)")
                return
            }
            if setSelectedRange(element, location: anchor, length: renderedUTF16),
               AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, "" as CFTypeRef) == .success {
                _ = setSelectedRange(element, location: anchor, length: 0)
                DiagnosticLog.log(.insert, "live stream cancel: erased \(renderedText.count) chars via tier1AX")
            }

        case .tier2Keystrokes:
            // Only delete in Tier 2 when AX readback explicitly confirms the exact trailing text before the caret.
            let renderedUTF16 = (renderedText as NSString).length
            guard let range = TextContextReader.selectedRange(of: element),
                  range.length == 0,
                  range.location >= renderedUTF16,
                  readRange(element, location: range.location - renderedUTF16, length: renderedUTF16) == renderedText else {
                DiagnosticLog.log(.insert, "live stream cancel: skipped tier2 erase (AX could not confirm trailing text)")
                return
            }
            if renderedText.contains(where: \.isNewline) ||
                renderedText.count > Self.maxSafeCancelBackspaces ||
                !renderedText.allSatisfy({ $0.unicodeScalars.count == 1 }) {
                DiagnosticLog.log(.insert, "live stream cancel: skipped tier2 erase (exceeds safe backspace rules)")
                return
            }
            if TextInserter.postBackspaces(renderedText.count) {
                DiagnosticLog.log(.insert, "live stream cancel: erased \(renderedText.count) verified chars via tier2")
            }

        case .inactive, .fallback, .bailedOut, .tier1AX(verified: false):
            break
        }
    }

    // MARK: - Verification & Helpers

    private func enterFallback(_ reason: String) -> Mode {
        mode = .fallback(reason: reason)
        DiagnosticLog.log(.insert, "live stream fallback · \(reason)")
        return mode
    }

    private func adjustedText(_ raw: String, dictionary: [DictionaryEntry]) -> String {
        guard smartSpacingAndCasing, let initialContext else { return raw }
        return TextContextAdjuster.adjust(raw, context: initialContext, dictionary: dictionary)
    }

    private func verifyAnchor(requireAX: Bool) -> Bool {
        guard let targetPID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            bailOut(reason: "frontmost app changed")
            return false
        }
        guard let element = targetElement else {
            bailOut(reason: "target element lost")
            return false
        }
        if let currentFocused = TextContextReader.focusedElement() {
            if TextContextReader.isSecureElement(currentFocused) {
                bailOut(reason: "focus moved to secure field")
                return false
            }
            if requireAX && !CFEqual(currentFocused, element) {
                bailOut(reason: "focused AX element changed")
                return false
            }
        } else if requireAX {
            bailOut(reason: "no focused AX element")
            return false
        }

        if let range = TextContextReader.selectedRange(of: element) {
            if range.length > 0 {
                bailOut(reason: "text selection active")
                return false
            }
            let renderedUTF16 = (renderedText as NSString).length
            if let anchor = anchorStartUTF16, range.location != anchor + renderedUTF16 {
                bailOut(reason: "caret moved (\(range.location) != \(anchor + renderedUTF16))")
                return false
            }
            if requireAX && renderedUTF16 > 0 {
                // Only enforce AX tail readback in Tier 1 (synchronous AX writes). In Tier 2, CGEvent posting is
                // asynchronous (AX caches can lag behind newly posted keys) and apps may auto-substitute smart quotes
                // or emoji; Tier 2 relies on PID, secure-field, active-selection, and HotkeyMonitor user-input guards.
                let tailSample = String(renderedText.suffix(Self.tailVerificationGraphemeLimit))
                let tailUTF16 = (tailSample as NSString).length
                if range.location < tailUTF16 {
                    bailOut(reason: "caret moved before inserted text")
                    return false
                } else if let actualTail = readRange(element, location: range.location - tailUTF16, length: tailUTF16) {
                    if actualTail != tailSample {
                        bailOut(reason: "field text changed externally")
                        return false
                    }
                } else {
                    bailOut(reason: "AX readback unavailable")
                    return false
                }
            }
        } else if requireAX {
            bailOut(reason: "AX selected range unavailable")
            return false
        }

        return true
    }

    private func logFirstWriteIfNeeded(writeStarted: TimeInterval, tier: String, charCount: Int) {
        guard !loggedFirstWrite else { return }
        loggedFirstWrite = true
        let now = ProcessInfo.processInfo.systemUptime
        let sinceBeginMs = Int(((now - sessionStartUptime) * 1000).rounded())
        let writeMs = Int(((now - writeStarted) * 1000).rounded())
        DiagnosticLog.log(.insert, "live stream first text written · \(tier) · +\(sinceBeginMs) ms after begin · write \(writeMs) ms · \(charCount) chars")
    }

    private func probeEditability(_ element: AXUIElement, role: String?, subrole: String?) -> (isEditable: Bool, selectedTextSettable: Bool?) {
        let editableAttr = copyBoolAttribute(element, "AXEditable" as CFString)
        if editableAttr == false { return (false, nil) }
        if copyBoolAttribute(element, kAXEnabledAttribute as CFString) == false { return (false, nil) }

        switch role {
        case "AXTextField", "AXComboBox":
            return (true, nil)
        case "AXTextArea":
            if editableAttr == true || subrole == "AXSearchField" {
                return (true, nil)
            }
            let selectedTextSettable = isAttributeSettable(element, kAXSelectedTextAttribute as CFString)
            if selectedTextSettable { return (true, true) }
            return (isAttributeSettable(element, kAXValueAttribute as CFString), false)
        case "AXWebArea", "AXGroup":
            if editableAttr == true { return (true, nil) }
            let selectedTextSettable = isAttributeSettable(element, kAXSelectedTextAttribute as CFString)
            if selectedTextSettable { return (true, true) }
            return (isAttributeSettable(element, kAXValueAttribute as CFString), false)
        default:
            if editableAttr == true { return (true, nil) }
            let selectedTextSettable = isAttributeSettable(element, kAXSelectedTextAttribute as CFString)
            return (selectedTextSettable, selectedTextSettable)
        }
    }

    /// Identifies Chromium/Electron/WebKit DOM-backed elements (Discord, Slack, Notion, Chrome, VS Code, etc.)
    /// whose AX `kAXSelectedTextRange`/`kAXSelectedText` writes frequently desync or silently fail in JS editors (Slate/ProseMirror).
    /// Routing them straight to Tier 2 (`CGEvent` Backspace + Unicode) avoids unreliable AX replacements.
    private func isWebOrDOMElement(_ element: AXUIElement, role: String?) -> Bool {
        if role == "AXWebArea" || role == "AXGroup" { return true }
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &ref) == .success { return true }
        if AXUIElementCopyAttributeValue(element, "AXDOMIdentifier" as CFString, &ref) == .success { return true }
        return false
    }

    private func isAttributeSettable(_ element: AXUIElement, _ attribute: CFString) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success else { return false }
        return settable.boolValue
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let number = ref as? NSNumber else { return nil }
        return number.boolValue
    }

    private func setSelectedRange(_ element: AXUIElement, location: Int, length: Int) -> Bool {
        guard location >= 0, length >= 0 else { return false }
        var cfRange = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success
    }

    /// Verifies that the element genuinely supports reading text back over AX (either via parameterized range lookup
    /// or a bounded `kAXValueAttribute` string), avoiding `stringForRange(..., length: 0)`'s empty-range short-circuit.
    private func canReadBackText(from element: AXUIElement) -> Bool {
        var namesRef: CFArray?
        if AXUIElementCopyParameterizedAttributeNames(element, &namesRef) == .success,
           let names = namesRef as? [String],
           names.contains(kAXStringForRangeParameterizedAttribute as String) {
            return true
        }
        if let value = TextContextReader.copyStringAttribute(element, kAXValueAttribute as CFString),
           (value as NSString).length <= 2_000_000 {
            return true
        }
        return false
    }

    private func readRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        if let text = TextContextReader.stringForRange(element, location: location, length: length) {
            return text
        }
        guard location >= 0, length >= 0,
              let value = TextContextReader.copyStringAttribute(element, kAXValueAttribute as CFString) else {
            return nil
        }
        let ns = value as NSString
        guard ns.length <= 2_000_000, location <= ns.length, length <= ns.length - location else { return nil }
        return ns.substring(with: NSRange(location: location, length: length))
    }
}
