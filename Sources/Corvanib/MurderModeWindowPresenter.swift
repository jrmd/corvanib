import AppKit
import SwiftUI

/// Presents Murder Mode in a standalone macOS 26 Liquid Glass window, elevating Corvanib into
/// the Dock while visible and keeping any active meeting recording alive if the window closes.
@MainActor
final class MurderModeWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = MurderModeWindowPresenter()

    private static let defaultSize = NSSize(width: 1080, height: 720)
    private static let minimumSize = NSSize(width: 820, height: 540)

    private weak var appController: AppController?
    private var window: NSWindow?

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show(controller: AppController) {
        self.appController = controller
        DockPresence.retain(.murderMode)

        if window == nil {
            let created = makeWindow(controller: controller)
            self.window = created
        }

        guard let window else { return }
        #if DEBUG
        applyDebugAppearance(to: window)
        #endif
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        window.orderFrontRegardless()
    }

    func focus(controller: AppController) {
        guard let window, window.isVisible || window.isMiniaturized else {
            show(controller: controller)
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func toggle(controller: AppController) {
        if let window, window.isVisible, window.isKeyWindow, NSApp.isActive {
            close()
        } else {
            show(controller: controller)
        }
    }

    func close() {
        guard let window, window.isVisible || window.isMiniaturized else { return }
        window.orderOut(nil)
        DockPresence.release(.murderMode)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Never stop an active meeting recording when the user closes the window;
        // recording continues safely in the background with live status in the menu bar.
        DockPresence.release(.murderMode)
    }

    // MARK: - Window Construction

    private func makeWindow(controller: AppController) -> NSWindow {
        let initialRect = NSRect(origin: .zero, size: Self.defaultSize)
        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("conspiracy")
        window.title = String(localized: "Conspiracy", comment: "Title of the standalone Conspiracy meeting transcription window.")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumSize
        window.collectionBehavior.insert(.moveToActiveSpace)

        let hosting = NSHostingView(rootView: MurderModeView(controller: controller.murderMode, appController: controller))
        hosting.sizingOptions = []
        hosting.frame = initialRect
        hosting.autoresizingMask = [.width, .height]

        // Warm-tinted macOS 26 Liquid Glass surface matching Corvanib's design system while
        // keeping long-form editorial transcripts high-contrast over any desktop wallpaper.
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
            window.setFrameAutosaveName("MurderModeWindow")
        }
        #else
        window.setFrameAutosaveName("MurderModeWindow")
        #endif

        window.delegate = self
        return window
    }

    #if DEBUG
    private static var hasDebugLaunchFlag: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("-obMurderMode")
            || args.contains("-obMurderModeSetup")
            || args.contains("-obMurderModeLive")
            || args.contains("-obMurderModeReader")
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
