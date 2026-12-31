import AppKit
import CorvanibCore
import Foundation

typealias DockHelperSection = WorkspaceSection

/// Standalone Corvanib workspaces that run in embedded helper `.app` bundles under
/// `Corvanib.app/Contents/Helpers/` so macOS isolates their windows, focus, activation,
/// Dock icons, and ⌘-Tab entries natively by process.
extension WorkspaceSection {
    var appName: String { displayName }

    var bundleURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent(bundleFileName, isDirectory: true)
    }

    var helperBundleIdentifier: String {
        let hostID = Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur"
        if hostID.hasSuffix(".dev") {
            return "com.bonusobjective.murmur.helper.\(rawValue).dev"
        }
        return "com.bonusobjective.murmur.helper.\(rawValue)"
    }

    var isHelperAvailable: Bool {
        FileManager.default.fileExists(atPath: bundleURL.path)
    }
}

/// Manages lifecycle and Unix-domain-socket IPC for embedded workspace helper apps
/// (`Conspiracy.app`, `Talon.app`, `Quill.app`) inside `Corvanib.app/Contents/Helpers/`.
@MainActor
final class DockHelperManager: NSObject {
    static let shared = DockHelperManager()

    var onFocusSection: ((WorkspaceSection, NSRunningApplication?) -> Void)?
    var onCloseSection: ((WorkspaceSection) -> Void)?
    var onNewQuillNote: ((NSRunningApplication?) -> Void)?
    var onHelperLaunchFailed: ((WorkspaceSection) -> Void)?
    var onPeerConnected: ((WorkspaceSection, pid_t) -> Void)?
    var onPeerDisconnected: ((WorkspaceSection) -> Void)?

    private var sectionMessageHandlers: [WorkspaceSection: @MainActor (WorkspaceIPCMessage) -> Void] = [:]
    private var runningHelpers: [WorkspaceSection: NSRunningApplication] = [:]
    private var launchingSections = Set<WorkspaceSection>()
    private var desiredSections = Set<WorkspaceSection>()
    private var pendingMessages: [WorkspaceSection: [WorkspaceIPCMessage]] = [:]
    private var fallbackTerminateTasks: [WorkspaceSection: Task<Void, Never>] = [:]
    private var workspaceTerminationObserver: NSObjectProtocol?
    private var observersInstalled = false
    private var ipcServer: WorkspaceIPCServer?
    private var serverStarted = false

    private var parentBundleID: String {
        Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur"
    }

    var socketURL: URL {
        WorkspaceIPCSocketPath.socketURL(bundleID: parentBundleID)
    }

    var tempMediaDirectory: URL {
        WorkspaceIPCSocketPath.tempMediaDirectory(bundleID: parentBundleID, purpose: "talon")
    }

    private override init() {
        super.init()
        installObservers()
    }

    // MARK: - Server & Routing

