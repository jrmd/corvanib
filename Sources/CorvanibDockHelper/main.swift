import AppKit
import Darwin
import Foundation

/// Lightweight Dock-proxy helper for Corvanib's standalone workspaces (Conspiracy, Talon, Quill).
///
/// Gives each open workspace its own macOS Dock icon, ⌘-Tab entry, and Dock context menu while
/// Corvanib owns the actual windows. Watches the parent Corvanib PID via `DispatchSource` so no
/// orphan Dock icon can ever survive if Corvanib quits or crashes.
private enum HelperSection: String {
    case conspiracy
    case talon
    case quill

    var displayName: String {
        switch self {
        case .conspiracy: "Conspiracy"
        case .talon: "Talon"
        case .quill: "Quill"
        }
    }

    static func inferFromBundle() -> HelperSection {
        let bundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
        if bundleID.contains(".talon") { return .talon }
        if bundleID.contains(".quill") { return .quill }
        if bundleID.contains(".conspiracy") { return .conspiracy }
        let name = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "").lowercased()
        if name.contains("talon") { return .talon }
        if name.contains("quill") { return .quill }
        return .conspiracy
    }
}

private struct LaunchConfig {
    let parentPID: pid_t?
    let section: HelperSection
    let parentBundleID: String

    static func parse(arguments: [String] = CommandLine.arguments) -> LaunchConfig {
        var pid: pid_t?
        var sectionRaw: String?
        var bundleID: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            let next: String? = (index + 1 < arguments.count) ? arguments[index + 1] : nil
            switch arg {
            case "--parent-pid":
                if let next, let parsed = pid_t(next), parsed > 0 {
                    pid = parsed
                    index += 2
                    continue
                }
            case "--section":
                if let next {
                    sectionRaw = next.lowercased()
                    index += 2
                    continue
                }
            case "--parent-bundle-id":
                if let next, !next.isEmpty {
                    bundleID = next
                    index += 2
                    continue
                }
            default:
                break
            }
            index += 1
        }

        let section = sectionRaw.flatMap(HelperSection.init(rawValue:)) ?? HelperSection.inferFromBundle()
        let resolvedBundleID: String
        if let bundleID {
            resolvedBundleID = bundleID
        } else {
            let ownID = Bundle.main.bundleIdentifier ?? ""
            resolvedBundleID = ownID.hasSuffix(".dev")
                ? "com.bonusobjective.murmur.dev"
                : "com.bonusobjective.murmur"
        }

        return LaunchConfig(parentPID: pid, section: section, parentBundleID: resolvedBundleID)
    }
}

private final class DockHelperAppDelegate: NSObject, NSApplicationDelegate {
    private let config: LaunchConfig

    private var parentExitSource: DispatchSourceProcess?
    private var terminateObserverInstalled = false
    private var watchedParentPID: pid_t?
    private var isTerminationFromParent = false
    private var lastFocusPostUptime: TimeInterval = 0

    private var helperPIDUserInfo: [AnyHashable: Any] {
        ["helperPID": NSNumber(value: ProcessInfo.processInfo.processIdentifier)]
    }

    private var terminateNotificationName: Notification.Name {
        Notification.Name("\(config.parentBundleID).dockHelper.terminate")
    }

    private var focusNotificationName: Notification.Name {
        Notification.Name("\(config.parentBundleID).dockHelper.focus")
    }

    private var closeNotificationName: Notification.Name {
        Notification.Name("\(config.parentBundleID).dockHelper.close")
    }

    private var newNoteNotificationName: Notification.Name {
        Notification.Name("\(config.parentBundleID).dockHelper.newNote")
    }

