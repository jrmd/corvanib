import AppKit
import CorvanibCore
import Foundation

extension AppController {
    static let dictationLogEnabledKey = "dictationLogEnabled"
    static let dictationLogRetentionKey = "dictationLogRetention"

    static func storedDictationLogEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: dictationLogEnabledKey)
    }

    static func storedDictationLogRetention() -> DictationLogRetention {
        DictationLogRetention(rawValue: UserDefaults.standard.string(forKey: dictationLogRetentionKey) ?? "") ?? .thirtyDays
    }

    /// Appends one completed dictation to the local JSONL log when the user has opted in.
    /// Never writes transcripts or log contents to `DiagnosticLog`.
    func recordDictationLog(for result: DictationResult) {
        guard dictationLogEnabled else { return }
        let trimmedFinal = result.final.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFinal.isEmpty else { return }

        let languageCode: String? =
            result.routingOutcome?.detectedNonEnglishLanguage?.code
            ?? (speechModel.supportsLanguageSelection && speechLanguage != .auto ? speechLanguage.rawValue : nil)
            ?? LanguageRouter.detectLanguage(in: result.raw)?.code

        let entry = DictationLogEntry(
            raw: result.raw,
            afterDictionary: result.afterDictionary,
            final: result.final,
            language: languageCode,
            speechModel: speechModel.rawValue,
            cleanupModel: result.cleanupModelUsed?.rawValue,
            wasCleaned: result.cleanupModelUsed != nil || result.routingOutcome?.isCohereHandled == true
        )
        let store = dictationLogStore
        let targetApp = currentTargetApplicationInfo
        let indexStore: ContextIndexStore? = mcpConfig.enabled ? ensureContextIndexStore() : nil
        Task { [weak self] in
            let (stats, indexStats) = await Task.detached(priority: .utility) { () -> ((entryCount: Int, byteCount: Int64), ContextIndexStats?) in
                try? store.append(entry)
                let logStats = store.stats()
                guard let indexStore else {
                    return (logStats, nil)
                }
                let indexed = IndexedDictation(
                    entry: entry,
                    sourceApp: targetApp.name,
                    sourceBundleID: targetApp.bundleID
                )
                try? indexStore.upsertDictation(indexed)
                return (logStats, indexStore.stats())
            }.value
            self?.applyDictationLogStats(stats)
            if let indexStats {
                self?.applyContextIndexStats(indexStats)
            }
        }
    }

    func pruneDictationLogIfNeeded() {
        let retention = dictationLogRetention
        let store = dictationLogStore
        let syncer: ContextIndexSyncer? = mcpConfig.enabled ? currentContextIndexSyncer() : nil
        Task { [weak self] in
            let (stats, indexStats) = await Task.detached(priority: .utility) { () -> ((entryCount: Int, byteCount: Int64), ContextIndexStats?) in
                try? store.prune(retention: retention)
                let logStats = store.stats()
                guard let syncer else {
                    return (logStats, nil)
                }
                try? syncer.syncDictations(force: false)
                return (logStats, syncer.store.stats())
            }.value
            self?.applyDictationLogStats(stats)
            if let indexStats {
                self?.applyContextIndexStats(indexStats)
            }
        }
    }

    func refreshDictationLogStats() {
        let store = dictationLogStore
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                store.stats()
            }.value
            self?.applyDictationLogStats(stats)
        }
    }

    func clearDictationLog() {
        let store = dictationLogStore
        let syncer: ContextIndexSyncer? = mcpConfig.enabled ? currentContextIndexSyncer() : nil
        Task { [weak self] in
            let (stats, indexStats) = await Task.detached(priority: .utility) { () -> ((entryCount: Int, byteCount: Int64), ContextIndexStats?) in
                try? store.clear()
                let logStats = store.stats()
                guard let syncer else {
                    return (logStats, nil)
                }
                try? syncer.syncDictations(force: false)
                return (logStats, syncer.store.stats())
            }.value
            self?.applyDictationLogStats(stats)
            if let indexStats {
                self?.applyContextIndexStats(indexStats)
            }
        }
    }

    func revealDictationLogInFinder() {
        let fileURL = dictationLogStore.fileURL
        if FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        let parent = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        NSWorkspace.shared.open(parent)
    }

    private func applyDictationLogStats(_ stats: (entryCount: Int, byteCount: Int64)) {
        if dictationLogEntryCount != stats.entryCount {
            dictationLogEntryCount = stats.entryCount
        }
        if dictationLogByteCount != stats.byteCount {
            dictationLogByteCount = stats.byteCount
        }
    }
}
