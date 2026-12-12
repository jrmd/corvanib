import AppKit
import Combine
import CorvanibCore
import Foundation
import Network

/// Coordinates local-first, resource-respectful two-way Git Sync for Quill notes and optional Conspiracy meetings.
@MainActor
final class GitSyncController: ObservableObject {
    enum SyncActivity: Equatable {
        case disabled
        case idle
        case syncing
        case offline
        case pausedForActivity
        case error(String)
    }

    private struct PreviousFolderPaths: Codable, Equatable {
        var hasSavedNotesPath: Bool = false
        var notesPath: String?
        var hasSavedMeetingsPath: Bool = false
        var meetingsPath: String?
    }

    // MARK: - Persistence Keys & Timing Constants

    private static let configDefaultsKey = "corvanib.gitSync.config"
    private static let conflictsDefaultsKey = "corvanib.gitSync.recentConflicts"
    private static let previousFoldersDefaultsKey = "corvanib.gitSync.previousFolders"
    private static let lastSyncedAtDefaultsKey = "corvanib.gitSync.lastSyncedAt"

    private static let onChangeDebounceSeconds: TimeInterval = 30
    private static let onChangeCooldownSeconds: TimeInterval = 120
    private static let onChangeRemotePollSeconds: TimeInterval = 30 * 60
    private static let reconnectSettleSeconds: TimeInterval = 3
    private static let launchCatchUpDelaySeconds: TimeInterval = 2.5
    private static let feedbackGraceSeconds: TimeInterval = 0.6
    private static let backoffStepsSeconds: [TimeInterval] = [60, 5 * 60, 15 * 60, 30 * 60]

    // MARK: - Published State

    @Published var config: GitSyncConfig
    @Published var activity: SyncActivity
    @Published var lastSyncedAt: Date?
    @Published var lastOutcomeSummary: String?
    @Published var unresolvedConflicts: [GitSyncConflictRecord]
    @Published var isTestingConnection: Bool = false
    @Published var connectionTestResult: GitConnectionTestResult?
    @Published var isOnline: Bool = true
    @Published var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var hasSavedKeychainToken: Bool
    @Published private(set) var isApplyingSetup: Bool = false

    // MARK: - Integration Hooks

    /// Returns `true` when automatic background syncs should defer (Conspiracy recording, Quill dictating/tidying, or active dictation).
    var isBusyProvider: () -> Bool = { false }
    /// Returns `true` when even a manual "Sync Now" should pause rather than contend with active audio capture.
    var isActivelyRecordingProvider: () -> Bool = { false }
    /// Flushes any debounced in-memory edits (e.g. Quill's 450ms autosave) to disk before staging/committing.
    var flushPendingLocalSaves: () async -> Void = {}
    /// Refreshes Quill and/or Conspiracy from disk after remote commits or conflict copies land.
    var reloadSections: (Set<GitSyncSection>) async -> Void = { _ in }
    /// Updates Quill's active notes directory (passing `nil` resets to default).
    var applyNotesDirectory: (URL?) -> Void = { _ in }
    /// Updates Conspiracy's active meetings directory (passing `nil` resets to default).
    var applyMeetingsDirectory: (URL?) -> Void = { _ in }
    /// Returns Quill's current notes directory and whether it is a custom path.
    var currentNotesDirectoryProvider: () -> (url: URL, isCustom: Bool) = {
        let store = NoteStore()
        return (store.directory, store.isUsingCustomDirectory)
    }
    /// Returns Conspiracy's current meetings directory and whether it is a custom path.
    var currentMeetingsDirectoryProvider: () -> (url: URL, isCustom: Bool) = {
        let store = MeetingStore()
        return (store.directory, store.isUsingCustomDirectory)
    }
    /// Opens a specific Quill note (by ID or file URL) and brings Quill to front.
    var openNoteInQuillHandler: (_ noteID: UUID?, _ fileURL: URL) -> Void = { _, _ in }
    /// Opens Settings directly to the Sync tab.
    var openSyncSettingsHandler: () -> Void = {}

    // MARK: - Internal State

    private let engine: GitSyncEngine
    private let tokenStore: GitKeychainTokenStore
    private let userDefaults: UserDefaults
    private let fileManager: FileManager

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.corvanib.git-sync-network", qos: .utility)
    private var powerStateObserver: NSObjectProtocol?
    private var hasReceivedInitialNetworkStatus = false

    private var previousFolders: PreviousFolderPaths
    private var isSyncInFlight = false
    private var pendingSyncAfterCurrent = false
    private var pendingSyncIsManual = false
    private var isSuppressingLocalChangeFeedback = false
    private var deferredBusySyncPending = false
    private var consecutiveFailureCount = 0
    private var nextAllowedAutoSyncAt: Date?
    private var lastAutoRemoteSyncAt: Date?