    /// Starts the host-side Unix domain socket server if not already listening.
    func startServerIfNeeded() {
        guard !serverStarted else { return }
        let url = socketURL
        let server = WorkspaceIPCServer(socketURL: url)
        let hostBundleID = parentBundleID

        server.allowedPeerPIDValidator = { pid in
            // Always allow the current host PID in tests or self-checks.
            if pid == ProcessInfo.processInfo.processIdentifier { return true }
            guard let app = NSRunningApplication(processIdentifier: pid) else {
                // Allow connection momentarily if LaunchServices hasn't populated NSRunningApplication yet;
                // hello validation still enforces matching peer PID and same UID.
                return true
            }
            guard let bid = app.bundleIdentifier else { return true }
            return bid.hasPrefix("com.bonusobjective.murmur.helper.")
                || bid.hasPrefix("\(hostBundleID).helper.")
                || bid == hostBundleID
        }

        server.onPeerConnected = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handlePeerConnected(info)
            }
        }
        server.onMessage = { [weak self] info, envelope in
            Task { @MainActor [weak self] in
                self?.handleIncomingMessage(envelope.message, from: info)
            }
        }
        server.onPeerDisconnected = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handlePeerDisconnected(info)
            }
        }

        do {
            try server.start()
            ipcServer = server
            serverStarted = true
            DiagnosticLog.log(.app, "workspace IPC server listening at \(url.path)")
        } catch {
            DiagnosticLog.log(.app, "workspace IPC server failed to start: \(error.localizedDescription)")
        }
    }

    /// Registers a per-section incoming IPC message handler.
    func setMessageHandler(
        for section: WorkspaceSection,
        handler: @escaping @MainActor (WorkspaceIPCMessage) -> Void
    ) {
        sectionMessageHandlers[section] = handler
    }

    func isConnected(_ section: WorkspaceSection) -> Bool {
        ipcServer?.isConnected(section) ?? false
    }

    private static func requestsActivation(_ message: WorkspaceIPCMessage?, isColdLaunch: Bool) -> Bool {
        guard let message else { return false }
        switch message {
        case .show, .focus,
             .talonPresentOverlay, .talonOpenEditor, .talonFocusEditor,
             .quillNewNote, .quillOpenNote:
            return true
        case .toggle:
            return isColdLaunch
        default:
            return false
        }
    }

    /// Cooperatively yields activation to `section` so macOS 14+ allows the helper process to take
    /// key focus immediately without affecting any other workspace helper process.
    func yieldActivation(to section: WorkspaceSection) {
        if let existing = runningHelpers[section], !existing.isTerminated {
            NSApp.yieldActivation(to: existing)
            return
        }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: section.helperBundleIdentifier).first,
           !running.isTerminated {
            NSApp.yieldActivation(to: running)
            return
        }
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: section.helperBundleIdentifier)
    }

    /// Sends a message to `section` immediately if connected, otherwise queues it for delivery
    /// right after the helper completes its `hello` handshake.
    @discardableResult
    func send(_ message: WorkspaceIPCMessage, to section: WorkspaceSection, queueIfDisconnected: Bool = false) -> Bool {
        if let server = ipcServer, server.isConnected(section) {
            if Self.requestsActivation(message, isColdLaunch: false) {
                yieldActivation(to: section)
            }
            return server.send(message, to: section)
        }
        if queueIfDisconnected {
            pendingMessages[section, default: []].append(message)
            return true
        }
        return false
    }

    /// Launches the helper if needed and delivers `message` once connected (immediately if already up).
    @discardableResult
    func ensureLaunched(_ section: WorkspaceSection, andSend message: WorkspaceIPCMessage? = nil) -> Bool {
        let alreadyConnected = isConnected(section)
        let shouldActivate = Self.requestsActivation(message, isColdLaunch: !alreadyConnected)
        if let message {
            if alreadyConnected {
                _ = send(message, to: section)
            } else {
                pendingMessages[section, default: []].append(message)
            }
        }
        return activate(section, activates: shouldActivate)
    }

    /// Broadcasts a message to all currently connected workspace helpers.
    func broadcast(_ message: WorkspaceIPCMessage) {
        ipcServer?.broadcast(message)
    }

    /// Clears queued messages for `section` (e.g. if a capture was cancelled before the helper connected).
    func clearPendingMessages(for section: WorkspaceSection) {
        pendingMessages.removeValue(forKey: section)
    }

    // MARK: - Helper Lifecycle

    /// Launches or keeps alive the helper `.app` for `section`.
    /// Returns `false` if the embedded helper `.app` bundle is not present on disk.
    @discardableResult
    func activate(_ section: WorkspaceSection, activates: Bool = false) -> Bool {
        guard section.isHelperAvailable else { return false }
        installObservers()
        startServerIfNeeded()
        fallbackTerminateTasks.removeValue(forKey: section)?.cancel()
        desiredSections.insert(section)

        if let existing = runningHelpers[section], !existing.isTerminated {
            if activates {
                NSApp.yieldActivation(to: existing)
            }
            return true
        }
        // Check if an instance launched externally (e.g., pinned Dock icon click) is already running.
        if let external = NSRunningApplication.runningApplications(withBundleIdentifier: section.helperBundleIdentifier).first,
           !external.isTerminated {
            runningHelpers[section] = external
            if activates {
                NSApp.yieldActivation(to: external)
            }
            return true
        }
        runningHelpers.removeValue(forKey: section)

        if activates {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: section.helperBundleIdentifier)
        }

        guard !launchingSections.contains(section) else { return true }
        launchingSections.insert(section)

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        config.addsToRecentItems = false
        config.hides = false
        config.createsNewApplicationInstance = false
        config.arguments = WorkspaceIPCLaunchConfig.arguments(
            socketPath: socketURL.path,
            parentPID: ProcessInfo.processInfo.processIdentifier,
            section: section,
            parentBundleID: parentBundleID
        )

        let url = section.bundleURL
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.launchingSections.remove(section)

                if let app {
                    if self.desiredSections.contains(section) {
                        self.fallbackTerminateTasks.removeValue(forKey: section)?.cancel()
                        self.runningHelpers[section] = app
                        if activates {
                            NSApp.yieldActivation(to: app)
                        }
                    } else {
                        // Workspace closed while the helper was still launching — shut it down cleanly.
                        _ = self.ipcServer?.send(.quit, to: section)
                        self.scheduleFallbackTerminate(for: app, section: section)
                    }
                } else {
                    if let error {
                        DiagnosticLog.log(.app, "workspace helper \(section.rawValue) failed to launch: \(error.localizedDescription)")
                    }
                    self.pendingMessages.removeValue(forKey: section)
                    if self.desiredSections.contains(section) {
                        self.onHelperLaunchFailed?(section)
                    }
                }
            }
        }
        return true
    }

    /// Cleanly requests the helper `.app` for `section` to close and exit.
    func deactivate(_ section: WorkspaceSection) {
        desiredSections.remove(section)
        pendingMessages.removeValue(forKey: section)
        _ = ipcServer?.send(.quit, to: section)

        if let app = runningHelpers.removeValue(forKey: section), !app.isTerminated {
            scheduleFallbackTerminate(for: app, section: section)
        }
    }

    /// Terminates all running workspace helpers and shuts down the IPC server on host exit.
    func terminateAll() {
        desiredSections.removeAll()
        pendingMessages.removeAll()
        for task in fallbackTerminateTasks.values {
            task.cancel()
        }
        fallbackTerminateTasks.removeAll()
        ipcServer?.broadcast(.quit)

        let activeApps = Array(runningHelpers.values)
        runningHelpers.removeAll()
        for app in activeApps where !app.isTerminated {
            app.terminate()
        }

        ipcServer?.stop()
        ipcServer = nil
        serverStarted = false

        // Clean up transient socket and media directories created for this host bundle ID.
        try? FileManager.default.removeItem(at: WorkspaceIPCSocketPath.socketDirectory(bundleID: parentBundleID))
    }

    /// Returns true if `app` is one of Corvanib's embedded workspace helper apps so activation
    /// tracking never mistakes a helper click for an external paste target application.
    func isHelperApplication(_ app: NSRunningApplication) -> Bool {
        if runningHelpers.values.contains(where: { $0.processIdentifier == app.processIdentifier }) {
            return true
        }
        guard let bundleID = app.bundleIdentifier else { return false }
        return bundleID.hasPrefix("com.bonusobjective.murmur.helper.")
            || bundleID.hasPrefix("\(parentBundleID).helper.")
    }

    // MARK: - IPC Callbacks

    private func handlePeerConnected(_ info: WorkspaceIPCServer.PeerInfo) {
        let section = info.section
        if let app = NSRunningApplication(processIdentifier: info.pid), !app.isTerminated {
            runningHelpers[section] = app
        }
        fallbackTerminateTasks.removeValue(forKey: section)?.cancel()

        // Flush queued messages in FIFO order.
        if let queued = pendingMessages.removeValue(forKey: section), !queued.isEmpty {
            if let app = runningHelpers[section], !app.isTerminated,
               queued.contains(where: { Self.requestsActivation($0, isColdLaunch: true) }) {
                NSApp.yieldActivation(to: app)
            }
            for message in queued {
                _ = ipcServer?.send(message, to: section)
            }
        }
        onPeerConnected?(section, info.pid)
    }

    private func handlePeerDisconnected(_ info: WorkspaceIPCServer.PeerInfo) {
        let section = info.section
        // Only clear runningHelpers if the disconnected peer matches the currently tracked app.
        if let current = runningHelpers[section], current.processIdentifier == info.pid {
            runningHelpers.removeValue(forKey: section)
        }
        onPeerDisconnected?(section)
    }

    private func handleIncomingMessage(_ message: WorkspaceIPCMessage, from info: WorkspaceIPCServer.PeerInfo) {
        let section = info.section
        let sourceApp = NSRunningApplication(processIdentifier: info.pid)

        switch message {
        case .hello, .helloAck, .ping, .pong:
            return
        case .focus, .show:
            desiredSections.insert(section)
            onFocusSection?(section, sourceApp)
        case .helperClosing:
            fallbackTerminateTasks.removeValue(forKey: section)?.cancel()
            desiredSections.remove(section)
            runningHelpers.removeValue(forKey: section)
            pendingMessages.removeValue(forKey: section)
            onCloseSection?(section)
        case .quillNewNote:
            if section == .quill {
                onNewQuillNote?(sourceApp)
            }
        default:
            break
        }

        sectionMessageHandlers[section]?(message)
    }

    // MARK: - Workspace Process Observers

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        workspaceTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                self?.reapTerminatedHelper(pid: pid)
            }
        }
    }

    private func reapTerminatedHelper(pid: pid_t) {
        for (section, app) in runningHelpers where app.processIdentifier == pid {
            runningHelpers.removeValue(forKey: section)
        }
    }

    private func scheduleFallbackTerminate(for app: NSRunningApplication, section: WorkspaceSection) {
        fallbackTerminateTasks.removeValue(forKey: section)?.cancel()
        let targetPID = app.processIdentifier
        fallbackTerminateTasks[section] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.fallbackTerminateTasks.removeValue(forKey: section)
            // Never terminate a freshly re-activated or reused helper instance.
            if let current = self.runningHelpers[section], current.processIdentifier == targetPID {
                return
            }
            guard !app.isTerminated, app.processIdentifier == targetPID else { return }
            if !app.terminate() {
                app.forceTerminate()
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            if let current = self.runningHelpers[section], current.processIdentifier == targetPID {
                return
            }
            if !app.isTerminated, app.processIdentifier == targetPID {
                app.forceTerminate()
            }
        }
    }
}
