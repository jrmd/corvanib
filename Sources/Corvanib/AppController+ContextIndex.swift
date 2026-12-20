import AppKit
import CorvanibCore
import Foundation

extension AppController {
    func configureContextIndex() {
        murderMode.onMeetingsChanged = { [weak self] in
            self?.syncMeetingsInBackground()
        }
        murderMode.onActiveMeetingSnapshotChanged = { [weak self] snapshot in
            self?.handleActiveMeetingSnapshotChanged(snapshot)
        }
        quill.onNotesChanged = { [weak self] in
            self?.syncQuillNotesInBackground()
        }
        quill.onActiveNoteChanged = { [weak self] snapshot in
            self?.handleActiveQuillNoteChanged(snapshot)
        }

        guard mcpConfig.enabled else { return }
        if ensureContextIndexStore() != nil {
            syncContextIndexInBackground(force: false)
        }
    }

    func updateMCPConfig(_ newConfig: MCPPrivacyConfig) {
        guard newConfig != mcpConfig else { return }
        let wasEnabled = mcpConfig.enabled
        mcpConfig = newConfig

        let configURL = AppStorage.shared.mcpConfigURL()
        do {
            try newConfig.save(to: configURL)
        } catch {
            DiagnosticLog.log(.settings, "failed to save mcp-config.json: \(DiagnosticLog.describe(error))")
        }

        if newConfig.enabled {
            if !wasEnabled {
                lastActiveMeetingSnapshotAt = nil
                syncContextIndexInBackground(force: false)
                if let activeNote = quill.currentActiveNoteSnapshot {
                    handleActiveQuillNoteChanged(activeNote)
                }
                if let activeMeeting = murderMode.currentActiveMeetingSnapshot {
                    handleActiveMeetingSnapshotChanged(activeMeeting)
                }
            }
        } else {
            lastActiveMeetingSnapshotAt = nil
            contextIndexSyncer = nil
            contextIndexStore = nil
        }
    }

    @discardableResult
    func ensureContextIndexStore() -> ContextIndexStore? {
        if let existing = contextIndexStore {
            return existing
        }
        do {
            let store = try ContextIndexStore(databaseURL: AppStorage.shared.contextIndexURL())
            contextIndexStore = store
            return store
        } catch {
            DiagnosticLog.log(.app, "failed to open context index: \(DiagnosticLog.describe(error))")
            return nil
        }
    }

