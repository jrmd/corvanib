import CorvanibCore
import Foundation
import Network
import SwiftUI
import UIKit

/// Coordinates local-first, battery-respectful two-way Git Sync for Quill on iOS using `LibGit2SyncEngine`.
@MainActor
final class QuillIOSGitSyncController: ObservableObject {
    enum SyncActivity: Equatable {
        case disabled
        case idle
        case syncing
        case offline
        case pausedForActivity
        case error(String)
    }

    // MARK: - Persistence Keys & Timing Constants

    private static let configDefaultsKey = "quill.ios.gitSync.config"
    private static let conflictsDefaultsKey = "quill.ios.gitSync.recentConflicts"
    private static let lastSyncedAtDefaultsKey = "quill.ios.gitSync.lastSyncedAt"

    private static let onChangeDebounceSeconds: TimeInterval = 30
    private static let onChangeCooldownSeconds: TimeInterval = 120
    private static let onChangeRemotePollSeconds: TimeInterval = 30 * 60
    private static let reconnectSettleSeconds: TimeInterval = 3
    private static let launchCatchUpDelaySeconds: TimeInterval = 2.0
    private static let feedbackGraceSeconds: TimeInterval = 0.6
    private static let foregroundStaleThresholdSeconds: TimeInterval = 60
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
    @Published private(set) var sshKeyPair: GitSSHKeyPair?
    @Published private(set) var isApplyingSetup: Bool = false

    // MARK: - Integration Hooks

    var isBusyProvider: () -> Bool = { false }
    var isActivelyRecordingProvider: () -> Bool = { false }
    var flushPendingLocalSaves: () async -> Void = {}
    var reloadNotesFromDisk: () async -> Void = {}
    var applyNotesDirectory: (URL?) -> Void = { _ in }
    var currentNotesDirectoryProvider: () -> URL = { AppStorage.shared.defaultNotesDirectory() }

    // MARK: - Internal State

    private let engine: LibGit2SyncEngine
    private let tokenStore: GitKeychainTokenStore
    private let sshKeyStore: GitSSHKeyStore
    private let userDefaults: UserDefaults
    private let fileManager: FileManager

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.bonusobjective.corvanib.ios.gitsync.network", qos: .utility)
    private var powerStateObserver: NSObjectProtocol?
    private var hasReceivedInitialNetworkStatus = false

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
        engine: LibGit2SyncEngine? = nil,
        tokenStore: GitKeychainTokenStore = .shared,
        sshKeyStore: GitSSHKeyStore = .shared,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        let resolvedDeviceName: String = {
            let model = UIDevice.current.model
            return model.isEmpty ? "iOS" : model
        }()
        self.engine = engine ?? LibGit2SyncEngine(deviceNameProvider: { resolvedDeviceName })
        self.tokenStore = tokenStore
        self.sshKeyStore = sshKeyStore
        self.userDefaults = userDefaults
        self.fileManager = fileManager

        var loadedConfig = Self.loadConfig(from: userDefaults)
        // Always anchor to the current app container's Documents/Corvanib Sync path on iOS.
        loadedConfig.repositoryPath = AppStorage.shared.defaultSyncDirectory().path
        loadedConfig.syncNotes = true
        loadedConfig.syncMeetings = false

        let loadedConflicts = Self.loadConflicts(from: userDefaults)
        let loadedLastSynced: Date? = {
            let interval = userDefaults.double(forKey: Self.lastSyncedAtDefaultsKey)
            return interval > 0 ? Date(timeIntervalSince1970: interval) : nil
        }()

        self.config = loadedConfig
        self.activity = loadedConfig.isEnabled ? .idle : .disabled
        self.lastSyncedAt = loadedLastSynced
        self.unresolvedConflicts = loadedConflicts
        self.hasSavedKeychainToken = tokenStore.hasToken()
        self.sshKeyPair = sshKeyStore.loadKeyPair()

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

