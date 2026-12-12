import AppKit
import CorvanibCore
import Foundation

/// Standalone Corvanib workspaces that run a lightweight Dock-proxy helper `.app` bundle
/// so each open workspace appears with its own icon in the macOS Dock and ⌘-Tab switcher.
enum DockHelperSection: String, CaseIterable, Hashable {
    case conspiracy
    case talon
    case quill

    var appName: String {
        switch self {
        case .conspiracy: "Conspiracy"
        case .talon: "Talon"
        case .quill: "Quill"
        }
    }

    var bundleURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent("\(appName).app", isDirectory: true)
    }

    var isHelperAvailable: Bool {
        FileManager.default.fileExists(atPath: bundleURL.path)
    }
}

/// Manages lifecycle and DistributedNotificationCenter IPC for embedded Dock-proxy helper apps
/// (`Conspiracy.app`, `Talon.app`, `Quill.app`) inside `Corvanib.app/Contents/Helpers/`.
@MainActor
final class DockHelperManager: NSObject {
    static let shared = DockHelperManager()

    var onFocusSection: ((DockHelperSection) -> Void)?
    var onCloseSection: ((DockHelperSection) -> Void)?
    var onNewQuillNote: (() -> Void)?
    var onHelperLaunchFailed: ((DockHelperSection) -> Void)?

    private var runningHelpers: [DockHelperSection: NSRunningApplication] = [:]
    private var launchingSections = Set<DockHelperSection>()
    private var desiredSections = Set<DockHelperSection>()
    private var workspaceTerminationObserver: NSObjectProtocol?
    private var observersInstalled = false

    private var parentBundleID: String {
        Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur"
    }

    private var focusNotificationName: Notification.Name {
        Notification.Name("\(parentBundleID).dockHelper.focus")
    }

    private var closeNotificationName: Notification.Name {
        Notification.Name("\(parentBundleID).dockHelper.close")
    }

    private var newNoteNotificationName: Notification.Name {
        Notification.Name("\(parentBundleID).dockHelper.newNote")
    }

    private var terminateNotificationName: Notification.Name {
        Notification.Name("\(parentBundleID).dockHelper.terminate")
    }

    private override init() {
        super.init()
        installObservers()
    }

    /// Launches or keeps alive the helper `.app` for `section`.
    /// Returns `false` if the embedded helper `.app` bundle is not present on disk.
    @discardableResult
    func activate(_ section: DockHelperSection) -> Bool {
        guard section.isHelperAvailable else { return false }
        installObservers()
        desiredSections.insert(section)

        if let existing = runningHelpers[section], !existing.isTerminated {
            return true
        }
        runningHelpers.removeValue(forKey: section)

        guard !launchingSections.contains(section) else { return true }
        launchingSections.insert(section)

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.hides = false
        config.createsNewApplicationInstance = false
        config.arguments = [
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier),
            "--section", section.rawValue,
            "--parent-bundle-id", parentBundleID,
        ]

        let url = section.bundleURL
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.launchingSections.remove(section)

                if let app {
                    if self.desiredSections.contains(section) {
                        self.runningHelpers[section] = app
                    } else {
                        // Window closed while the helper was still launching — shut it down cleanly.
                        self.postTerminate(object: section.rawValue)
                        self.scheduleFallbackTerminate(for: app)
                    }
                } else {
                    if let error {
                        DiagnosticLog.log(.app, "dock helper \(section.rawValue) failed to launch: \(error.localizedDescription)")
                    }
                    if self.desiredSections.contains(section) {
                        self.onHelperLaunchFailed?(section)
                    }
                }
            }
        }
        return true
    }

    /// Cleanly terminates the helper `.app` for `section` when its window closes.
    func deactivate(_ section: DockHelperSection) {
        desiredSections.remove(section)
        postTerminate(object: section.rawValue)

        if let app = runningHelpers.removeValue(forKey: section), !app.isTerminated {
            scheduleFallbackTerminate(for: app)
        }
    }

    /// Terminates all running Dock helpers during `applicationWillTerminate`.
    func terminateAll() {
        desiredSections.removeAll()
        postTerminate(object: "all")

        let activeApps = Array(runningHelpers.values)
        runningHelpers.removeAll()
        for app in activeApps where !app.isTerminated {
            app.terminate()
        }
    }

    /// Returns true if `app` is one of Corvanib's embedded Dock-proxy helpers so activation
    /// tracking never mistakes a helper click for an external paste target application.
    func isHelperApplication(_ app: NSRunningApplication) -> Bool {
        if runningHelpers.values.contains(where: { $0.processIdentifier == app.processIdentifier }) {
            return true
        }
        guard let bundleID = app.bundleIdentifier else { return false }
        return bundleID.hasPrefix("com.bonusobjective.murmur.helper.")
            || bundleID.hasPrefix("\(parentBundleID).helper.")
    }

    // MARK: - Observers & IPC

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleFocusNotification(_:)),
            name: focusNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleCloseNotification(_:)),
            name: closeNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleNewNoteNotification(_:)),
            name: newNoteNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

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

    @objc private func handleFocusNotification(_ notification: Notification) {
        guard let raw = notification.object as? String,
              let section = DockHelperSection(rawValue: raw.lowercased()) else {
            return
        }
        onFocusSection?(section)
    }

    @objc private func handleCloseNotification(_ notification: Notification) {
        guard let raw = notification.object as? String,
              let section = DockHelperSection(rawValue: raw.lowercased()) else {
            return
        }
        desiredSections.remove(section)
        runningHelpers.removeValue(forKey: section)
        onCloseSection?(section)
    }

    @objc private func handleNewNoteNotification(_ notification: Notification) {
        onNewQuillNote?()
    }

    private func reapTerminatedHelper(pid: pid_t) {
        for (section, app) in runningHelpers where app.processIdentifier == pid {
            runningHelpers.removeValue(forKey: section)
        }
    }

    private func postTerminate(object: String) {
        DistributedNotificationCenter.default().postNotificationName(
            terminateNotificationName,
            object: object,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func scheduleFallbackTerminate(for app: NSRunningApplication) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !app.isTerminated {
                app.terminate()
            }
        }
    }
}