    private var periodicTimerTask: Task<Void, Never>?
    private var onChangeDebounceTask: Task<Void, Never>?
    private var reconnectCatchUpTask: Task<Void, Never>?
    private var backoffRetryTask: Task<Void, Never>?
    private var feedbackGraceTask: Task<Void, Never>?
    private var launchCatchUpTask: Task<Void, Never>?
    private var hasStarted = false

    // MARK: - Init & Teardown

    init(
        engine: GitSyncEngine = GitSyncEngine(),
        tokenStore: GitKeychainTokenStore = .shared,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.engine = engine
        self.tokenStore = tokenStore
        self.userDefaults = userDefaults
        self.fileManager = fileManager

        let loadedConfig = Self.loadConfig(from: userDefaults)
        let loadedConflicts = Self.loadConflicts(from: userDefaults)
        let loadedPreviousFolders = Self.loadPreviousFolders(from: userDefaults)
        let loadedLastSynced: Date? = {
            let interval = userDefaults.double(forKey: Self.lastSyncedAtDefaultsKey)
            return interval > 0 ? Date(timeIntervalSince1970: interval) : nil
        }()

        self.config = loadedConfig
        self.activity = loadedConfig.isEnabled ? .idle : .disabled
        self.lastSyncedAt = loadedLastSynced
        self.unresolvedConflicts = loadedConflicts
        self.previousFolders = loadedPreviousFolders
        self.hasSavedKeychainToken = tokenStore.hasToken()

        pruneDeletedConflicts(persist: true)
        startEnvironmentMonitors()
    }

    deinit {
        pathMonitor.cancel()
        if let powerStateObserver {
            NotificationCenter.default.removeObserver(powerStateObserver)
        }
        periodicTimerTask?.cancel()
        onChangeDebounceTask?.cancel()
        reconnectCatchUpTask?.cancel()
        backoffRetryTask?.cancel()
        feedbackGraceTask?.cancel()
        launchCatchUpTask?.cancel()
    }

    // MARK: - Computed Helpers

