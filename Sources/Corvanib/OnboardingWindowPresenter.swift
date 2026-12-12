import AppKit
import SwiftUI

/// Manages macOS Dock and ⌘-Tab presence for Corvanib's windows:
/// - Conspiracy, Talon, and Quill each launch their own lightweight Dock-proxy helper `.app`
///   from `Contents/Helpers/` so multiple open workspaces show separate Dock icons simultaneously,
///   while Corvanib itself remains `.accessory` (menu-bar-only) with no duplicate Dock icon.
/// - Onboarding and Settings elevate Corvanib itself to `.regular` with the Corvanib Dock icon
///   (and any workspace falls back gracefully to host `.regular` mode if its helper bundle is absent).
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
    private static var fallbackHostReasons = Set<Reason>()
    private static var observersInstalled = false
    private static var observers: [NSObjectProtocol] = []
    private static weak var pendingAccessoryRestoreWindow: NSWindow?
    private static var pendingAccessoryRestoreDeadline: TimeInterval = 0

    static func retain(_ reason: Reason) {
        ensureWindowObservers()
        active.insert(reason)
        recentOrder.removeAll { $0 == reason }
        recentOrder.append(reason)

        if let section = helperSection(for: reason), !fallbackHostReasons.contains(reason) {
            if !DockHelperManager.shared.activate(section) {
                fallbackHostReasons.insert(reason)
            }
        }
        syncHostPresence()
    }

    static func release(_ reason: Reason, closingWindow: NSWindow? = nil) {
        let wasActive = NSApp.isActive
        active.remove(reason)
        fallbackHostReasons.remove(reason)
        recentOrder.removeAll { $0 == reason }

        if let section = helperSection(for: reason) {
            DockHelperManager.shared.deactivate(section)
        }
        syncHostPresence(wasActiveBeforeRelease: wasActive, closingWindow: closingWindow)
    }

    /// Falls back to host-app `.regular` Dock presence if a helper `.app` failed to launch.
    static func handleHelperLaunchFailure(_ section: DockHelperSection) {
        let reason = reason(for: section)
        guard active.contains(reason) else { return }
        fallbackHostReasons.insert(reason)
        syncHostPresence()
    }

    /// Re-evaluates the currently focused/open host-backed window and applies the corresponding Dock icon.
    static func refreshDockIcon() {
        let hostReasons = activeHostReasons
        guard !hostReasons.isEmpty else {
            BrandAssets.applyDockIcon(for: .corvanib)
            return
        }
        BrandAssets.applyDockIcon(for: resolvedDockIconKind(among: hostReasons))
    }

    // MARK: - Helper Mapping & Host Activation Policy

    private static func helperSection(for reason: Reason) -> DockHelperSection? {
        switch reason {
        case .murderMode: .conspiracy
        case .screenshotEditor: .talon
        case .quill: .quill
        case .onboarding, .settings: nil
        }
    }

    private static func reason(for section: DockHelperSection) -> Reason {
        switch section {
        case .conspiracy: .murderMode
        case .talon: .screenshotEditor
        case .quill: .quill
        }
    }

    private static func isHelperBacked(_ reason: Reason) -> Bool {
        guard let section = helperSection(for: reason) else { return false }
        guard !fallbackHostReasons.contains(reason) else { return false }
        return section.isHelperAvailable
    }

    private static var activeHostReasons: Set<Reason> {
        active.filter { !isHelperBacked($0) }
    }

    private static func syncHostPresence(wasActiveBeforeRelease: Bool = false, closingWindow: NSWindow? = nil) {
        let hostReasons = activeHostReasons
        if hostReasons.isEmpty {
            let transitionedFromRegular = NSApp.activationPolicy() != .accessory
            // Identify the frontmost remaining workspace window (Quill, Conspiracy, Talon) BEFORE
            // switching `.regular -> .accessory`: macOS deactivates the app on that transition and
            // would otherwise jump the previous `.regular` app in front of our open workspaces.
            let remainingWorkspace: NSWindow? = (transitionedFromRegular && wasActiveBeforeRelease)
                ? nextVisibleWorkspaceWindow(excluding: closingWindow)
                : nil
            if transitionedFromRegular {
                NSApp.setActivationPolicy(.accessory)
            }
            BrandAssets.applyDockIcon(for: .corvanib)
            if let remainingWorkspace {
                // macOS deactivates the app asynchronously after `.regular -> .accessory` (anywhere
                // from 10 ms to ~200 ms later depending on WindowServer load). Arm an observer guard
                // so whichever tick WindowServer hands activation to the previous `.regular` app,
                // we immediately keep our remaining workspace window focused.
                pendingAccessoryRestoreWindow = remainingWorkspace
                pendingAccessoryRestoreDeadline = ProcessInfo.processInfo.systemUptime + 0.40
                WindowActivation.focus(remainingWorkspace)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak remainingWorkspace] in
                    guard let remainingWorkspace,
                          remainingWorkspace.isVisible,
                          !remainingWorkspace.isMiniaturized else { return }
                    if !(NSApp.isActive && remainingWorkspace.isKeyWindow) {
                        WindowActivation.focus(remainingWorkspace)
                    }
                    MenuBarController.shared.syncClickInterceptor()
                }
            } else {
                pendingAccessoryRestoreWindow = nil
                pendingAccessoryRestoreDeadline = 0
            }
            MenuBarController.shared.syncClickInterceptor()
        } else {
            pendingAccessoryRestoreWindow = nil
            pendingAccessoryRestoreDeadline = 0
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            BrandAssets.applyDockIcon(for: resolvedDockIconKind(among: hostReasons))
            MenuBarController.shared.syncClickInterceptor()
        }
    }

    private static func nextVisibleWorkspaceWindow(excluding closedWindow: NSWindow?) -> NSWindow? {
        for window in NSApp.orderedWindows {
            guard window !== closedWindow,
                  !(window is NSPanel),
                  window.isVisible,
                  !window.isMiniaturized,
                  window.level == .normal,
                  window.styleMask.contains(.titled) else {
                continue
            }
            return window
        }
        return nil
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
        observers.append(
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    restoreWorkspaceAfterAccessoryTransitionIfNeeded()
                }
            }
        )
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard pid != ProcessInfo.processInfo.processIdentifier else { return }
                    restoreWorkspaceAfterAccessoryTransitionIfNeeded()
                }
            }
        )
    }

    private static func restoreWorkspaceAfterAccessoryTransitionIfNeeded() {
        guard let target = pendingAccessoryRestoreWindow else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now <= pendingAccessoryRestoreDeadline else {
            pendingAccessoryRestoreWindow = nil
            pendingAccessoryRestoreDeadline = 0
            return
        }
        // Respect deliberate clicks into another app.
        guard NSEvent.pressedMouseButtons == 0 else {
            pendingAccessoryRestoreWindow = nil
            pendingAccessoryRestoreDeadline = 0
            return
        }
        guard target.isVisible, !target.isMiniaturized else {
            pendingAccessoryRestoreWindow = nil
            pendingAccessoryRestoreDeadline = 0
            return
        }
        pendingAccessoryRestoreWindow = nil
        pendingAccessoryRestoreDeadline = 0
        WindowActivation.focus(target)
        MenuBarController.shared.syncClickInterceptor()
    }

    private static func handleWindowBecameKey(_ window: NSWindow) {
        let hostReasons = activeHostReasons
        guard !hostReasons.isEmpty else { return }
        if let mappedReason = reason(for: window) {
            guard hostReasons.contains(mappedReason) else { return }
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
        let hostReasons = activeHostReasons
        guard !hostReasons.isEmpty else { return }
        BrandAssets.applyDockIcon(for: resolvedDockIconKind(among: hostReasons, excluding: window))
    }

    private static func resolvedDockIconKind(among hostReasons: Set<Reason>, excluding closedWindow: NSWindow? = nil) -> BrandAssets.DockIconKind {
        if let key = NSApp.keyWindow,
           key !== closedWindow,
           key.isVisible,
           !key.isMiniaturized,
           let kind = activeDockIconKind(for: key, among: hostReasons) {
            return kind
        }

        for window in NSApp.orderedWindows where window !== closedWindow && window.isVisible && !window.isMiniaturized {
            if let kind = activeDockIconKind(for: window, among: hostReasons) {
                return kind
            }
        }

        if let latest = recentOrder.last(where: { hostReasons.contains($0) }) {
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

    private static func activeDockIconKind(for window: NSWindow, among hostReasons: Set<Reason>) -> BrandAssets.DockIconKind? {
        if let mappedReason = reason(for: window) {
            guard hostReasons.contains(mappedReason) else { return nil }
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

/// Centralized window activation and key-focus helper using macOS 14+ cooperative activation.
/// Avoids `.activateAllWindows` (which re-stacks unrelated Corvanib workspaces) and avoids
/// `orderFrontRegardless()` (which leaves windows visually on top in an unactivated non-key state).
@MainActor
enum WindowActivation {
    static func focus(_ window: NSWindow, from sourceApp: NSRunningApplication? = nil) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        activateApplication(from: sourceApp)
        window.makeKeyAndOrderFront(nil)

        // Verify on the next runloop turn in case an asynchronous transition (such as MenuBarExtra
        // dismissal or cooperative Dock-helper handoff) raced with initial activation.
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible, !(window.isKeyWindow && NSApp.isActive) else { return }
            activateApplication(from: sourceApp)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private static func activateApplication(from sourceApp: NSRunningApplication?) {
        if let sourceApp, !sourceApp.isTerminated {
            if NSRunningApplication.current.activate(from: sourceApp, options: []) {
                return
            }
        }
        // Cooperative `NSApp.activate()` is ignored when Corvanib is `.accessory` and another app
        // is frontmost (e.g. launching Quill/Conspiracy from the non-activating menu bar, Floating
        // Pill, or a global hotkey), which can leave a window visible on top in a non-key state.
        NSApp.activate(ignoringOtherApps: true)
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
            window.titlebarAppearsTransparent = false
            window.titlebarSeparatorStyle = .none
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
        if let window {
            WindowActivation.focus(window)
        }
    }

    func close() {
        controller?.stopMicrophoneMeter()
        guard let window else { return }
        let wasVisible = window.isVisible
        if wasVisible {
            window.orderOut(nil)
            DockPresence.release(.onboarding, closingWindow: window)
        }
        teardownWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        controller?.stopMicrophoneMeter()
        let closing = notification.object as? NSWindow ?? window
        if controller?.showOnboarding == true {
            controller?.showOnboarding = false
            DockPresence.release(.onboarding, closingWindow: closing)
        }
        if let closing {
            teardownWindow(closing)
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
}
