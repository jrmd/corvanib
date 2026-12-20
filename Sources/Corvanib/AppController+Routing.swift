import AppKit
import CorvanibCore
import Foundation

extension AppController {
    static func storedAutoRouteCleanupByLanguage() -> Bool {
        UserDefaults.standard.object(forKey: "autoRouteCleanupByLanguage") as? Bool ?? true
    }

    static func storedUseCustomCleanupFallback() -> Bool {
        UserDefaults.standard.bool(forKey: "useCustomCleanupFallback")
    }

    /// True when a custom GGUF is configured and present on disk, ready to act as a multilingual fallback.
    var canUseCustomCleanupFallback: Bool {
        customCleanup != nil && isCleanupModelInstalled(.custom)
    }

    /// The newest recorded dictation in memory, when history is enabled.
    var lastHistoryEntry: DictationHistoryEntry? { history.entries.first }

    /// The raw transcript of the last dictation, even when history is turned off.
    var lastDictationRaw: String? {
        if let entry = lastHistoryEntry { return entry.rawTranscript }
        if let raw = lastResult?.raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return raw }
        return lastInserted
    }

    /// True when the last dictation was altered by clean-up and reverting to raw would produce different text.
    var lastDictationHasDistinctRaw: Bool {
        if let entry = lastHistoryEntry { return entry.hasDistinctRaw }
        guard let raw = lastResult?.raw, let final = lastInserted else { return false }
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedRaw.isEmpty && trimmedRaw != final.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Which clean-up model produced the last dictation (`nil` when raw, skipped, failed, or handled by Cohere).
    var lastDictationCleanupModel: CleanupModel? {
        if let entry = lastHistoryEntry { return entry.cleanupModel }
        return lastResult?.cleanupModelUsed
    }

    /// Installed alternative clean-up models for the last dictation, ordered with the best one-click option first.
    /// Uses the cached in-memory `modelStorageSnapshot` so menu/popover body renders perform zero disk I/O.
    var lastDictationRecleanAlternatives: [CleanupModel] {
        guard let raw = lastDictationRaw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return cachedInstalledCleanupAlternatives(excluding: lastDictationCleanupModel, preferredPrimary: cleanupModel)
    }

    /// Installed alternative clean-up models for a specific history entry.
    func recleanAlternatives(for entry: DictationHistoryEntry) -> [CleanupModel] {
        cachedInstalledCleanupAlternatives(excluding: entry.cleanupModel, preferredPrimary: cleanupModel)
    }

    private func cachedInstalledCleanupAlternatives(
        excluding usedModel: CleanupModel?,
        preferredPrimary: CleanupModel
    ) -> [CleanupModel] {
        guard modelStorageSnapshot.hasLoaded else {
            let hasCustomModel = customCleanup != nil
            return CleanupModel.installedAlternatives(
                excluding: usedModel,
                preferredPrimary: preferredPrimary,
                hasCustom: { hasCustomModel }
            )
        }
        let installedSet = modelStorageSnapshot.installedCleanup
        let hasCustomModel = customCleanup != nil
        return CleanupModel.installedAlternatives(
            excluding: usedModel,
            preferredPrimary: preferredPrimary,
            isInstalled: { installedSet.contains($0) },
            hasCustom: { hasCustomModel }
        )
    }

    /// True when the last dictation can be reverted to raw or re-cleaned with another installed model.
    var canActOnLastDictation: Bool {
        lastDictationHasDistinctRaw || !lastDictationRecleanAlternatives.isEmpty
    }

    /// Pastes or copies the raw transcript of the last dictation (and updates the newest history entry to raw).
    func useRawLastDictation(fromMenu: Bool = false) {
        guard !isRecleaning, !isDictating,
              let raw = lastDictationRaw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let latest = lastHistoryEntry {
            history.revertToRaw(id: latest.id)
        }
        lastInserted = raw
        lastResult = DictationResult(raw: raw, final: raw)
        cleanupDuration = nil
        cleanupNotice = nil
        languageRoutingNotice = nil
        if fromMenu && outputMode == .paste {
            pasteFromMenu(raw)
        } else {
            if fromMenu { closeMenuBarWindowIfOpen() }
            deliver(raw, seconds: nil)
        }
    }

    /// Triggered by the optional "Paste raw last dictation" global shortcut.
    func pasteRawLastDictation() {
        useRawLastDictation(fromMenu: false)
    }

    /// Reverts a history entry to its raw transcript and copies or pastes it.
    func useRaw(_ entry: DictationHistoryEntry, paste: Bool = false) {
        guard !isRecleaning, !isDictating else { return }
        let raw = entry.rawTranscript
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        history.revertToRaw(id: entry.id)
        if history.entries.first?.id == entry.id {
            lastInserted = raw
            lastResult = DictationResult(raw: raw, final: raw)
            cleanupDuration = nil
            cleanupNotice = nil
            languageRoutingNotice = nil
        }
        if paste { pasteFromMenu(raw) } else { TextInserter.copyOnly(raw) }
    }

    /// Re-cleans the last dictation on demand using an alternative installed model, updating history and delivering the result.
    func recleanLastDictation(using model: CleanupModel, fromMenu: Bool = false) {
        guard !isRecleaning, !isDictating, !isPreparing,
              let raw = lastDictationRaw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if fromMenu { closeMenuBarWindowIfOpen() }
        let targetEntryID = lastHistoryEntry?.id
        isRecleaning = true
        Task { @MainActor in
            defer { isRecleaning = false }
            do {
                let result = try await pipeline.reclean(rawText: raw, using: model)
                errorMessage = nil
                cleanupNotice = result.cleanupFailure
                if result.cleanupFailure != nil {
                    // Never clobber an existing cleaned dictation when an optional re-clean fails.
                    return
                }
                languageRoutingNotice = nil
                cleanupDuration = result.cleanupDuration
                lastInserted = result.final
                lastResult = result
                if let targetEntryID {
                    history.update(
                        id: targetEntryID,
                        text: result.final,
                        cleanupModel: result.cleanupModelUsed,
                        isRaw: result.cleanupModelUsed == nil
                    )
                }
                if fromMenu && outputMode == .paste {
                    pasteFromMenu(result.final, seconds: result.cleanupDuration)
                } else {
                    deliver(result.final, seconds: result.cleanupDuration)
                }
            } catch is CancellationError {
                DiagnosticLog.log(.app, "reclean last dictation cancelled")
            } catch {
                DiagnosticLog.log(.app, "reclean last dictation failed: \(DiagnosticLog.describe(error))")
                errorMessage = AppController.localizedMessage(for: error)
                status = .error
            }
        }
    }

    /// Re-cleans a specific history entry in place using `model`, copying (or pasting) the updated text.
    @discardableResult
    func reclean(_ entry: DictationHistoryEntry, using model: CleanupModel, paste: Bool = false) async -> Bool {
        guard !isRecleaning, !isDictating, !isPreparing else { return false }
        isRecleaning = true
        defer { isRecleaning = false }
        do {
            let result = try await pipeline.reclean(rawText: entry.rawTranscript, using: model)
            errorMessage = nil
            cleanupNotice = result.cleanupFailure
            if result.cleanupFailure != nil {
                // Keep the existing history entry and clipboard intact if optional re-clean failed.
                return false
            }
            let updated = history.update(
                id: entry.id,
                text: result.final,
                cleanupModel: result.cleanupModelUsed,
                isRaw: result.cleanupModelUsed == nil
            )
            if history.entries.first?.id == entry.id {
                lastInserted = result.final
                lastResult = result
                cleanupDuration = result.cleanupDuration
                languageRoutingNotice = nil
            }
            if paste {
                pasteFromMenu(result.final, seconds: result.cleanupDuration)
            } else {
                TextInserter.copyOnly(result.final)
            }
            return updated != nil
        } catch is CancellationError {
            return false
        } catch {
            DiagnosticLog.log(.app, "reclean history entry failed: \(DiagnosticLog.describe(error))")
            errorMessage = AppController.localizedMessage(for: error)
            status = .error
            return false
        }
    }

    /// Clean, non-error message describing how language routing handled a dictation, or `nil` for standard English clean-up.
    static func localizedRoutingNotice(for result: DictationResult) -> String? {
        guard let outcome = result.routingOutcome else { return result.cleanupSkippedReason }
        switch outcome {
        case .usePrimary:
            return nil
        case .skippedNonEnglish(let lang, let model):
            let languageName = localizedLanguageName(lang)
            return String(
                localized: "\(languageName) detected — skipped English-only \(model.shortName) (dictionary applied).",
                comment: "Informational notice when language routing skipped an English-only clean-up model for a non-English dictation."
            )
        case .handledByCohereCleanMode(let lang, let speech):
            let languageName = localizedLanguageName(lang)
            return String(
                localized: "\(languageName) detected — cleaned by \(speech.shortName).",
                comment: "Informational notice when Cohere's built-in clean mode handled a non-English dictation."
            )
        case .routeToCustomFallback(let lang):
            guard result.cleanupFailure == nil else { return nil }
            let languageName = localizedLanguageName(lang)
            return String(
                localized: "\(languageName) detected — cleaned with \(CleanupModel.custom.displayName).",
                comment: "Informational notice when language routing sent a non-English dictation to the user's custom GGUF model."
            )
        }
    }

    static func localizedLanguageName(_ language: DetectedLanguage) -> String {
        if language.code == "und" {
            return String(localized: "Non-English", comment: "Fallback language label when non-Latin text could not be mapped to a specific language.")
        }
        if let localized = Locale.current.localizedString(forLanguageCode: language.code), !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        return language.englishName
    }
}