    init(config: LaunchConfig) {
        self.config = config
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyBundledIcon()
        buildMainMenu()
        installTerminateObserver()

        if let explicitPID = config.parentPID {
            guard isProcessAlive(explicitPID) else {
                terminateFromParent()
                return
            }
            watchParentExit(pid: explicitPID)
        } else {
            // Launched outside Corvanib (e.g., user pinned the helper to the Dock and clicked it).
            // If Corvanib is already running, bind to it and ask it to focus this section; otherwise exit cleanly.
            if let runningParent = NSRunningApplication.runningApplications(withBundleIdentifier: config.parentBundleID).first {
                watchParentExit(pid: runningParent.processIdentifier)
                postFocusToParent(bypassStartupGuard: true)
            } else {
                terminateFromParent()
                return
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Always yield activation back to Corvanib and notify it to focus this workspace —
        // even if macOS activates this helper immediately on launch. Dropping activation
        // early would leave this windowless `.regular` helper trapped as the frontmost app.
        postFocusToParent(bypassStartupGuard: false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        postFocusToParent(bypassStartupGuard: true)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !isTerminationFromParent {
            DistributedNotificationCenter.default().postNotificationName(
                closeNotificationName,
                object: config.section.rawValue,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        parentExitSource?.cancel()
        parentExitSource = nil
        if terminateObserverInstalled {
            DistributedNotificationCenter.default().removeObserver(self)
            terminateObserverInstalled = false
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let showItem = NSMenuItem(
            title: "Show \(config.section.displayName)",
            action: #selector(handleDockShow(_:)),
            keyEquivalent: ""
        )
        showItem.target = self
        menu.addItem(showItem)

        if config.section == .quill {
            let newNoteItem = NSMenuItem(
                title: "New Note",
                action: #selector(handleDockNewNote(_:)),
                keyEquivalent: ""
            )
            newNoteItem.target = self
            menu.addItem(newNoteItem)
        }
        return menu
    }

    // MARK: - Menu Actions

    @objc private func handleDockShow(_ sender: Any?) {
        postFocusToParent(bypassStartupGuard: true)
    }

    @objc private func handleDockNewNote(_ sender: Any?) {
        yieldActivationToParent()
        DistributedNotificationCenter.default().postNotificationName(
            newNoteNotificationName,
            object: config.section.rawValue,
            userInfo: helperPIDUserInfo,
            deliverImmediately: true
        )
    }

    @objc private func handleCloseSection(_ sender: Any?) {
        DistributedNotificationCenter.default().postNotificationName(
            closeNotificationName,
            object: config.section.rawValue,
            userInfo: nil,
            deliverImmediately: true
        )
        terminateFromParent()
    }

    // MARK: - Parent Process & IPC Management

    private func watchParentExit(pid: pid_t) {
        watchedParentPID = pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            self?.terminateFromParent()
        }
        parentExitSource = source
        source.resume()

        // Re-check after resuming the source to close the TOCTOU window if the parent exited mid-setup.
        if !isProcessAlive(pid) {
            terminateFromParent()
        }
    }

    private func isProcessAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func installTerminateObserver() {
        guard !terminateObserverInstalled else { return }
        terminateObserverInstalled = true
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleTerminateNotification(_:)),
            name: terminateNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func handleTerminateNotification(_ notification: Notification) {
        let target = (notification.object as? String)?.lowercased()
        if target == nil || target == "all" || target == config.section.rawValue {
            terminateFromParent()
        }
    }

    private func terminateFromParent() {
        guard !isTerminationFromParent else { return }
        isTerminationFromParent = true
        parentExitSource?.cancel()
        parentExitSource = nil
        NSApp.terminate(nil)
    }

    private func postFocusToParent(bypassStartupGuard: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        // macOS often fires both applicationDidBecomeActive and applicationShouldHandleReopen
        // on the same Dock click; coalesce back-to-back triggers within 60ms/40ms while still
        // yielding activation on every callback.
        let cooldown = bypassStartupGuard ? 0.04 : 0.06
        if (now - lastFocusPostUptime) < cooldown {
            yieldActivationToParent()
            return
        }
        lastFocusPostUptime = now

        yieldActivationToParent()
        DistributedNotificationCenter.default().postNotificationName(
            focusNotificationName,
            object: config.section.rawValue,
            userInfo: helperPIDUserInfo,
            deliverImmediately: true
        )
    }

    private func yieldActivationToParent() {
        if let pid = watchedParentPID, let parent = NSRunningApplication(processIdentifier: pid) {
            NSApp.yieldActivation(to: parent)
            return
        }
        if let parent = NSRunningApplication.runningApplications(withBundleIdentifier: config.parentBundleID).first {
            NSApp.yieldActivation(to: parent)
        }
    }

    // MARK: - Bundled Icon

    /// Loads the helper's `.icns` directly from `Bundle.main` so the Dock and ⌘-Tab always show
    /// the current bundle icon immediately instead of stale macOS IconServices cache entries.
    func applyBundledIcon() {
        guard let url = Bundle.main.url(forResource: config.section.displayName, withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            return
        }
        NSApp.applicationIconImage = image
    }

    // MARK: - Minimal Menu Bar (Shown When Helper Is Active Before Handoff / During ⌘-Tab)

    private func buildMainMenu() {
        let mainMenu = NSMenu()
        let name = config.section.displayName

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        if config.section == .quill {
            let newItem = NSMenuItem(title: "New Note", action: #selector(handleDockNewNote(_:)), keyEquivalent: "n")
            newItem.target = self
            fileMenu.addItem(newItem)
        }
        let closeItem = NSMenuItem(title: "Close Window", action: #selector(handleCloseSection(_:)), keyEquivalent: "w")
        closeItem.target = self
        fileMenu.addItem(closeItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        let showItem = NSMenuItem(title: "Show \(name)", action: #selector(handleDockShow(_:)), keyEquivalent: "")
        showItem.target = self
        windowMenu.addItem(showItem)
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

private let config = LaunchConfig.parse()
private let app = NSApplication.shared
app.setActivationPolicy(.regular)
private let delegate = DockHelperAppDelegate(config: config)
delegate.applyBundledIcon()
app.delegate = delegate
app.run()
