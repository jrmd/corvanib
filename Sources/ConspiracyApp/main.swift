import AppKit
import CorvanibCore
import Foundation

@MainActor
final class ConspiracyAppDelegate: NSObject, NSApplicationDelegate {
    private let config: WorkspaceIPCLaunchConfig
    private let store = ConspiracyIPCStore()
    private let presenter = ConspiracyWindowPresenter.shared
    private var watchdog: WorkspaceParentWatchdog?
    private var ipcClient: WorkspaceIPCClient?
    private var isShuttingDown = false
    private var hasReceivedWindowDirective = false

    init(config: WorkspaceIPCLaunchConfig) {
        self.config = config
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyBundledIcon()
        installMainMenu()

        let parentPID: pid_t
        if let explicit = config.parentPID {
            parentPID = explicit
        } else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: config.parentBundleID).first {
            parentPID = running.processIdentifier
        } else {
            NSApp.terminate(nil)
            return
        }

        watchdog = WorkspaceParentWatchdog(parentPID: parentPID) { [weak self] in
            Task { @MainActor [weak self] in
                self?.shutdownWithoutNotifyingClose()
            }
        }

        store.sendMessage = { [weak self] message in
            self?.ipcClient?.send(message)
        }

        presenter.onWindowClosed = { [weak self] in
            self?.handleWindowClosed()
        }

        let socketURL = config.socketPath.map { URL(fileURLWithPath: $0) }
            ?? WorkspaceIPCSocketPath.socketURL(bundleID: config.parentBundleID)

        let client = WorkspaceIPCClient(
            socketURL: socketURL,
            section: .conspiracy,
            bundleID: Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur.helper.conspiracy",
            expectedHostPID: parentPID
        )
        client.autoReconnect = true
        client.onConnected = { [weak self] in
            DispatchQueue.main.async {
                self?.handleConnected()
            }
        }
        client.onMessage = { [weak self] envelope in
            DispatchQueue.main.async {
                self?.handleMessage(envelope.message)
            }
        }
        client.connect()
        ipcClient = client

        // If launched directly (e.g. pinned Dock icon click) without a host directive yet,
        // still bring up the window promptly so the user never sees a blank Dock bounce.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !self.isShuttingDown, !self.hasReceivedWindowDirective else { return }
            self.presenter.show(store: self.store)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        hasReceivedWindowDirective = true
        presenter.focus(store: store)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isShuttingDown else { return .terminateNow }
        isShuttingDown = true
        _ = ipcClient?.sendAndFlush(.helperClosing(section: .conspiracy))
        ipcClient?.disconnect()
        watchdog?.cancel()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !isShuttingDown {
            isShuttingDown = true
            _ = ipcClient?.sendAndFlush(.helperClosing(section: .conspiracy))
        }
        ipcClient?.disconnect()
        watchdog?.cancel()
    }

    // MARK: - IPC Handling

    private func handleConnected() {
        guard !isShuttingDown else { return }
        ipcClient?.send(.helperReady(section: .conspiracy))
        ipcClient?.send(.conspiracyRequestSnapshot)
    }

    private func handleMessage(_ message: WorkspaceIPCMessage) {
        switch message {
        case .show:
            hasReceivedWindowDirective = true
            presenter.show(store: store)

        case .focus:
            hasReceivedWindowDirective = true
            presenter.focus(store: store)

        case .toggle:
            hasReceivedWindowDirective = true
            presenter.toggle(store: store)

        case .close:
            hasReceivedWindowDirective = true
            presenter.close()

        case .quit:
            shutdownWithoutNotifyingClose()

        case .corvidSpeciesChanged(let species):
            store.applyCorvidSpecies(species)

        case .gitSyncState(let state):
            store.gitSync = state

        case .conspiracySnapshot(let snapshot):
            store.applySnapshot(snapshot)

        case .conspiracyMeetingState(let state, let elapsedSeconds, let errorMessage):
            store.applyMeetingState(state, elapsed: elapsedSeconds, error: errorMessage)

        case .conspiracyLiveSnapshot(let liveSnapshot):
            store.applyLiveSnapshot(liveSnapshot)

        case .conspiracyAudioLevels(let mic, let remote):
            store.applyAudioLevels(mic: mic, remote: remote)

        case .conspiracySystemAudioSilentWarning(let warning):
            store.systemAudioSilentWarning = warning

        case .conspiracyActiveDocument(let meetingID, let document, let rawMarkdown):
            store.applyActiveDocument(meetingID: meetingID, document: document, rawMarkdown: rawMarkdown)

        case .conspiracyError(let message):
            store.errorMessage = message

        case .conspiracyDiarizerProgress(let isPreparing, let model, let progress, let error, let isInstalled):
            store.applyDiarizerProgress(
                isPreparing: isPreparing,
                model: model,
                progress: progress,
                error: error,
                isInstalled: isInstalled
            )

        case .conspiracyStartMeeting:
            store.startMeeting()

        default:
            break
        }
    }

    private func handleWindowClosed() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        // Closing Conspiracy NEVER stops an active meeting recording in Corvanib.app!
        _ = ipcClient?.sendAndFlush(.helperClosing(section: .conspiracy))
        ipcClient?.disconnect()
        watchdog?.cancel()
        NSApp.terminate(nil)
    }

    private func shutdownWithoutNotifyingClose() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        ipcClient?.disconnect()
        watchdog?.cancel()
        NSApp.terminate(nil)
    }

    // MARK: - App Icon & Menu

    private func applyBundledIcon() {
        guard let url = Bundle.main.url(forResource: "Conspiracy", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            return
        }
        NSApp.applicationIconImage = image
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Conspiracy", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Conspiracy", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Conspiracy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // File Menu
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        let newMeetingItem = NSMenuItem(title: "New Meeting", action: #selector(newMeetingAction), keyEquivalent: "n")
        newMeetingItem.target = self
        fileMenu.addItem(newMeetingItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // Edit Menu (enables Cut/Copy/Paste/Select All/Undo/Redo in TextFields)
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // Window Menu
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsAction() {
        store.openSettings()
    }

    @objc private func newMeetingAction() {
        store.startMeeting()
    }
}

private let conspiracyConfig = WorkspaceIPCLaunchConfig.parse()
private let conspiracyApp = NSApplication.shared
conspiracyApp.setActivationPolicy(.regular)
private let conspiracyDelegate = MainActor.assumeIsolated {
    ConspiracyAppDelegate(config: conspiracyConfig)
}
conspiracyApp.delegate = conspiracyDelegate
conspiracyApp.run()
