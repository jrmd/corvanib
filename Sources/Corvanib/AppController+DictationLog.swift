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
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                try? store.append(entry)
                return store.stats()
            }.value
            self?.applyDictationLogStats(stats)
        }
    }

    func pruneDictationLogIfNeeded() {
        let retention = dictationLogRetention
        let store = dictationLogStore
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                try? store.prune(retention: retention)
                return store.stats()
            }.value
            self?.applyDictationLogStats(stats)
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
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                try? store.clear()
                return store.stats()
            }.value
            self?.applyDictationLogStats(stats)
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
