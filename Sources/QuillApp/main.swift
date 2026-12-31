import AppKit
import CorvanibCore
import Foundation

/// Standalone `Quill.app` helper entrypoint hosting the Quill Markdown notes window,
/// isolated in its own macOS process so focus, activation, Dock icon, and ⌘-Tab are native.
final class QuillAppDelegate: NSObject, NSApplicationDelegate {
    private let config: WorkspaceIPCLaunchConfig
    private var ipc: QuillIPCClient!
    private var quill: QuillController!
    private var hasShownInitialWindow = false

    init(config: WorkspaceIPCLaunchConfig) {
        self.config = config
        super.init()
    }

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        let ipc = QuillIPCClient.shared
        let quill = QuillController(ipc: ipc)
        self.ipc = ipc
        self.quill = quill

        applyBundledIcon()
        installMainMenu()

        QuillWindowPresenter.shared.configure(controller: quill, ipc: ipc)

        ipc.onShow = { [weak self] in
            self?.hasShownInitialWindow = true
            QuillWindowPresenter.shared.show()
        }
        ipc.onFocus = { [weak self] in
            self?.hasShownInitialWindow = true
            QuillWindowPresenter.shared.focus()
        }
        ipc.onToggle = { [weak self] in
            self?.hasShownInitialWindow = true
            QuillWindowPresenter.shared.toggle()
        }
        ipc.onClose = {
            QuillWindowPresenter.shared.closeAndExit()
        }
        ipc.onQuit = {
            QuillWindowPresenter.shared.closeAndExit()
        }
        ipc.onPreferencesUpdated = { [weak self] prefs in
            self?.quill.applyHostPreferences(prefs)
        }
        ipc.onNewNote = { [weak self] startDictating in
            guard let self else { return }
            self.hasShownInitialWindow = true
            QuillWindowPresenter.shared.show()
            self.quill.whenPreferencesReady { [weak self] in
                self?.quill.createNewNote(startDictating: startDictating, focusEditorAfterCreate: !startDictating)
            }
        }
        ipc.onOpenNote = { [weak self] noteID, filePath in
            guard let self else { return }
            self.hasShownInitialWindow = true
            QuillWindowPresenter.shared.show()
            let fallbackURL = filePath.map { URL(fileURLWithPath: $0) }
            self.quill.whenPreferencesReady { [weak self] in
                guard let self else { return }
                if let noteID {
                    self.quill.openNote(id: noteID, fallbackURL: fallbackURL)
                } else if let fallbackURL {
                    self.quill.openNote(at: fallbackURL)
                }
            }
        }
        ipc.onReloadFromDisk = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.quill.reloadFromDisk()
            }
        }
        ipc.onGlobalDictationHotkey = { [weak self] pressed in
            guard let self else { return }
            if pressed {
                self.quill.startDictation()
            } else {
                self.quill.stopDictation()
            }
        }
        ipc.onDictationPhasePushed = { [weak self] phase in
            self?.quill.applyHostDictationPhase(phase)
        }

        ipc.start(config: config)

        // If launched directly (e.g. clicking a pinned Dock icon without an explicit IPC show),
        // show the window shortly after launch rather than staying invisible.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.hasShownInitialWindow else { return }
            self.hasShownInitialWindow = true
            QuillWindowPresenter.shared.show()
        }
    }

    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        hasShownInitialWindow = true
        QuillWindowPresenter.shared.focus()
        return true
    }

    @MainActor
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let newNoteItem = NSMenuItem(
            title: String(localized: "New Note", comment: "Dock menu action to create a new Quill note."),
            action: #selector(dockNewNote(_:)),
            keyEquivalent: ""
        )
        newNoteItem.target = self
        menu.addItem(newNoteItem)
        return menu
    }

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        quill.flushPendingSave()
        ipc.prepareForTermination()
    }

    @MainActor
    @objc private func dockNewNote(_ sender: Any?) {
        hasShownInitialWindow = true
        QuillWindowPresenter.shared.show()
        DispatchQueue.main.async { [weak self] in
            self?.quill.createNewNote(focusEditorAfterCreate: true)
        }
    }

    @MainActor
    @objc private func menuNewNote(_ sender: Any?) {
        QuillWindowPresenter.shared.show()
        quill.createNewNote(focusEditorAfterCreate: false)
    }

    @MainActor
    @objc private func menuCloseWindow(_ sender: Any?) {
        QuillWindowPresenter.shared.closeAndExit()
    }

    @MainActor
    @objc private func menuQuit(_ sender: Any?) {
        QuillWindowPresenter.shared.closeAndExit()
    }

    private func applyBundledIcon() {
        guard let url = Bundle.main.url(forResource: "Quill", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            return
        }
        NSApp.applicationIconImage = image
    }

    /// Installs standard App / File / Edit menus so Cmd+W, Cmd+Q, Cmd+N, Undo/Redo, Copy/Paste,
    /// and Select All work natively inside the standalone helper process.
    @MainActor
    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Quill")
        let quitItem = NSMenuItem(title: "Quit Quill", action: #selector(menuQuit(_:)), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let newNoteItem = NSMenuItem(title: "New Note", action: #selector(menuNewNote(_:)), keyEquivalent: "n")
        newNoteItem.target = self
        fileMenu.addItem(newNoteItem)
        fileMenu.addItem(.separator())
        let closeItem = NSMenuItem(title: "Close Window", action: #selector(menuCloseWindow(_:)), keyEquivalent: "w")
        closeItem.target = self
        fileMenu.addItem(closeItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

private let quillConfig = WorkspaceIPCLaunchConfig.parse()
private let quillApp = NSApplication.shared
quillApp.setActivationPolicy(.regular)
private let quillDelegate = QuillAppDelegate(config: quillConfig)
quillApp.delegate = quillDelegate
quillApp.run()