    var hasRemote: Bool {
        !config.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isHTTPSRemote: Bool {
        GitProcessRunner.isHTTPURL(config.remoteURL)
    }

    private static let cachedGitAvailability: Bool = GitProcessRunner().isGitAvailable

    var isGitAvailable: Bool {
        Self.cachedGitAvailability
    }

    var abbreviatedRepositoryPath: String {
        (config.repositoryURL.path as NSString).abbreviatingWithTildeInPath
    }

    var isDefaultRepositoryPath: Bool {
        config.repositoryURL.standardizedFileURL == AppStorage.shared.defaultSyncDirectory().standardizedFileURL
    }

    var notesConflicts: [GitSyncConflictRecord] {
        unresolvedConflicts.filter { $0.section == .notes }
    }

    var meetingsConflicts: [GitSyncConflictRecord] {
        unresolvedConflicts.filter { $0.section == .meetings }
    }

    var isSyncing: Bool {
        activity == .syncing || isApplyingSetup
    }

    func conflictCopyURL(for record: GitSyncConflictRecord) -> URL? {
        let relative = record.conflictCopyRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relative.isEmpty else { return nil }
        return config.repositoryURL.appendingPathComponent(relative)
    }

    func relativeLastSyncedText(referenceDate: Date = Date()) -> String? {
        guard let lastSyncedAt else { return nil }
        let elapsed = max(0, referenceDate.timeIntervalSince(lastSyncedAt))
        if elapsed < 45 {
            return String(localized: "just now", comment: "Relative sync timestamp when synced less than a minute ago.")
        }
        let minutes = Int(elapsed / 60)
        if minutes < 60 {
            return String(localized: "\(minutes)m ago", comment: "Compact relative sync timestamp in minutes, e.g. 3m ago.")
        }
        let hours = Int(elapsed / 3600)
        if hours < 24 {
            return String(localized: "\(hours)h ago", comment: "Compact relative sync timestamp in hours, e.g. 2h ago.")
        }
        let days = Int(elapsed / 86_400)
        return String(localized: "\(days)d ago", comment: "Compact relative sync timestamp in days, e.g. 2d ago.")
    }

    var statusHeadline: String {
        switch activity {
        case .disabled:
            return String(localized: "Git Sync is off", comment: "Git Sync status headline when disabled.")
        case .syncing:
            return String(localized: "Syncing…", comment: "Git Sync status headline while a sync is running.")
        case .offline:
            return String(localized: "Offline", comment: "Git Sync status headline when network is unavailable.")
        case .pausedForActivity:
            return String(localized: "Paused during recording", comment: "Git Sync status headline when deferred for recording or dictation.")
        case .error(let message):
            return String(localized: "Sync error: \(message)", comment: "Git Sync status headline when the last sync failed.")
        case .idle:
            if !unresolvedConflicts.isEmpty {
                let count = unresolvedConflicts.count
                return count == 1
                    ? String(localized: "1 sync conflict to review", comment: "Git Sync status headline when one unresolved conflict copy exists.")
                    : String(localized: "\(count) sync conflicts to review", comment: "Git Sync status headline when multiple unresolved conflict copies exist.")
            }
            if let rel = relativeLastSyncedText() {
                return String(localized: "Up to date · \(rel)", comment: "Git Sync status headline when idle and up to date with relative time.")
            }
            return String(localized: "Ready to sync", comment: "Git Sync status headline when enabled before the first sync.")
        }
    }

    var tooltipTitle: String {
        switch activity {
        case .disabled:
            return String(localized: "Git Sync · Off", comment: "Hover tooltip title when Git Sync is disabled.")
        case .syncing:
            return String(localized: "Git Sync · Syncing…", comment: "Hover tooltip title while Git Sync is active.")
        case .offline:
            return String(localized: "Git Sync · Offline", comment: "Hover tooltip title when Git Sync is offline.")
        case .pausedForActivity:
            return String(localized: "Git Sync · Paused", comment: "Hover tooltip title when Git Sync is paused during recording or dictation.")
        case .error:
            return String(localized: "Git Sync · Needs attention", comment: "Hover tooltip title when Git Sync encountered an error.")
        case .idle:
            if !unresolvedConflicts.isEmpty {
                let count = unresolvedConflicts.count
                return count == 1
                    ? String(localized: "Git Sync · 1 conflict copy", comment: "Hover tooltip title when one sync conflict copy awaits review.")
                    : String(localized: "Git Sync · \(count) conflict copies", comment: "Hover tooltip title when multiple sync conflict copies await review.")
            }
            if let rel = relativeLastSyncedText() {
                return String(localized: "Git Sync · Synced \(rel)", comment: "Hover tooltip title showing relative last sync time.")
            }
            return String(localized: "Git Sync · Ready", comment: "Hover tooltip title when Git Sync is enabled and ready.")
        }
    }

    var tooltipDetail: String {
        switch activity {
        case .disabled:
            return String(localized: "Open Sync settings to configure", comment: "Hover tooltip detail when Git Sync is disabled.")
        case .syncing:
            return String(localized: "Syncing with Git repository…", comment: "Hover tooltip detail while Git Sync is running.")
        case .offline:
            return String(localized: "Will sync automatically when back online", comment: "Hover tooltip detail when offline.")
        case .pausedForActivity:
            return String(localized: "Will resume after recording or dictation finishes", comment: "Hover tooltip detail when paused for active recording.")
        case .error(let message):
            return message
        case .idle:
            if !unresolvedConflicts.isEmpty {
                return String(localized: "Click to sync now · review conflict banner", comment: "Hover tooltip detail when conflicts exist.")
            }
            return String(localized: "Click to sync now", comment: "Hover tooltip detail inviting the user to trigger a manual sync.")
        }
    }

    // MARK: - Lifecycle

    /// Starts scheduled syncing once integration hooks have been attached by `AppController`.
    func startIfEnabled() {
        guard !hasStarted else { return }
        hasStarted = true
        pruneDeletedConflicts(persist: true)
        guard config.isEnabled else {
            activity = .disabled
            return
        }
        restartScheduler()
        if config.frequency != .manual {
            launchCatchUpTask?.cancel()
            launchCatchUpTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.launchCatchUpDelaySeconds))
                guard !Task.isCancelled, let self, self.config.isEnabled else { return }
                await self.performSync(manual: false)
            }
        }
    }

    func openSyncSettings() {
        openSyncSettingsHandler()
    }

    // MARK: - Local Change & Activity Signals

    /// Called by Quill or Conspiracy after a user-initiated write lands on disk.
    func noteLocalChange(section: GitSyncSection) {
        guard config.isEnabled else { return }
        guard !isSuppressingLocalChangeFeedback else { return }

        switch section {
        case .notes:
            guard config.syncNotes else { return }
        case .meetings:
            guard config.syncMeetings else { return }
        }

        // Refresh conflict list in case the user deleted a conflict copy.
        pruneDeletedConflicts(persist: true)

        guard config.frequency == .onChange else { return }

        // Debounce 30s of quiet after the last save, AND enforce a 120s minimum cooldown
        // between automatic remote syncs so rapid editing never hammers git/CPU/network.
        let remainingCooldown: TimeInterval
        if hasRemote, let lastAuto = lastAutoRemoteSyncAt {
            remainingCooldown = max(0, Self.onChangeCooldownSeconds - Date().timeIntervalSince(lastAuto))
        } else {
            remainingCooldown = 0
        }
        let waitSeconds = max(Self.onChangeDebounceSeconds, remainingCooldown)

        onChangeDebounceTask?.cancel()
        onChangeDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard !Task.isCancelled, let self else { return }
            guard self.config.isEnabled, self.config.frequency == .onChange else { return }
            await self.performSync(manual: false)
        }
    }

    /// Called by `AppController` whenever Conspiracy recording or Quill dictation/tidying finishes.
    func notifyActivityStateChanged() {
        guard config.isEnabled else { return }
        guard !isBusyProvider() else { return }

        if deferredBusySyncPending {
            deferredBusySyncPending = false
            if activity == .pausedForActivity {
                activity = hasRemote && !isOnline ? .offline : .idle
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.0))
                guard let self, self.config.isEnabled, !self.isBusyProvider() else { return }
                await self.performSync(manual: false)
            }
        } else if activity == .pausedForActivity {
            activity = hasRemote && !isOnline ? .offline : .idle
        }
    }

    // MARK: - Sync Actions

    /// Triggers an immediate manual sync (clears any failure backoff).
    func syncNow() {
        Task { [weak self] in
            await self?.performSync(manual: true)
        }
    }

    func performSync(manual: Bool, ignoreBackoff: Bool = false) async {
        guard config.isEnabled else { return }

        if manual {
            clearBackoff()
            if isActivelyRecordingProvider() {
                activity = .pausedForActivity
                lastOutcomeSummary = String(
                    localized: "Paused while recording or dictating. Try again once finished.",
                    comment: "Status note when manual Git Sync is triggered during active recording or dictation."
                )
                return
            }
        } else {
            if !ignoreBackoff, let nextAllowed = nextAllowedAutoSyncAt, Date() < nextAllowed {
                return
            }
            if isBusyProvider() {
                deferredBusySyncPending = true
                if !isSyncInFlight {
                    activity = .pausedForActivity
                }
                return
            }
            if hasRemote && !isOnline {
                if !isSyncInFlight {
                    activity = .offline
                }
                return
            }
        }

        if isSyncInFlight {
            pendingSyncAfterCurrent = true
            if manual {
                pendingSyncIsManual = true
            }
            return
        }

        if manual && hasRemote && !isOnline {
            activity = .offline
            lastOutcomeSummary = String(
                localized: "Offline — unable to reach remote right now.",
                comment: "Status note when manual Git Sync is clicked while offline."
            )
            return
        }

        isSyncInFlight = true
        deferredBusySyncPending = false
        activity = .syncing
        feedbackGraceTask?.cancel()
        isSuppressingLocalChangeFeedback = true

        let activeConfig = config
        let token = resolvedToken(for: activeConfig)

        await flushPendingLocalSaves()
        guard config.isEnabled else {
            finishDisabledSyncCleanup()
            return
        }

        var shouldKeepGraceSuppression = false
        do {
            let outcome = try await engine.sync(config: activeConfig, token: token)
            guard config.isEnabled else {
                finishDisabledSyncCleanup()
                return
            }

            clearBackoff()
            lastSyncedAt = outcome.timestamp
            userDefaults.set(outcome.timestamp.timeIntervalSince1970, forKey: Self.lastSyncedAtDefaultsKey)

            if !manual && hasRemote {
                lastAutoRemoteSyncAt = outcome.timestamp
            }

            var sectionsToReload = outcome.changedSections
            switch outcome.status {
            case .upToDate:
                lastOutcomeSummary = String(localized: "Up to date", comment: "Git Sync outcome summary when no changes were pulled or pushed.")
            case .synced(let pulled, let pushed):
                lastOutcomeSummary = formatSyncedSummary(pulled: pulled, pushed: pushed, hasRemote: hasRemote)
            case .resolvedConflicts(let newConflicts):
                mergeNewConflicts(newConflicts)
                for record in newConflicts {
                    sectionsToReload.insert(record.section)
                }
                lastOutcomeSummary = formatResolvedConflictsSummary(
                    newConflicts,
                    strategy: activeConfig.conflictStrategy
                )
            }

            pruneDeletedConflicts(persist: true)
            activity = .idle

            if !sectionsToReload.isEmpty {
                await reloadSections(sectionsToReload)
                guard config.isEnabled else {
                    finishDisabledSyncCleanup()
                    return
                }
                shouldKeepGraceSuppression = true
            }
        } catch {
            guard config.isEnabled else {
                finishDisabledSyncCleanup()
                return
            }

            consecutiveFailureCount += 1
            if case GitSyncError.networkUnavailable = error, !isOnline {
                activity = .offline
                lastOutcomeSummary = String(
                    localized: "Offline — will retry when back online.",
                    comment: "Git Sync status note when a sync fails due to being offline."
                )
            } else {
                let description = error.localizedDescription
                activity = .error(description)
                lastOutcomeSummary = description
            }
            DiagnosticLog.log(.app, "git sync failed (attempt \(consecutiveFailureCount)): \(DiagnosticLog.describe(error))")
            if !manual {
                scheduleBackoffRetry()
            }
        }

        isSyncInFlight = false
        if shouldKeepGraceSuppression {
            feedbackGraceTask?.cancel()
            feedbackGraceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.feedbackGraceSeconds))
                guard !Task.isCancelled, let self else { return }
                self.isSuppressingLocalChangeFeedback = false
            }
        } else {
            isSuppressingLocalChangeFeedback = false
        }

        if pendingSyncAfterCurrent {
            let nextIsManual = pendingSyncIsManual
            pendingSyncAfterCurrent = false
            pendingSyncIsManual = false
            if config.isEnabled {
                Task { [weak self] in
                    await self?.performSync(manual: nextIsManual)
                }
            }
        }
    }

    // MARK: - Setup, Enable / Disable & Configuration

    /// Prepares the Git repository (clone/init + optional non-destructive migration), redirects Quill
    /// (and optionally Conspiracy) into the sync repo, enables scheduling, and runs an initial sync.
    @discardableResult
    func enableAndPrepareSync(draftConfig: GitSyncConfig? = nil, migrateExisting: Bool = true) async -> Bool {
        guard !isApplyingSetup else { return false }
        isApplyingSetup = true
        defer { isApplyingSetup = false }

        var target = draftConfig ?? config
        target.remoteURL = target.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        target.branch = target.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.branch.isEmpty { target.branch = "main" }
        target.syncNotes = true
        target.isEnabled = true

        await flushPendingLocalSaves()

        let currentNotes = currentNotesDirectoryProvider()
        let currentMeetings = currentMeetingsDirectoryProvider()
        let repoRootStd = target.repositoryURL.standardizedFileURL.path

        // Capture the user's pre-sync directories once so disabling Git Sync restores them cleanly.
        if !previousFolders.hasSavedNotesPath && !currentNotes.url.standardizedFileURL.path.hasPrefix(repoRootStd) {
            previousFolders.hasSavedNotesPath = true
            previousFolders.notesPath = currentNotes.isCustom ? currentNotes.url.path : nil
        }
        if target.syncMeetings && !previousFolders.hasSavedMeetingsPath && !currentMeetings.url.standardizedFileURL.path.hasPrefix(repoRootStd) {
            previousFolders.hasSavedMeetingsPath = true
            previousFolders.meetingsPath = currentMeetings.isCustom ? currentMeetings.url.path : nil
        }
        persistPreviousFolders()

        let migrateNotesFrom: URL? = {
            guard migrateExisting else { return nil }
            let targetStd = target.notesDirectoryURL.standardizedFileURL
            return currentNotes.url.standardizedFileURL == targetStd ? nil : currentNotes.url
        }()

        let migrateMeetingsFrom: URL? = {
            guard migrateExisting && target.syncMeetings else { return nil }
            let targetStd = target.meetingsDirectoryURL.standardizedFileURL
            return currentMeetings.url.standardizedFileURL == targetStd ? nil : currentMeetings.url
        }()

        let token = resolvedToken(for: target)

        do {
            try await engine.prepareRepository(
                config: target,
                existingNotesDir: migrateNotesFrom,
                existingMeetingsDir: migrateMeetingsFrom,
                token: token
            )

            config = target
            persistConfig()
            clearBackoff()

            applyNotesDirectory(target.notesDirectoryURL)
            if target.syncMeetings {
                applyMeetingsDirectory(target.meetingsDirectoryURL)
            }

            pruneDeletedConflicts(persist: true)
            activity = hasRemote && !isOnline ? .offline : .idle
            restartScheduler()

            var sections: Set<GitSyncSection> = [.notes]
            if target.syncMeetings { sections.insert(.meetings) }
            await reloadSections(sections)

            await performSync(manual: true)
            return true
        } catch {
            let description = error.localizedDescription
            activity = .error(description)
            lastOutcomeSummary = description
            DiagnosticLog.log(.app, "git sync setup failed: \(DiagnosticLog.describe(error))")
            return false
        }
    }

    /// Toggles syncing of Conspiracy meetings cleanly, migrating when enabled and restoring the previous folder when disabled.
    func setSyncMeetings(_ enabled: Bool) async {
        guard config.syncMeetings != enabled else { return }

        if !config.isEnabled {
            config.syncMeetings = enabled
            persistConfig()
            return
        }

        guard !isApplyingSetup else { return }
        isApplyingSetup = true
        defer { isApplyingSetup = false }

        var updated = config
        updated.syncMeetings = enabled
        let token = resolvedToken(for: updated)

        if enabled {
            let currentMeetings = currentMeetingsDirectoryProvider()
            let repoRootStd = updated.repositoryURL.standardizedFileURL.path
            if !previousFolders.hasSavedMeetingsPath && !currentMeetings.url.standardizedFileURL.path.hasPrefix(repoRootStd) {
                previousFolders.hasSavedMeetingsPath = true
                previousFolders.meetingsPath = currentMeetings.isCustom ? currentMeetings.url.path : nil
                persistPreviousFolders()
            }

            let migrateFrom: URL? = currentMeetings.url.standardizedFileURL == updated.meetingsDirectoryURL.standardizedFileURL
                ? nil
                : currentMeetings.url

            do {
                try await engine.prepareRepository(
                    config: updated,
                    existingNotesDir: nil,
                    existingMeetingsDir: migrateFrom,
                    token: token
                )
                config = updated
                persistConfig()
                applyMeetingsDirectory(updated.meetingsDirectoryURL)
                await reloadSections([.meetings])
                await performSync(manual: true)
            } catch {
                let description = error.localizedDescription
                activity = .error(description)
                lastOutcomeSummary = description
            }
        } else {
            let restoredMeetingsURL: URL? = previousFolders.hasSavedMeetingsPath
                ? previousFolders.meetingsPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                : nil

            config = updated
            persistConfig()
            applyMeetingsDirectory(restoredMeetingsURL)

            previousFolders.hasSavedMeetingsPath = false
            previousFolders.meetingsPath = nil
            persistPreviousFolders()

            do {
                try await engine.prepareRepository(
                    config: updated,
                    existingNotesDir: nil,
                    existingMeetingsDir: nil,
                    token: token
                )
            } catch {
                DiagnosticLog.log(.app, "git sync .gitignore update after disabling meetings failed: \(DiagnosticLog.describe(error))")
            }

            unresolvedConflicts.removeAll { $0.section == .meetings }
            persistConflicts()
            await reloadSections([.meetings])
        }
    }

    /// Disables Git Sync, stops all timers, and optionally restores the user's pre-sync Notes & Meetings folders.
    func disableSync(restorePreviousFolders: Bool = true) {
        periodicTimerTask?.cancel()
        periodicTimerTask = nil
        onChangeDebounceTask?.cancel()
        onChangeDebounceTask = nil
        reconnectCatchUpTask?.cancel()
        reconnectCatchUpTask = nil
        backoffRetryTask?.cancel()
        backoffRetryTask = nil
        launchCatchUpTask?.cancel()
        launchCatchUpTask = nil

        pendingSyncAfterCurrent = false
        pendingSyncIsManual = false
        deferredBusySyncPending = false
        clearBackoff()

        let wasSyncingMeetings = config.syncMeetings
        config.isEnabled = false
        persistConfig()
        activity = .disabled

        if restorePreviousFolders {
            if previousFolders.hasSavedNotesPath {
                let restoredNotesURL = previousFolders.notesPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                applyNotesDirectory(restoredNotesURL)
            }
            if wasSyncingMeetings && previousFolders.hasSavedMeetingsPath {
                let restoredMeetingsURL = previousFolders.meetingsPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                applyMeetingsDirectory(restoredMeetingsURL)
            }
            previousFolders = PreviousFolderPaths()
            persistPreviousFolders()
        }
    }

    func updateFrequency(_ frequency: GitSyncFrequency) {
        guard config.frequency != frequency else { return }
        config.frequency = frequency
        persistConfig()
        clearBackoff()
        if config.isEnabled {
            restartScheduler()
        }
    }

    func updateConflictStrategy(_ strategy: GitConflictStrategy) {
        guard config.conflictStrategy != strategy else { return }
        config.conflictStrategy = strategy
        persistConfig()
    }

    // MARK: - Connection Testing & Keychain Token

    func testConnection(remoteURL: String? = nil) async {
        guard !isTestingConnection else { return }
        let targetURL = (remoteURL ?? config.remoteURL).trimmingCharacters(in: .whitespacesAndNewlines)
        isTestingConnection = true
        defer { isTestingConnection = false }

        let token: String? = GitProcessRunner.isHTTPURL(targetURL) ? tokenStore.loadToken() : nil
        let result = await engine.testConnection(remoteURL: targetURL, token: token)
        connectionTestResult = result
    }

    func saveKeychainToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try tokenStore.saveToken(trimmed)
        hasSavedKeychainToken = tokenStore.hasToken()
        config.useKeychainToken = hasSavedKeychainToken
        persistConfig()
        connectionTestResult = nil
    }

    func clearKeychainToken() {
        tokenStore.deleteToken()
        hasSavedKeychainToken = tokenStore.hasToken()
        config.useKeychainToken = false
        persistConfig()
        connectionTestResult = nil
    }

    // MARK: - Repository Folder Utilities

    func chooseRepositoryFolder(currentPath: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Git Sync Folder", comment: "Open panel title when choosing the local Git Sync repository folder.")
        panel.prompt = String(localized: "Choose", comment: "Confirm button in the folder picker for Git Sync.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let currentPath, !currentPath.isEmpty {
            let expanded = (currentPath as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            panel.directoryURL = config.repositoryURL
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.standardizedFileURL.path
    }

    func revealRepositoryInFinder() {
        let url = config.repositoryURL
        if fileManager.fileExists(atPath: url.path) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
        } else {
            let parent = url.deletingLastPathComponent()
            if fileManager.fileExists(atPath: parent.path) {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: parent.path)
            }
        }
    }

    // MARK: - Conflict Management

    func dismissConflict(_ record: GitSyncConflictRecord) {
        unresolvedConflicts.removeAll { $0.id == record.id }
        persistConflicts()
    }

    func openConflictInQuill(_ record: GitSyncConflictRecord) {
        guard let url = conflictCopyURL(for: record),
              fileManager.fileExists(atPath: url.path) else {
            pruneDeletedConflicts(persist: true)
            return
        }
        switch record.section {
        case .notes:
            openNoteInQuillHandler(record.conflictCopyNoteID, url)
        case .meetings:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func pruneDeletedConflicts(persist: Bool = false) {
        let filtered = unresolvedConflicts.filter { record in
            guard let url = conflictCopyURL(for: record) else { return false }
            return fileManager.fileExists(atPath: url.path)
        }
        if filtered != unresolvedConflicts {
            unresolvedConflicts = filtered
            if persist {
                persistConflicts()
            }
        }
    }

    // MARK: - Scheduling & Environment Monitors

    private func startEnvironmentMonitors() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkStatusChange(online)
            }
        }
        pathMonitor.start(queue: monitorQueue)

        powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePowerStateChange()
            }
        }
    }

    private func handleNetworkStatusChange(_ online: Bool) {
        let previousOnline = isOnline
        isOnline = online

        if !hasReceivedInitialNetworkStatus {
            hasReceivedInitialNetworkStatus = true
            if !online && config.isEnabled && hasRemote && !isSyncInFlight {
                activity = .offline
            }
            return
        }

        guard previousOnline != online else { return }

        if !online {
            reconnectCatchUpTask?.cancel()
            reconnectCatchUpTask = nil
            if config.isEnabled && hasRemote && !isSyncInFlight {
                activity = .offline
            }
            return
        }

        // Transitioned offline -> online: schedule one coalesced catch-up sync after a 3s settle delay.
        if config.isEnabled && activity == .offline {
            activity = .idle
        }
        guard config.isEnabled && config.frequency != .manual && hasRemote else { return }

        reconnectCatchUpTask?.cancel()
        reconnectCatchUpTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.reconnectSettleSeconds))
            guard !Task.isCancelled, let self else { return }
            guard self.config.isEnabled && self.isOnline && self.config.frequency != .manual else { return }
            await self.performSync(manual: false)
        }
    }

    private func handlePowerStateChange() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard lowPower != isLowPowerMode else { return }
        isLowPowerMode = lowPower
        if config.isEnabled {
            restartScheduler()
        }
    }

    private func restartScheduler() {
        periodicTimerTask?.cancel()
        periodicTimerTask = nil
        onChangeDebounceTask?.cancel()
        onChangeDebounceTask = nil

        guard config.isEnabled else {
            if !isSyncInFlight {
                activity = .disabled
            }
            return
        }

        if activity == .disabled {
            activity = hasRemote && !isOnline ? .offline : .idle
        }

        let baseInterval: TimeInterval?
        switch config.frequency {
        case .manual:
            baseInterval = nil
        case .onChange:
            // Gentle 30-minute remote poll so edits from another Mac still arrive while idle here.
            baseInterval = Self.onChangeRemotePollSeconds
        case .every5Minutes, .every15Minutes, .every30Minutes, .hourly:
            baseInterval = config.frequency.intervalSeconds
        }

        guard let baseInterval else { return }
        let effectiveInterval = isLowPowerMode ? baseInterval * 2 : baseInterval

        periodicTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(effectiveInterval))
                guard !Task.isCancelled, let self else { break }
                guard self.config.isEnabled else { break }
                await self.performSync(manual: false)
            }
        }
    }

    private func scheduleBackoffRetry() {
        backoffRetryTask?.cancel()
        backoffRetryTask = nil
        guard config.isEnabled, config.frequency != .manual, consecutiveFailureCount > 0 else { return }

        let index = min(consecutiveFailureCount - 1, Self.backoffStepsSeconds.count - 1)
        let baseDelay = Self.backoffStepsSeconds[index]
        let delay = isLowPowerMode ? baseDelay * 2 : baseDelay
        nextAllowedAutoSyncAt = Date().addingTimeInterval(delay)

        backoffRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            guard self.config.isEnabled && self.config.frequency != .manual else { return }
            await self.performSync(manual: false, ignoreBackoff: true)
        }
    }

    private func clearBackoff() {
        consecutiveFailureCount = 0
        nextAllowedAutoSyncAt = nil
        backoffRetryTask?.cancel()
        backoffRetryTask = nil
    }

    // MARK: - Helpers & Persistence

    private func resolvedToken(for targetConfig: GitSyncConfig) -> String? {
        guard GitProcessRunner.isHTTPURL(targetConfig.remoteURL) else { return nil }
        guard targetConfig.useKeychainToken || hasSavedKeychainToken else { return nil }
        return tokenStore.loadToken()
    }

    private func finishDisabledSyncCleanup() {
        isSyncInFlight = false
        isSuppressingLocalChangeFeedback = false
        pendingSyncAfterCurrent = false
        pendingSyncIsManual = false
        deferredBusySyncPending = false
        feedbackGraceTask?.cancel()
        feedbackGraceTask = nil
        activity = .disabled
    }

    private func mergeNewConflicts(_ incoming: [GitSyncConflictRecord]) {
        let recordsWithCopies = incoming.filter {
            !$0.conflictCopyRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !recordsWithCopies.isEmpty else { return }
        var updated = unresolvedConflicts
        for record in recordsWithCopies {
            if let existingIndex = updated.firstIndex(where: { $0.conflictCopyRelativePath == record.conflictCopyRelativePath }) {
                updated[existingIndex] = record
            } else {
                updated.insert(record, at: 0)
            }
        }
        unresolvedConflicts = updated
        persistConflicts()
    }

    private func formatResolvedConflictsSummary(
        _ records: [GitSyncConflictRecord],
        strategy: GitConflictStrategy
    ) -> String {
        let copyCount = records.filter {
            !$0.conflictCopyRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        if copyCount > 0 {
            return copyCount == 1
                ? String(localized: "Resolved 1 conflict (conflict copy saved)", comment: "Git Sync outcome summary when one conflict copy was saved for review.")
                : String(localized: "Resolved \(copyCount) conflicts (conflict copies saved)", comment: "Git Sync outcome summary when multiple conflict copies were saved for review.")
        }

        let total = max(1, records.count)
        switch strategy {
        case .preferLocal:
            return total == 1
                ? String(localized: "Resolved 1 conflict (local kept)", comment: "Git Sync outcome summary when one conflict was resolved by keeping the local version.")
                : String(localized: "Resolved \(total) conflicts (local kept)", comment: "Git Sync outcome summary when multiple conflicts were resolved by keeping local versions.")
        case .preferRemote:
            return total == 1
                ? String(localized: "Resolved 1 conflict (remote kept)", comment: "Git Sync outcome summary when one conflict was resolved by keeping the remote version.")
                : String(localized: "Resolved \(total) conflicts (remote kept)", comment: "Git Sync outcome summary when multiple conflicts were resolved by keeping remote versions.")
        case .keepBoth:
            return total == 1
                ? String(localized: "Resolved 1 conflict (kept modified file)", comment: "Git Sync outcome summary when one modify/delete conflict was resolved by keeping the surviving file.")
                : String(localized: "Resolved \(total) conflicts (kept modified files)", comment: "Git Sync outcome summary when multiple modify/delete conflicts were resolved by keeping surviving files.")
        }
    }

    private func formatSyncedSummary(pulled: Int, pushed: Int, hasRemote: Bool) -> String {
        if !hasRemote {
            return String(localized: "Saved local snapshot", comment: "Git Sync outcome summary when committing locally without a remote.")
        }
        if pulled > 0 && pushed > 0 {
            return String(localized: "Pulled \(pulled), pushed \(pushed)", comment: "Git Sync outcome summary when commits were both pulled and pushed.")
        }
        if pulled > 0 {
            return pulled == 1
                ? String(localized: "Pulled 1 update", comment: "Git Sync outcome summary when one remote commit was pulled.")
                : String(localized: "Pulled \(pulled) updates", comment: "Git Sync outcome summary when multiple remote commits were pulled.")
        }
        if pushed > 0 {
            return pushed == 1
                ? String(localized: "Pushed 1 update", comment: "Git Sync outcome summary when one local commit was pushed.")
                : String(localized: "Pushed \(pushed) updates", comment: "Git Sync outcome summary when multiple local commits were pushed.")
        }
        return String(localized: "Up to date", comment: "Git Sync outcome summary when no changes were pulled or pushed.")
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            userDefaults.set(data, forKey: Self.configDefaultsKey)
        }
    }

    private func persistConflicts() {
        if let data = try? JSONEncoder().encode(unresolvedConflicts) {
            userDefaults.set(data, forKey: Self.conflictsDefaultsKey)
        }
    }

    private func persistPreviousFolders() {
        if let data = try? JSONEncoder().encode(previousFolders) {
            userDefaults.set(data, forKey: Self.previousFoldersDefaultsKey)
        }
    }

    private static func loadConfig(from defaults: UserDefaults) -> GitSyncConfig {
        guard let data = defaults.data(forKey: configDefaultsKey),
              let decoded = try? JSONDecoder().decode(GitSyncConfig.self, from: data) else {
            return GitSyncConfig()
        }
        return decoded
    }

    private static func loadConflicts(from defaults: UserDefaults) -> [GitSyncConflictRecord] {
        guard let data = defaults.data(forKey: conflictsDefaultsKey),
              let decoded = try? JSONDecoder().decode([GitSyncConflictRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func loadPreviousFolders(from defaults: UserDefaults) -> PreviousFolderPaths {
        guard let data = defaults.data(forKey: previousFoldersDefaultsKey),
              let decoded = try? JSONDecoder().decode(PreviousFolderPaths.self, from: data) else {
            return PreviousFolderPaths()
        }
        return decoded
    }
}