    static func isHTTPURL(_ remoteURL: String) -> Bool {
        let lower = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    static func isSSHURL(_ remoteURL: String) -> Bool {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isHTTPURL(trimmed) else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("ssh://") || lower.hasPrefix("git@") { return true }
        return trimmed.contains("@") && trimmed.contains(":")
    }

    var hasRemote: Bool {
        !config.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isHTTPSRemote: Bool {
        Self.isHTTPURL(config.remoteURL)
    }

    var isSSHRemote: Bool {
        Self.isSSHURL(config.remoteURL)
    }

    var notesConflicts: [GitSyncConflictRecord] {
        unresolvedConflicts.filter { $0.section == .notes }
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
            return "just now"
        }
        let minutes = Int(elapsed / 60)
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = Int(elapsed / 3600)
        if hours < 24 {
            return "\(hours)h ago"
        }
        let days = Int(elapsed / 86_400)
        return "\(days)d ago"
    }

    func statusTitle(at date: Date = Date()) -> String {
        switch activity {
        case .disabled:
            return "Git Sync off"
        case .syncing:
            return "Syncing…"
        case .offline:
            return "Offline"
        case .pausedForActivity:
            return "Paused"
        case .error:
            return "Sync error"
        case .idle:
            if !notesConflicts.isEmpty {
                let count = notesConflicts.count
                return count == 1 ? "1 sync conflict" : "\(count) sync conflicts"
            }
            if let rel = relativeLastSyncedText(referenceDate: date) {
                return "Synced \(rel)"
            }
            return "Ready to sync"
        }
    }

    // MARK: - Lifecycle & Scene Phase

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

    func handleScenePhaseChange(_ newPhase: ScenePhase) {
        guard config.isEnabled else { return }
        switch newPhase {
        case .active:
            pruneDeletedConflicts(persist: true)
            guard config.frequency != .manual else { return }
            let stale: Bool
            if let last = lastSyncedAt {
                stale = Date().timeIntervalSince(last) >= Self.foregroundStaleThresholdSeconds
            } else {
                stale = true
            }
            if stale {
                Task { [weak self] in
                    await self?.performSync(manual: false)
                }
            }
        case .background:
            guard config.frequency != .manual else { return }
            let app = UIApplication.shared
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = app.beginBackgroundTask(withName: "CorvanibGitSync") {
                if taskID != .invalid {
                    app.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
            Task { [weak self] in
                defer {
                    if taskID != .invalid {
                        app.endBackgroundTask(taskID)
                        taskID = .invalid
                    }
                }
                guard let self, self.config.isEnabled else { return }
                await self.flushPendingLocalSaves()
                let dirty = await self.engine.hasLocalChanges(in: self.config.repositoryURL)
                if dirty {
                    await self.performSync(manual: false)
                }
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Local Change & Activity Signals

    func noteLocalChange() {
        guard config.isEnabled else { return }
        guard !isSuppressingLocalChangeFeedback else { return }

        pruneDeletedConflicts(persist: true)
        guard config.frequency == .onChange else { return }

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

    // MARK: - Sync Execution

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
                lastOutcomeSummary = "Paused while dictating. Try again once finished."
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
            lastOutcomeSummary = "Offline — unable to reach remote right now."
            return
        }

        isSyncInFlight = true
        deferredBusySyncPending = false
        activity = .syncing
        feedbackGraceTask?.cancel()
        isSuppressingLocalChangeFeedback = true

        let activeConfig = config
        let credentials = resolvedCredentials(for: activeConfig.remoteURL)

        await flushPendingLocalSaves()
        guard config.isEnabled else {
            finishDisabledSyncCleanup()
            return
        }

        var shouldKeepGraceSuppression = false
        do {
            let outcome = try await engine.sync(config: activeConfig, credentials: credentials)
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

            var needsReload = outcome.changedSections.contains(.notes)
            switch outcome.status {
            case .upToDate:
                lastOutcomeSummary = "Up to date"
            case .synced(let pulled, let pushed):
                lastOutcomeSummary = formatSyncedSummary(pulled: pulled, pushed: pushed, hasRemote: hasRemote)
            case .resolvedConflicts(let newConflicts):
                mergeNewConflicts(newConflicts)
                if newConflicts.contains(where: { $0.section == .notes }) {
                    needsReload = true
                }
                lastOutcomeSummary = formatResolvedConflictsSummary(newConflicts, strategy: activeConfig.conflictStrategy)
            }

            pruneDeletedConflicts(persist: true)
            activity = .idle

            if needsReload {
                await reloadNotesFromDisk()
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
                lastOutcomeSummary = "Offline — will retry when back online."
            } else {
                let description = error.localizedDescription
                activity = .error(description)
                lastOutcomeSummary = description
            }
            DiagnosticLog.log(.app, "ios git sync failed (attempt \(consecutiveFailureCount)): \(DiagnosticLog.describe(error))")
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

    @discardableResult
    func enableAndPrepareSync(draftConfig: GitSyncConfig? = nil, migrateExisting: Bool = true) async -> Bool {
        guard !isApplyingSetup else { return false }
        isApplyingSetup = true
        defer { isApplyingSetup = false }

        var target = draftConfig ?? config
        target.repositoryPath = AppStorage.shared.defaultSyncDirectory().path
        target.remoteURL = target.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        target.branch = target.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.branch.isEmpty { target.branch = "main" }
        target.syncNotes = true
        target.syncMeetings = false
        target.useKeychainToken = hasSavedKeychainToken
        target.isEnabled = true

        await flushPendingLocalSaves()

        let currentNotesDir = currentNotesDirectoryProvider()
        let migrateFrom: URL? = {
            guard migrateExisting else { return nil }
            return currentNotesDir.standardizedFileURL == target.notesDirectoryURL.standardizedFileURL ? nil : currentNotesDir
        }()

        let credentials = resolvedCredentials(for: target.remoteURL)

        do {
            try await engine.prepareRepository(
                config: target,
                existingNotesDir: migrateFrom,
                credentials: credentials
            )

            config = target
            persistConfig()
            clearBackoff()

            applyNotesDirectory(target.notesDirectoryURL)
            pruneDeletedConflicts(persist: true)
            activity = hasRemote && !isOnline ? .offline : .idle
            restartScheduler()

            await reloadNotesFromDisk()
            await performSync(manual: true)
            return true
        } catch {
            let description = error.localizedDescription
            activity = .error(description)
            lastOutcomeSummary = description
            DiagnosticLog.log(.app, "ios git sync setup failed: \(DiagnosticLog.describe(error))")
            return false
        }
    }

    func disableSync() {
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

        config.isEnabled = false
        persistConfig()
        activity = .disabled
        applyNotesDirectory(nil)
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

    // MARK: - Connection Testing, SSH Keys & HTTPS PAT

    func testConnection(remoteURL: String? = nil) async {
        guard !isTestingConnection else { return }
        let targetURL = (remoteURL ?? config.remoteURL).trimmingCharacters(in: .whitespacesAndNewlines)
        isTestingConnection = true
        defer { isTestingConnection = false }

        let credentials = resolvedCredentials(for: targetURL)
        let result = await engine.testConnection(remoteURL: targetURL, credentials: credentials)
        connectionTestResult = result
    }

    @discardableResult
    func generateSSHKeyPair() throws -> GitSSHKeyPair {
        let pair = GitSSHKeyStore.generateEd25519KeyPair(comment: "corvanib@ios")
        try sshKeyStore.saveKeyPair(pair)
        sshKeyPair = pair
        connectionTestResult = nil
        return pair
    }

    @discardableResult
    func importSSHPrivateKey(
        _ privateKeyPEM: String,
        publicKey: String? = nil,
        passphrase: String? = nil
    ) throws -> GitSSHKeyPair {
        let pair = try sshKeyStore.importPrivateKey(
            privateKeyPEM,
            publicKey: publicKey,
            passphrase: passphrase
        )
        sshKeyPair = pair
        connectionTestResult = nil
        return pair
    }

    func deleteSSHKeyPair() {
        sshKeyStore.deleteKeyPair()
        sshKeyPair = nil
        connectionTestResult = nil
    }

    @discardableResult
    func copySSHPublicKey() -> Bool {
        guard let pub = sshKeyPair?.publicKey, !pub.isEmpty else { return false }
        UIPasteboard.general.string = pub
        return true
    }

    func clearKnownHostKeys() {
        Task {
            await engine.clearKnownHostKeys()
        }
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

    // MARK: - Conflict Management

    func dismissConflict(_ record: GitSyncConflictRecord) {
        unresolvedConflicts.removeAll { $0.id == record.id }
        persistConflicts()
    }

    func dismissAllConflicts() {
        unresolvedConflicts.removeAll()
        persistConflicts()
    }

    func pruneDeletedConflicts(persist: Bool = true) {
        let original = unresolvedConflicts
        let filtered = original.filter { record in
            guard record.section == .notes else { return false }
            guard let url = conflictCopyURL(for: record) else { return false }
            return fileManager.fileExists(atPath: url.path)
        }
        if filtered != original {
            unresolvedConflicts = filtered
            if persist {
                persistConflicts()
            }
        }
    }

    // MARK: - Scheduler, Monitors & Backoff

    private func restartScheduler() {
        periodicTimerTask?.cancel()
        periodicTimerTask = nil

        guard config.isEnabled else { return }

        let baseInterval: TimeInterval?
        switch config.frequency {
        case .manual:
            baseInterval = nil
        case .onChange:
            baseInterval = hasRemote ? Self.onChangeRemotePollSeconds : nil
        case .every5Minutes, .every15Minutes, .every30Minutes, .hourly:
            baseInterval = config.frequency.intervalSeconds
        }

        guard let baseInterval else { return }
        let effectiveInterval = isLowPowerMode ? baseInterval * 2 : baseInterval

        periodicTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(effectiveInterval))
                guard !Task.isCancelled, let self, self.config.isEnabled else { break }
                await self.performSync(manual: false)
            }
        }
    }

    private func startEnvironmentMonitors() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let onlineNow = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.handleNetworkStatusChange(isOnline: onlineNow)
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

    private func handleNetworkStatusChange(isOnline onlineNow: Bool) {
        let wasOnline = isOnline
        isOnline = onlineNow
        let isInitial = !hasReceivedInitialNetworkStatus
        hasReceivedInitialNetworkStatus = true

        guard config.isEnabled, hasRemote else { return }

        if !onlineNow {
            reconnectCatchUpTask?.cancel()
            reconnectCatchUpTask = nil
            if !isSyncInFlight {
                activity = .offline
            }
        } else if !isInitial && !wasOnline {
            if activity == .offline {
                activity = .idle
            }
            guard config.frequency != .manual else { return }
            reconnectCatchUpTask?.cancel()
            reconnectCatchUpTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.reconnectSettleSeconds))
                guard !Task.isCancelled, let self, self.config.isEnabled, self.isOnline else { return }
                await self.performSync(manual: false, ignoreBackoff: true)
            }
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

    private func scheduleBackoffRetry() {
        guard config.isEnabled, config.frequency != .manual else { return }
        let idx = min(max(0, consecutiveFailureCount - 1), Self.backoffStepsSeconds.count - 1)
        let delay = Self.backoffStepsSeconds[idx]
        nextAllowedAutoSyncAt = Date().addingTimeInterval(delay)

        backoffRetryTask?.cancel()
        backoffRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.config.isEnabled else { return }
            await self.performSync(manual: false, ignoreBackoff: true)
        }
    }

    private func clearBackoff() {
        consecutiveFailureCount = 0
        nextAllowedAutoSyncAt = nil
        backoffRetryTask?.cancel()
        backoffRetryTask = nil
    }

    private func finishDisabledSyncCleanup() {
        isSyncInFlight = false
        pendingSyncAfterCurrent = false
        pendingSyncIsManual = false
        feedbackGraceTask?.cancel()
        feedbackGraceTask = nil
        isSuppressingLocalChangeFeedback = false
        activity = .disabled
    }

    private func resolvedCredentials(for remoteURL: String) -> GitCredentials {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = Self.isHTTPURL(trimmed) ? tokenStore.loadToken() : nil
        let keyPair = Self.isSSHURL(trimmed) ? (sshKeyPair ?? sshKeyStore.loadKeyPair()) : nil
        return GitCredentials(httpsToken: token, sshKeyPair: keyPair)
    }

    private func mergeNewConflicts(_ incoming: [GitSyncConflictRecord]) {
        let recordsWithCopies = incoming.filter { record in
            record.section == .notes
                && !record.conflictCopyRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !recordsWithCopies.isEmpty else { return }
        var combined = unresolvedConflicts
        for record in recordsWithCopies {
            if let existingIndex = combined.firstIndex(where: { $0.conflictCopyRelativePath == record.conflictCopyRelativePath }) {
                combined[existingIndex] = record
            } else {
                combined.insert(record, at: 0)
            }
        }
        unresolvedConflicts = combined
        persistConflicts()
    }

    private func formatSyncedSummary(pulled: Int, pushed: Int, hasRemote: Bool) -> String {
        if !hasRemote {
            return "Saved local snapshot"
        }
        switch (pulled > 0, pushed > 0) {
        case (true, true): return "Pulled and pushed changes"
        case (true, false): return "Pulled remote changes"
        case (false, true): return "Pushed local changes"
        case (false, false): return "Up to date"
        }
    }

    private func formatResolvedConflictsSummary(_ conflicts: [GitSyncConflictRecord], strategy: GitConflictStrategy) -> String {
        let copyCount = conflicts.filter {
            !$0.conflictCopyRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        if copyCount > 0 {
            return copyCount == 1
                ? "Resolved 1 conflict (conflict copy saved)"
                : "Resolved \(copyCount) conflicts (conflict copies saved)"
        }

        let total = max(1, conflicts.count)
        switch strategy {
        case .preferLocal:
            return total == 1 ? "Resolved 1 conflict (local kept)" : "Resolved \(total) conflicts (local kept)"
        case .preferRemote:
            return total == 1 ? "Resolved 1 conflict (remote kept)" : "Resolved \(total) conflicts (remote kept)"
        case .keepBoth:
            return total == 1 ? "Resolved 1 conflict (kept modified file)" : "Resolved \(total) conflicts (kept modified files)"
        }
    }

    // MARK: - Persistence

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

    private static func loadConfig(from defaults: UserDefaults) -> GitSyncConfig {
        guard let data = defaults.data(forKey: configDefaultsKey),
              let decoded = try? JSONDecoder().decode(GitSyncConfig.self, from: data) else {
            return GitSyncConfig(
                isEnabled: false,
                repositoryPath: AppStorage.shared.defaultSyncDirectory().path,
                remoteURL: "",
                branch: "main",
                frequency: .onChange,
                syncNotes: true,
                syncMeetings: false,
                conflictStrategy: .keepBoth
            )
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
}
