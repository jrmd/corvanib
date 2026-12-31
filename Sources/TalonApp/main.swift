import AppKit
import CorvanibCore
import Foundation

// MARK: - Remote Voice Annotation Bridge

@MainActor
final class RemoteScreenshotVoiceBridge: ScreenshotVoiceBridge {
    private var activeRequestID: UUID?
    private var onComplete: (@MainActor (String) -> Void)?
    private var onError: (@MainActor (String) -> Void)?
    private var onCancel: (@MainActor () -> Void)?

    private(set) var isRecordingVoiceAnnotation = false
    private(set) var isTranscribingVoiceAnnotation = false
    /// Updated directly from IPC frames without `@Published` thrashing so 60fps audio waves stay silky.
    var voiceAudioLevel: Float = 0
    var dictationShortcutLabel: String = ""

    var sendIPC: ((WorkspaceIPCMessage) -> Void)?

    func startVoiceAnnotation(
        onComplete: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        if let previousCancel = self.onCancel, activeRequestID != nil {
            clearPending()
            previousCancel()
        }

        let requestID = UUID()
        activeRequestID = requestID
        self.onComplete = onComplete
        self.onError = onError
        self.onCancel = onCancel
        isRecordingVoiceAnnotation = true
        isTranscribingVoiceAnnotation = false
        voiceAudioLevel = 0
        sendIPC?(.talonVoiceStart(requestID: requestID))
    }

    func stopVoiceAnnotation() {
        guard let requestID = activeRequestID, isRecordingVoiceAnnotation else { return }
        isRecordingVoiceAnnotation = false
        isTranscribingVoiceAnnotation = true
        voiceAudioLevel = 0
        sendIPC?(.talonVoiceStop(requestID: requestID))
    }

    func cancelVoiceAnnotation() {
        guard let requestID = activeRequestID else { return }
        let cancelCallback = onCancel
        clearPending()
        sendIPC?(.talonVoiceCancel(requestID: requestID))
        cancelCallback?()
    }

    func handleAudioLevel(_ level: Float) {
        guard isRecordingVoiceAnnotation else {
            voiceAudioLevel = 0
            return
        }
        voiceAudioLevel = level
    }

    func handleCompleted(requestID: UUID, text: String) {
        guard activeRequestID == requestID else { return }
        let callback = onComplete
        clearPending()
        callback?(text)
    }

    func handleError(requestID: UUID, message: String) {
        guard activeRequestID == requestID else { return }
        let callback = onError
        clearPending()
        callback?(message)
    }

    func handleCancelled(requestID: UUID) {
        guard activeRequestID == requestID else { return }
        let callback = onCancel
        clearPending()
        callback?()
    }

    func handleDisconnect() {
        guard activeRequestID != nil else { return }
        let callback = onCancel
        clearPending()
        callback?()
    }

    private func clearPending() {
        activeRequestID = nil
        onComplete = nil
        onError = nil
        onCancel = nil
        isRecordingVoiceAnnotation = false
        isTranscribingVoiceAnnotation = false
        voiceAudioLevel = 0
    }
}

// MARK: - Talon Application Delegate

@MainActor
final class TalonAppDelegate: NSObject, NSApplicationDelegate {
    private let config: WorkspaceIPCLaunchConfig
    private var watchdog: WorkspaceParentWatchdog?
    private var ipcClient: WorkspaceIPCClient?
    private let voiceBridge = RemoteScreenshotVoiceBridge()

    private var saveDirectoryURL: URL = AppStorage.shared.defaultScreenshotsDirectory()