    func currentContextIndexSyncer() -> ContextIndexSyncer? {
        guard let store = ensureContextIndexStore() else { return nil }
        let dictationURL = dictationLogStore.fileURL
        let meetingsDir = murderMode.store.directory
        let notesDir = quill.store.directory
        let screenshotsDir = screenshotSaveDirectory
        let talonCacheDir = AppStorage.shared.talonCaptureCacheDirectory()

        if let existing = contextIndexSyncer,
           existing.dictationLogURL.standardizedFileURL == dictationURL.standardizedFileURL,
           existing.meetingsDirectory.standardizedFileURL == meetingsDir.standardizedFileURL,
           existing.notesDirectory.standardizedFileURL == notesDir.standardizedFileURL,
           existing.screenshotsDirectory.standardizedFileURL == screenshotsDir.standardizedFileURL,
           existing.talonCacheDirectory?.standardizedFileURL == talonCacheDir.standardizedFileURL {
            return existing
        }

        let syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir,
            talonCacheDirectory: talonCacheDir
        )
        contextIndexSyncer = syncer
        return syncer
    }

    var bundledMCPServerURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/corvanib-mcp")
    }

    var mcpServerArgs: [String] {
        ["--channel", AppStorage.isDevBundle ? "dev" : "release"]
    }

    var isMCPServerBinaryPresent: Bool {
        FileManager.default.isExecutableFile(atPath: bundledMCPServerURL.path)
    }

    func refreshContextIndexStats() {
        guard mcpConfig.enabled, let store = ensureContextIndexStore() else { return }
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func rebuildContextIndex() {
        guard mcpConfig.enabled, let syncer = currentContextIndexSyncer() else { return }
        let store = syncer.store
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try syncer.rebuildAll()
                } catch {
                    DiagnosticLog.log(.app, "context index rebuild failed: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func revealContextIndexInFinder() {
        let dbURL = AppStorage.shared.contextIndexURL()
        if FileManager.default.fileExists(atPath: dbURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([dbURL])
            return
        }
        let parent = dbURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        NSWorkspace.shared.open(parent)
    }

    func syncContextIndexInBackground(force: Bool = false) {
        guard mcpConfig.enabled, let syncer = currentContextIndexSyncer() else { return }
        let store = syncer.store
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try syncer.syncIncremental(force: force)
                } catch {
                    DiagnosticLog.log(.app, "context index sync failed: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func syncDictationsInBackground(force: Bool = false) {
        guard mcpConfig.enabled, let syncer = currentContextIndexSyncer() else { return }
        let store = syncer.store
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try syncer.syncDictations(force: force)
                } catch {
                    DiagnosticLog.log(.app, "context index dictation sync failed: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func syncMeetingsInBackground(force: Bool = false) {
        guard mcpConfig.enabled, let syncer = currentContextIndexSyncer() else { return }
        let store = syncer.store
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try syncer.syncMeetings(force: force)
                } catch {
                    DiagnosticLog.log(.app, "context index meeting sync failed: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func syncQuillNotesInBackground(force: Bool = false) {
        guard mcpConfig.enabled, let syncer = currentContextIndexSyncer() else { return }
        let store = syncer.store
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try syncer.syncQuillNotes(force: force)
                } catch {
                    DiagnosticLog.log(.app, "context index quill sync failed: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func indexTalonCapture(_ screenshot: CapturedScreenshot) {
        guard mcpConfig.enabled, let store = ensureContextIndexStore() else { return }

        let captureID = screenshot.captureID.uuidString
        let capturedAt = screenshot.capturedAt
        let captureMode = screenshot.captureMode.rawValue
        let sourceApp = screenshot.sourceAppName
        let sourceBundleID = screenshot.sourceBundleID
        let windowTitle = screenshot.sourceWindowTitle
        let cgImage = screenshot.image
        let scale = screenshot.displayScale
        let pixelWidth = cgImage.width
        let pixelHeight = cgImage.height
        let cacheDir = AppStorage.shared.talonCaptureCacheDirectory()

        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                let fileManager = FileManager.default
                var cachePath: String?
                if let pngData = ScreenshotRenderer.encodePNG(cgImage, scale: scale) {
                    do {
                        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                        let fileURL = cacheDir.appendingPathComponent("\(captureID).png")
                        try pngData.write(to: fileURL, options: .atomic)
                        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                        cachePath = fileURL.path
                    } catch {
                        DiagnosticLog.log(.app, "failed to cache talon capture PNG: \(DiagnosticLog.describe(error))")
                    }
                }

                let record = TalonCaptureRecord(
                    id: captureID,
                    capturedAt: capturedAt,
                    captureMode: captureMode,
                    sourceApp: sourceApp,
                    sourceBundleID: sourceBundleID,
                    windowTitle: windowTitle,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    scaleFactor: Double(scale),
                    cachePath: cachePath
                )
                do {
                    try store.upsertTalonCapture(record)
                    let prunedPaths = try store.pruneTalonCaptures(keepLast: 50, maxAgeDays: 30)
                    for path in prunedPaths {
                        try? fileManager.removeItem(atPath: path)
                    }
                } catch {
                    DiagnosticLog.log(.app, "failed to index talon capture: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    func updateTalonCaptureExport(
        _ screenshot: CapturedScreenshot,
        savedFileURL: URL?,
        wasCopied: Bool,
        wasSaved: Bool,
        annotationText: String
    ) {
        guard mcpConfig.enabled, let store = ensureContextIndexStore() else { return }
        let captureID = screenshot.captureID.uuidString
        let filePath = savedFileURL?.path
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) { () -> ContextIndexStats in
                do {
                    try store.updateTalonCapture(
                        id: captureID,
                        filePath: filePath,
                        wasCopied: wasCopied,
                        wasSaved: wasSaved,
                        annotationText: annotationText
                    )
                } catch {
                    DiagnosticLog.log(.app, "failed to update talon capture export: \(DiagnosticLog.describe(error))")
                }
                return store.stats()
            }.value
            self?.applyContextIndexStats(stats)
        }
    }

    private func handleActiveMeetingSnapshotChanged(_ snapshot: ActiveMeetingSnapshot?) {
        guard mcpConfig.enabled, let store = ensureContextIndexStore() else { return }

        guard let snapshot else {
            lastActiveMeetingSnapshotAt = nil
            Task.detached(priority: .utility) {
                try? store.setActiveMeeting(nil)
            }
            return
        }

        // `MurderModeController` throttles regular snapshot ticks to ~2s while allowing immediate
        // updates on recording/paused state transitions, so forward every callback here without dropping.
        lastActiveMeetingSnapshotAt = Date()

        Task.detached(priority: .utility) {
            try? store.setActiveMeeting(snapshot)
        }
    }

    private func handleActiveQuillNoteChanged(_ snapshot: ActiveQuillSnapshot?) {
        guard mcpConfig.enabled, let store = ensureContextIndexStore() else { return }
        Task.detached(priority: .utility) {
            try? store.setActiveQuillNote(snapshot)
        }
    }

    func applyContextIndexStats(_ stats: ContextIndexStats) {
        if contextIndexStats != stats {
            contextIndexStats = stats
        }
    }
}
