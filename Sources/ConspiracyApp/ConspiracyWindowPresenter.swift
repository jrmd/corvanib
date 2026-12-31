import AppKit
import CorvanibCore
import SwiftUI

/// Presents Conspiracy in a standalone macOS 26 Liquid Glass window inside `Conspiracy.app`.
/// Closing the window exits `Conspiracy.app` cleanly while leaving any active meeting recording
/// alive in `Corvanib.app` with live status in the menu bar.
@MainActor
final class ConspiracyWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = ConspiracyWindowPresenter()

    private static let defaultSize = NSSize(width: 1080, height: 720)
    private static let minimumSize = NSSize(width: 820, height: 540)

    private var window: NSWindow?
    private weak var store: ConspiracyIPCStore?
    var onWindowClosed: (() -> Void)?

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show(store: ConspiracyIPCStore) {
        self.store = store
        if window == nil {
            window = makeWindow(store: store)
        }
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
    }

    func focus(store: ConspiracyIPCStore) {
        guard let window, window.isVisible || window.isMiniaturized else {
            show(store: store)
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func toggle(store: ConspiracyIPCStore) {
        if let window, window.isVisible, window.isKeyWindow, NSApp.isActive {
            close()
        } else {
            show(store: store)
        }
    }

    func close() {
        guard let window else {
            onWindowClosed?()
            return
        }
        window.orderOut(nil)
        teardownWindow(window)
        onWindowClosed?()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Never stop an active meeting recording when the user closes the window;
        // recording stays alive in Corvanib.app with live status in the menu bar.
        if let closing = notification.object as? NSWindow ?? window {
            teardownWindow(closing)
        }
        onWindowClosed?()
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

    private func makeWindow(store: ConspiracyIPCStore) -> NSWindow {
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
        // Keep `titlebarAppearsTransparent = false`: on macOS 26/27, enabling transparent titlebars
        // triggers a WindowServer bug that teleports the window off the cursor when dragging across
        // mixed-scale displays (e.g. 2x Retina <-> 1x external).
        window.titlebarAppearsTransparent = false
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumSize
        window.collectionBehavior.insert(.moveToActiveSpace)

        let hosting = NSHostingView(rootView: ConspiracyView(store: store))
        hosting.sizingOptions = []
        hosting.frame = initialRect
        hosting.autoresizingMask = [.width, .height]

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
        window.setFrameAutosaveName("MurderModeWindow")
        window.delegate = self
        return window
    }
}
