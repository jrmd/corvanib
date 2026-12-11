import AppKit
import SwiftUI

/// Keeps Corvanib in the Dock and ⌘-Tab switcher while any standard window (Onboarding, Settings, Murder Mode, or Screenshot Editor) is open,
/// and returns to menu-bar-only (`.accessory`) mode as soon as the last one closes.
@MainActor
enum DockPresence {
    enum Reason: Hashable { case onboarding, settings, murderMode, screenshotEditor }
    private static var active = Set<Reason>()

    static func retain(_ reason: Reason) {
        let wasEmpty = active.isEmpty
        active.insert(reason)
        if wasEmpty || NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            BrandAssets.applyDockIcon()
        }
    }

    static func release(_ reason: Reason) {
        active.remove(reason)
        if active.isEmpty && NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

@MainActor
final class OnboardingWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowPresenter()
    private weak var controller: AppController?
    private var window: NSWindow?

    func show(controller: AppController) {
        self.controller = controller
        DockPresence.retain(.onboarding)
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 600),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "Welcome to Corvanib", comment: "Title of the setup window, also used as its accessibility title.")
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-obLight") { window.appearance = NSAppearance(named: .aqua) }
            #endif

            let hosting = NSHostingView(rootView: OnboardingView(controller: controller) { self.controller?.showOnboarding = false })
            hosting.sizingOptions = []
            hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
            hosting.autoresizingMask = [.width, .height]

            // Real Liquid Glass behind the content; the warm tint keeps it from reading as cold grey.
            let glass = NSGlassEffectView(frame: hosting.frame)
            glass.cornerRadius = 0
            glass.tintColor = NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(red: 10 / 255, green: 10 / 255, blue: 14 / 255, alpha: 0.50)
                    : NSColor(red: 244 / 255, green: 242 / 255, blue: 238 / 255, alpha: 0.34)
            }
            glass.contentView = hosting
            window.contentView = glass
            window.setContentSize(NSSize(width: 760, height: 600))
            window.center()
            window.delegate = self
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        window?.orderFrontRegardless()
    }

    func close() {
        controller?.stopMicrophoneMeter()
        guard window?.isVisible == true else { return }
        window?.orderOut(nil)
        DockPresence.release(.onboarding)
    }

    func windowWillClose(_ notification: Notification) {
        controller?.stopMicrophoneMeter()
        guard controller?.showOnboarding == true else { return }
        controller?.showOnboarding = false
        DockPresence.release(.onboarding)
    }
}
