import AppKit
import CorvanibCore
import SwiftUI

/// Presents Quill in a standalone macOS 26 Liquid Glass window inside `Quill.app`.
@MainActor
final class QuillWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = QuillWindowPresenter()

    private static let defaultSize = NSSize(width: 1080, height: 720)
    private static let minimumSize = NSSize(width: 820, height: 540)

    private var window: NSWindow?
    private weak var controller: QuillController?
    private weak var ipc: QuillIPCClient?
    private var isClosingForExit = false

    var isVisible: Bool {
        window?.isVisible == true
    }

    var isKeyWindow: Bool {
        window?.isVisible == true && window?.isKeyWindow == true && NSApp.isActive
    }

    func configure(controller: QuillController, ipc: QuillIPCClient) {
        self.controller = controller
        self.ipc = ipc
    }

    func show() {
        guard let controller, let ipc else { return }
        controller.ensureLoaded()

        if window == nil {
            window = makeWindow(controller: controller, ipc: ipc)
        }

        guard let window else { return }
        #if DEBUG
        applyDebugAppearance(to: window)
        #endif
        activateWindow(window)
    }

    func focus() {
        guard let window, window.isVisible || window.isMiniaturized else {
            show()
            return
        }
        activateWindow(window)
    }

    private func activateWindow(_ window: NSWindow) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible else { return }
            if !NSApp.isActive || !window.isKeyWindow {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func toggle() {
        if let window, window.isVisible, window.isKeyWindow, NSApp.isActive {
            closeAndExit()
        } else {
            show()
        }
    }

    func closeAndExit() {
        guard !isClosingForExit else { return }
        isClosingForExit = true
        controller?.flushPendingSave()
        controller?.cancelDictation()
        if let window {
            let closing = window
            closing.orderOut(nil)
            teardownWindow(closing)
        }
        if let ipc {
            ipc.notifyClosingAndTerminate()
        } else {
            NSApp.terminate(nil)
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard !isClosingForExit else { return }
        isClosingForExit = true
        controller?.flushPendingSave()
        controller?.cancelDictation()
        if let closing = notification.object as? NSWindow ?? window {
            teardownWindow(closing)
        }
        if let ipc {
            ipc.notifyClosingAndTerminate()
        } else {
            NSApp.terminate(nil)
        }
    }

    private func teardownWindow(_ target: NSWindow) {
        target.delegate = nil
        if let glass = target.contentView as? NSGlassEffectView {
            glass.contentView = nil
        }
        target.contentView = nil
        if window === target {
            window = nil
        }
    }

    // MARK: - Window Construction

    private func makeWindow(controller: QuillController, ipc: QuillIPCClient) -> NSWindow {
        let initialRect = NSRect(origin: .zero, size: Self.defaultSize)
        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("quill")
        window.title = String(localized: "Quill", comment: "Title of the standalone Quill Markdown notes window.")
        window.titleVisibility = .hidden
        // Keep `titlebarAppearsTransparent = false` to avoid a macOS WindowServer bug where
        // dragging across mixed-scale displays teleports the window off the cursor.
        window.titlebarAppearsTransparent = false
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumSize
        window.collectionBehavior.insert(.moveToActiveSpace)

        let hosting = NSHostingView(rootView: QuillView(controller: controller, ipc: ipc))
        hosting.sizingOptions = []
        hosting.frame = initialRect
        hosting.autoresizingMask = [.width, .height]

        // Warm-tinted macOS 26 Liquid Glass surface matching Conspiracy's design system while
        // keeping editorial Markdown prose high-contrast over any desktop wallpaper.
        let glass = NSGlassEffectView(frame: initialRect)
        glass.cornerRadius = 0
        glass.tintColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 10 / 255, green: 10 / 255, blue: 14 / 255, alpha: 0.56)
                : NSColor(red: 247 / 255, green: 245 / 255, blue: 242 / 255, alpha: 0.64)
        }
        glass.contentView = hosting
        window.contentView = glass

        window.setContentSize(Self.defaultSize)
        window.center()

        #if DEBUG
        applyDebugAppearance(to: window)
        if !Self.hasDebugLaunchFlag {
            window.setFrameAutosaveName("QuillWindow")
        }
        #else
        window.setFrameAutosaveName("QuillWindow")
        #endif

        window.delegate = self
        return window
    }

    #if DEBUG
    private static var hasDebugLaunchFlag: Bool {
        ProcessInfo.processInfo.arguments.contains("-obQuill")
    }

    private func applyDebugAppearance(to window: NSWindow) {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-obLight") {
            window.appearance = NSAppearance(named: .aqua)
        } else if args.contains("-obDark") {
            window.appearance = NSAppearance(named: .darkAqua)
        }
    }
    #endif
}
