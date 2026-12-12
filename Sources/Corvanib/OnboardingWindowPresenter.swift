import AppKit
import SwiftUI

/// Keeps Corvanib in the Dock and ⌘-Tab switcher while any standard window (Onboarding, Settings,
/// Conspiracy, Talon Screenshot Editor, or Quill) is open, dynamically switches the Dock icon to
/// match the active section, and returns to menu-bar-only (`.accessory`) mode once the last closes.
@MainActor
enum DockPresence {
    enum Reason: Hashable {
        case onboarding
        case settings
        case murderMode
        case screenshotEditor
        case quill
    }

    private static var active = Set<Reason>()
    private static var recentOrder: [Reason] = []
    private static var observersInstalled = false
    private static var observers: [NSObjectProtocol] = []

    static func retain(_ reason: Reason) {
        ensureWindowObservers()
        let wasEmpty = active.isEmpty
        active.insert(reason)
        recentOrder.removeAll { $0 == reason }
        recentOrder.append(reason)
        if wasEmpty || NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        BrandAssets.applyDockIcon(for: dockIconKind(for: reason))
    }

    static func release(_ reason: Reason) {
        active.remove(reason)
        recentOrder.removeAll { $0 == reason }
        if active.isEmpty {
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
            BrandAssets.applyDockIcon(for: .corvanib)
        } else {
            refreshDockIcon()
        }
    }

    /// Re-evaluates the currently focused/open window and applies the corresponding Dock icon.
    static func refreshDockIcon() {
        BrandAssets.applyDockIcon(for: resolvedDockIconKind())
    }

    // MARK: - Window Focus Tracking & Icon Resolution

    private static func ensureWindowObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { notification in
                MainActor.assumeIsolated {
                    guard let window = notification.object as? NSWindow else { return }
                    handleWindowBecameKey(window)
                }
            }
        )
        observers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { notification in
                MainActor.assumeIsolated {
                    guard let window = notification.object as? NSWindow else { return }
                    handleWindowWillClose(window)
                }
            }
        )
    }

    private static func handleWindowBecameKey(_ window: NSWindow) {
        guard !active.isEmpty else { return }
        if let mappedReason = reason(for: window) {
            guard active.contains(mappedReason) else { return }
            recentOrder.removeAll { $0 == mappedReason }
            recentOrder.append(mappedReason)
            BrandAssets.applyDockIcon(for: dockIconKind(for: mappedReason))
            return
        }
        if let kind = fallbackDockIconKind(for: window) {
            BrandAssets.applyDockIcon(for: kind)
        }
    }

    private static func handleWindowWillClose(_ window: NSWindow) {
        guard !active.isEmpty else { return }
        BrandAssets.applyDockIcon(for: resolvedDockIconKind(excluding: window))
    }

    private static func resolvedDockIconKind(excluding closedWindow: NSWindow? = nil) -> BrandAssets.DockIconKind {
        if let key = NSApp.keyWindow,
           key !== closedWindow,
           key.isVisible,
           !key.isMiniaturized,
           let kind = activeDockIconKind(for: key) {
            return kind
        }

        for window in NSApp.orderedWindows where window !== closedWindow && window.isVisible && !window.isMiniaturized {
            if let kind = activeDockIconKind(for: window) {
                return kind
            }
        }

        if let latest = recentOrder.last(where: { active.contains($0) }) {
            return dockIconKind(for: latest)
        }
        return .corvanib
    }

    private static func dockIconKind(for reason: Reason) -> BrandAssets.DockIconKind {
        switch reason {
        case .murderMode: .conspiracy
        case .screenshotEditor: .talon
        case .quill: .quill
        case .onboarding, .settings: .corvanib
        }
    }

    private static func activeDockIconKind(for window: NSWindow) -> BrandAssets.DockIconKind? {
        if let mappedReason = reason(for: window) {
            guard active.contains(mappedReason) else { return nil }
            return dockIconKind(for: mappedReason)
        }
        return fallbackDockIconKind(for: window)
    }

    private static func reason(for window: NSWindow) -> Reason? {
        if let id = window.identifier?.rawValue {
            switch id {
            case "conspiracy": return .murderMode
            case "talon": return .screenshotEditor
            case "quill": return .quill
            case "onboarding": return .onboarding
            case "settings", "com_apple_SwiftUI_Settings_window": return .settings
            default: break
            }
        }

        // Fallbacks when a window is identified by toolbar or autosave name.
        if window.frameAutosaveName == "MurderModeWindow" {
            return .murderMode
        }
        if window.toolbar?.identifier == NSToolbar.Identifier("TalonToolbar") {
            return .screenshotEditor
        }

        return nil
    }

    private static func fallbackDockIconKind(for window: NSWindow) -> BrandAssets.DockIconKind? {
        // Ignore floating panels / status bar popovers so they don't overwrite the active feature icon.
        guard !(window is NSPanel),
              window.styleMask.contains(.titled),
              window.level == .normal else {
            return nil
        }

        return .corvanib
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
            window.identifier = NSUserInterfaceItemIdentifier("onboarding")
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