    private var editorWindowController: ScreenshotEditorWindowController?
    private var editorState: ScreenshotEditorState?
    private var hasActiveEditor = false
    private var isQuitting = false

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
                guard let self else { return }
                self.isQuitting = true
                NSApp.terminate(nil)
            }
        }

        voiceBridge.sendIPC = { [weak self] message in
            self?.sendIPC(message)
        }
        TalonTypographyDefaults.onDidChange = { [weak self] font, fontSize in
            self?.sendIPC(.talonTypographyDefaultsChanged(font: font.rawValue, fontSize: Double(fontSize)))
        }

        let socketURL = config.socketPath.map { URL(fileURLWithPath: $0) }
            ?? WorkspaceIPCSocketPath.socketURL(bundleID: config.parentBundleID)

        let client = WorkspaceIPCClient(
            socketURL: socketURL,
            section: .talon,
            bundleID: Bundle.main.bundleIdentifier ?? "com.bonusobjective.murmur.helper.talon",
            expectedHostPID: parentPID
        )
        client.onConnected = { [weak self] in
            Task { @MainActor [weak self] in
                self?.sendIPC(.helperReady(section: .talon))
            }
        }
        client.onDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                self?.voiceBridge.handleDisconnect()
            }
        }
        client.onMessage = { [weak self] envelope in
            Task { @MainActor [weak self] in
                self?.handleMessage(envelope.message)
            }
        }
        client.connect()
        ipcClient = client
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if hasActiveEditor, let editorWindowController {
            editorWindowController.focusWindow()
            return true
        }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Stay alive silently as an `.accessory` helper between captures so subsequent
        // screenshots open the editor with zero cold-launch latency.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        editorState?.cancelVoiceAnnotationIfNeeded()
        ipcClient?.disconnect()
        watchdog?.cancel()
    }

    // MARK: - IPC Handling

    private func sendIPC(_ message: WorkspaceIPCMessage) {
        _ = ipcClient?.send(message)
    }

    private func handleMessage(_ message: WorkspaceIPCMessage) {
        switch message {
        case .talonPreferences(let prefs):
            applyPreferences(prefs)

        case .talonDictationShortcutLabel(let label):
            voiceBridge.dictationShortcutLabel = label

        case .talonOpenEditor(let dto):
            openEditor(from: dto)

        case .talonFocusEditor, .focus, .show:
            if hasActiveEditor {
                promoteToRegularAppIfNeeded()
                editorWindowController?.focusWindow()
            }

        case .talonCloseEditor, .close:
            if hasActiveEditor {
                editorState?.cancelVoiceAnnotationIfNeeded()
                editorWindowController?.closeWindow()
            } else {
                demoteToAccessoryIfIdle()
            }

        case .talonGlobalDictationHotkey(let pressed):
            if let state = editorState, let controller = editorWindowController {
                _ = state.handleGlobalDictationHotkey(
                    pressed: pressed,
                    editorIsKey: controller.isEditorKeyWindow
                )
            }

        case .talonVoiceAudioLevel(let level):
            voiceBridge.handleAudioLevel(level)

        case .talonVoiceCompleted(let requestID, let text):
            voiceBridge.handleCompleted(requestID: requestID, text: text)

        case .talonVoiceError(let requestID, let message):
            voiceBridge.handleError(requestID: requestID, message: message)

        case .talonVoiceCancelled(let requestID):
            voiceBridge.handleCancelled(requestID: requestID)

        case .talonCaptureFailure(let message):
            handleCaptureFailure(message)

        case .quit:
            isQuitting = true
            editorState?.cancelVoiceAnnotationIfNeeded()
            editorWindowController?.closeWindow()
            _ = ipcClient?.sendAndFlush(.helperClosing(section: .talon))
            NSApp.terminate(nil)

        default:
            break
        }
    }

    private func applyPreferences(_ prefs: TalonPreferencesDTO) {
        if !prefs.saveDirectoryPath.isEmpty {
            saveDirectoryURL = URL(fileURLWithPath: prefs.saveDirectoryPath, isDirectory: true)
        }
        voiceBridge.dictationShortcutLabel = prefs.dictationShortcutLabel
        TalonTypographyDefaults.applyFromHost(fontRaw: prefs.defaultFont, fontSize: prefs.defaultFontSize)
    }

    // MARK: - Dock & Activation Policy

    private func promoteToRegularAppIfNeeded() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            applyBundledIcon()
        }
    }

    private func demoteToAccessoryIfIdle() {
        guard !isQuitting, !hasActiveEditor else { return }
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - Editor Window Lifecycle

    private func cleanupTempCaptureDirectory(forPath path: String) {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        if parent.lastPathComponent.hasPrefix("editor-") {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    private func openEditor(from dto: TalonCapturedScreenshotDTO) {
        guard let image = TalonImageIO.loadImage(atPath: dto.imagePath, unlinkAfterMap: dto.cleanupFileOnClose) else {
            if dto.cleanupFileOnClose {
                TalonImageIO.removeFileSilently(atPath: dto.imagePath)
                cleanupTempCaptureDirectory(forPath: dto.imagePath)
            }
            handleCaptureFailure(
                String(
                    localized: "Failed to load captured screenshot.",
                    comment: "Error message shown when Talon cannot read the captured image file."
                )
            )
            return
        }

        if dto.cleanupFileOnClose {
            cleanupTempCaptureDirectory(forPath: dto.imagePath)
        }

        let screenshot = CapturedScreenshot(
            image: image,
            displayScale: CGFloat(max(1.0, dto.displayScale)),
            logicalSize: dto.logicalSize.cgSize,
            sourceScreenFrame: dto.sourceScreenFrame.cgRect,
            notice: dto.notice,
            captureID: dto.captureID,
            capturedAt: dto.capturedAt,
            captureMode: ScreenshotCaptureMode(dto.captureMode),
            sourceAppName: dto.sourceAppName,
            sourceBundleID: dto.sourceBundleID,
            sourceWindowTitle: dto.sourceWindowTitle
        )

        editorState?.cancelVoiceAnnotationIfNeeded()

        let state = ScreenshotEditorState(
            screenshot: screenshot,
            voiceBridge: voiceBridge,
            saveDirectoryProvider: { [weak self] in
                self?.saveDirectoryURL ?? AppStorage.shared.defaultScreenshotsDirectory()
            },
            onRequestClose: { [weak self] in
                self?.editorState?.cancelVoiceAnnotationIfNeeded()
                self?.editorWindowController?.closeWindow()
            },
            onExported: { [weak self] captured, savedFileURL, wasCopied, wasSaved, annotationText in
                self?.sendIPC(
                    .talonCaptureExported(
                        captureID: captured.captureID,
                        savedFilePath: savedFileURL?.path,
                        wasCopied: wasCopied,
                        wasSaved: wasSaved,
                        annotationText: annotationText
                    )
                )
            }
        )
        editorState = state
        promoteToRegularAppIfNeeded()

        if let existing = editorWindowController {
            existing.replaceState(state)
            existing.showWindow()
        } else {
            let controller = ScreenshotEditorWindowController(
                state: state,
                onVisibilityChanged: { [weak self] visible in
                    guard let self else { return }
                    self.hasActiveEditor = visible
                    self.sendIPC(.talonEditorVisibilityChanged(visible: visible))
                    if !visible {
                        self.editorState?.cancelVoiceAnnotationIfNeeded()
                        self.editorState = nil
                        self.editorWindowController = nil
                        if !self.isQuitting {
                            self.demoteToAccessoryIfIdle()
                        }
                    }
                }
            )
            editorWindowController = controller
            controller.showWindow()
        }
    }

    private func handleCaptureFailure(_ message: String) {
        if let state = editorState, hasActiveEditor {
            state.showToast(message, systemImage: "exclamationmark.triangle.fill", isError: true)
            return
        }
        promoteToRegularAppIfNeeded()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Screenshot Failed",
            comment: "Title of alert shown when a screenshot capture fails unexpectedly."
        )
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK", comment: "Dismiss button for screenshot failure alert."))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        demoteToAccessoryIfIdle()
    }

    // MARK: - App Chrome & Menus

    private func applyBundledIcon() {
        guard let url = Bundle.main.url(forResource: "Talon", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            return
        }
        NSApp.applicationIconImage = image
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Talon")
        let settingsItem = NSMenuItem(
            title: String(localized: "Settings…", comment: "Talon app menu item to open Corvanib Settings."),
            action: #selector(openHostSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: String(localized: "Quit Talon", comment: "Talon app menu item to quit Talon."),
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: String(localized: "File", comment: "Talon File menu title."))
        let closeItem = NSMenuItem(
            title: String(localized: "Close Window", comment: "Talon File menu item to close the editor window."),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        fileMenu.addItem(closeItem)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu (keeps standard text field shortcuts working inside inline annotations)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit", comment: "Talon Edit menu title."))
        editMenu.addItem(withTitle: String(localized: "Undo", comment: "Edit menu Undo item."), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: String(localized: "Redo", comment: "Edit menu Redo item."), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut", comment: "Edit menu Cut item."), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy", comment: "Edit menu Copy item."), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste", comment: "Edit menu Paste item."), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All", comment: "Edit menu Select All item."), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openHostSettings() {
        sendIPC(.openSettings(tab: .modules))
    }

    @objc private func handleQuit() {
        isQuitting = true
        editorState?.cancelVoiceAnnotationIfNeeded()
        editorWindowController?.closeWindow()
        _ = ipcClient?.sendAndFlush(.helperClosing(section: .talon))
        NSApp.terminate(nil)
    }
}

// MARK: - Process Entrypoint

MainActor.assumeIsolated {
    let config = WorkspaceIPCLaunchConfig.parse()
    let app = NSApplication.shared
    // Start silently in `.accessory` mode (matching `LSUIElement = true`) so pre-warming during
    // capture never flashes a Dock icon; promotes to `.regular` only while the editor is visible.
    app.setActivationPolicy(.accessory)
    let delegate = TalonAppDelegate(config: config)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
