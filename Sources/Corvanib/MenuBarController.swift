import AppKit
import Combine
import CorvanibCore
import os
import SwiftUI

/// Borderless non-activating panel used for Corvanib's menu bar popover and history flyout.
/// Sits cleanly above all windows (including Quill, Conspiracy, and external apps) without
/// ever stealing key focus or deactivating Corvanib on dismissal.
final class MenuBarPopoverPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class MenuBarHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Manages Corvanib's macOS menu bar item (`NSStatusItem`) and its non-activating Liquid Glass
/// popover panel. Replaces SwiftUI's `.window`-styled `MenuBarExtra`, whose key-stealing window
/// unfocused Quill/Conspiracy on open, deactivated `.accessory` windows on close, and left the
/// menu bar icon stuck highlighted when dismissed via `orderOut(nil)`.
@MainActor
final class MenuBarController: NSObject {
    static let shared = MenuBarController()

    private static let popoverWidth: CGFloat = 340
    private static let cornerRadius: CGFloat = 16
    private static let menuBarGap: CGFloat = 6
    private static let screenMargin: CGFloat = 8

    private weak var controller: AppController?
    private weak var updates: UpdateController?

    private var statusItem: NSStatusItem?
    private var panel: MenuBarPopoverPanel?
    private var glassView: NSGlassEffectView?
    private var hostingView: MenuBarHostingView<MenuContent>?
    private var measuredContentHeight: CGFloat = 0

    private var cancellables: Set<AnyCancellable> = []
    private var dismissalMonitors: [Any] = []
    private var spaceObserver: NSObjectProtocol?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var statusWindowObservers: [NSObjectProtocol] = []
    private var clickInterceptor: StatusItemClickInterceptor?

    /// Anchor rect (in AppKit screen coordinates) for the currently open popover, preserved across
    /// dynamic height updates when opened via an intercepted click on a secondary display.
    private var activeAnchorRect: NSRect?
    private var hasPrewarmedPanel = false

    /// Fallback tracker for a Corvanib workspace window (Quill, Conspiracy, Talon, etc.) that was
    /// active right before macOS WindowServer activated the menu-bar-owning `.regular` app on a
    /// menu bar click (used if the event tap is unavailable, e.g. before Accessibility is granted).
    private weak var lastMenuBarResignedWindow: NSWindow?
    private var lastMenuBarResignedUptime: TimeInterval = 0

    private(set) var isPresented: Bool = false

    private override init() {
        super.init()
    }

    var popoverWindow: NSWindow? {
        panel
    }

    func start(controller: AppController, updates: UpdateController) {
        self.controller = controller
        self.updates = updates

        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = item.button {
                button.target = self
                button.action = #selector(handleStatusButtonClick(_:))
                button.sendAction(on: [.leftMouseDown, .rightMouseDown])
                button.setAccessibilityIdentifier("corvanib-menubar-item")
                button.imagePosition = .imageOnly
                #if DEBUG
                button.toolTip = "Corvanib (dev)"
                #endif
            }
            statusItem = item
        }

        ensurePanel()
        updateStatusItemAppearance()
        bindController(controller)
        installLifecycleObservers()
        installStatusWindowObservers()
        ensureClickInterceptor()
        syncClickInterceptor()
        prewarmPanelIfNeeded()
    }

    private func ensureClickInterceptor() {
        guard clickInterceptor == nil else { return }
        clickInterceptor = StatusItemClickInterceptor { [weak self] anchorRect in
            Task { @MainActor [weak self] in
                self?.toggle(anchorRect: anchorRect)
            }
        }
    }

    private func installStatusWindowObservers() {
        for token in statusWindowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        statusWindowObservers.removeAll()
        guard let buttonWindow = statusItem?.button?.window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            statusWindowObservers.append(
                center.addObserver(forName: name, object: buttonWindow, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.syncClickInterceptor()
                    }
                }
            )
        }
    }

    private func installLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        lifecycleObservers.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncClickInterceptor()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: NSApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recordWorkspaceWindowBeforeResign()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncClickInterceptor()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncClickInterceptor()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.syncClickInterceptor()
                }
            }
        )
        lifecycleObservers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncClickInterceptor()
                }
            }
        )
        lifecycleObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let activatedPID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard let self, activatedPID != ProcessInfo.processInfo.processIdentifier else { return }
                    self.recordWorkspaceWindowBeforeResign()
                }
            }
        )
    }

    func syncClickInterceptor() {
        if statusWindowObservers.isEmpty, statusItem?.button?.window != nil {
            installStatusWindowObservers()
        }
        guard let clickInterceptor else { return }
        // Only intercept status-item clicks when Corvanib is active as an `.accessory` app with a
        // visible workspace window (Quill, Conspiracy, Talon). In `.regular` mode Corvanib already
        // owns the menu bar, and when another app is active we leave the tap completely disabled.
        guard NSApp.isActive,
              NSApp.activationPolicy() == .accessory,
              activePreservableWorkspaceWindow() != nil else {
            clickInterceptor.update(enabled: false, targets: [])
            return
        }
        let targets = computeStatusItemHitTargets()
        clickInterceptor.update(enabled: !targets.isEmpty, targets: targets)
    }

    private func computeStatusItemHitTargets() -> [StatusItemHitTarget] {
        guard let buttonRect = statusButtonScreenRect(),
              let primaryScreen = NSScreen.screens.first else {
            return []
        }
        let primaryHeight = primaryScreen.frame.height
        let center = NSPoint(x: buttonRect.midX, y: buttonRect.midY)
        let ownerScreen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? primaryScreen
        let rightOffset = ownerScreen.frame.maxX - buttonRect.maxX
        let topOffset = ownerScreen.frame.maxY - buttonRect.maxY
        let width = buttonRect.width
        let height = buttonRect.height
        let barHeight = max(NSStatusBar.system.thickness, ownerScreen.frame.maxY - ownerScreen.visibleFrame.maxY, height)

        let screensToCover: [NSScreen] = NSScreen.screensHaveSeparateSpaces ? NSScreen.screens : [ownerScreen]
        return screensToCover.map { screen in
            let screenBarHeight = max(barHeight, screen.frame.maxY - screen.visibleFrame.maxY)
            let appKitAnchor: NSRect
            if screen === ownerScreen {
                appKitAnchor = buttonRect
            } else {
                let x = screen.frame.maxX - rightOffset - width
                let y = screen.frame.maxY - topOffset - height
                appKitAnchor = NSRect(x: x, y: y, width: width, height: height)
            }
            // Cover the full menu-bar band above/below the status item so clicks at y=0 (top edge
            // of the display) over the icon are intercepted cleanly too.
            let hitAppKit = NSRect(
                x: appKitAnchor.minX - 1,
                y: screen.frame.maxY - screenBarHeight - 2,
                width: appKitAnchor.width + 2,
                height: screenBarHeight + 4
            )
            let cgRect = CGRect(
                x: hitAppKit.minX,
                y: primaryHeight - hitAppKit.maxY,
                width: hitAppKit.width,
                height: hitAppKit.height
            )
            return StatusItemHitTarget(cgRect: cgRect, appKitAnchorRect: appKitAnchor)
        }
    }

    private func recordWorkspaceWindowBeforeResign() {
        guard NSApp.isActive, let window = activePreservableWorkspaceWindow() else {
            return
        }
        if isPointInAnyMenuBar(NSEvent.mouseLocation) {
            lastMenuBarResignedWindow = window
            lastMenuBarResignedUptime = ProcessInfo.processInfo.systemUptime
        } else {
            lastMenuBarResignedWindow = nil
            lastMenuBarResignedUptime = 0
        }
    }

    private func activePreservableWorkspaceWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, isPreservableWorkspaceWindow(key) {
            return key
        }
        if let main = NSApp.mainWindow, isPreservableWorkspaceWindow(main) {
            return main
        }
        return nil
    }

    private func isPreservableWorkspaceWindow(_ window: NSWindow) -> Bool {
        guard window !== panel,
              !(window is NSPanel),
              window.isVisible,
              !window.isMiniaturized,
              window.level == .normal,
              window.styleMask.contains(.titled) else {
            return false
        }
        return true
    }

    private func isPointInAnyMenuBar(_ point: NSPoint) -> Bool {
        if let buttonRect = statusButtonScreenRect(), buttonRect.insetBy(dx: -8, dy: -8).contains(point) {
            return true
        }
        let minBarHeight = max(NSStatusBar.system.thickness, 24) + 14
        return NSScreen.screens.contains { screen in
            guard point.x >= screen.frame.minX && point.x <= screen.frame.maxX else { return false }
            let barBottom = min(screen.visibleFrame.maxY, screen.frame.maxY - minBarHeight)
            return point.y >= barBottom && point.y <= screen.frame.maxY + 4
        }
    }

    private func resolveWorkspaceWindowToPreserve() -> NSWindow? {
        if NSApp.isActive, let active = activePreservableWorkspaceWindow() {
            lastMenuBarResignedWindow = nil
            lastMenuBarResignedUptime = 0
            return active
        }
        let age = ProcessInfo.processInfo.systemUptime - lastMenuBarResignedUptime
        let candidate = lastMenuBarResignedWindow
        lastMenuBarResignedWindow = nil
        lastMenuBarResignedUptime = 0
        guard age >= 0 && age <= 0.45,
              let candidate,
              isPreservableWorkspaceWindow(candidate) else {
            return nil
        }
        return candidate
    }

    private func restorePreservedWorkspaceWindow(_ window: NSWindow) {
        guard isPreservableWorkspaceWindow(window) else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if isPresented, let panel {
            panel.orderFrontRegardless()
        }
        // Re-verify after WindowServer's menu-bar click activation & mouseUp tracking settle.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isPreservableWorkspaceWindow(window) else { return }
            if !(NSApp.isActive && window.isKeyWindow) {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            if self.isPresented, let panel = self.panel {
                panel.orderFrontRegardless()
            }
        }
    }

    func toggle(anchorRect: NSRect? = nil) {
        if isPresented {
            dismiss()
        } else {
            show(anchorRect: anchorRect)
        }
    }

    func show(anchorRect: NSRect? = nil) {
        ensurePanel()
        guard let panel else { return }

        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        activeAnchorRect = anchorRect ?? statusButtonScreenRect()
        if let hostingView {
            hostingView.invalidateIntrinsicContentSize()
            hostingView.layoutSubtreeIfNeeded()
            let fitted = ceil(hostingView.fittingSize.height)
            if fitted > 0 {
                measuredContentHeight = fitted
            }
        }
        updatePanelGeometry(animated: false, anchorRect: activeAnchorRect)
        isPresented = true
        panel.orderFrontRegardless()
        syncStatusButtonHighlight()
        installDismissalMonitors()
    }

    func dismiss() {
        HistoryFlyoutPresenter.shared.dismiss()
        removeDismissalMonitors()
        activeAnchorRect = nil
        if isPresented || panel?.isVisible == true {
            isPresented = false
            panel?.orderOut(nil)
        }
        syncStatusButtonHighlight()
    }

    func updateContentHeight(_ height: CGFloat) {
        guard height > 0 else { return }
        let rounded = ceil(height)
        guard abs(rounded - measuredContentHeight) > 0.5 else { return }
        measuredContentHeight = rounded
        guard isPresented else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            self.updatePanelGeometry(animated: false, anchorRect: self.activeAnchorRect)
        }
    }

    // MARK: - Status Item

    private var lastStatusBarRecordingState: Bool?

    private func bindController(_ controller: AppController) {
        cancellables.removeAll()
        lastStatusBarRecordingState = nil
        controller.$status
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusItemAppearance()
            }
            .store(in: &cancellables)
        Publishers.Merge3(
            controller.$conspiracyEnabled.dropFirst(),
            controller.$talonEnabled.dropFirst(),
            controller.$quillEnabled.dropFirst()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.measuredContentHeight = 0
            guard self.isPresented else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPresented else { return }
                self.updatePanelGeometry(animated: false, anchorRect: self.activeAnchorRect)
            }
        }
        .store(in: &cancellables)
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button, let controller else { return }
        let recording = controller.status == .listening
        if lastStatusBarRecordingState != recording {
            lastStatusBarRecordingState = recording
            button.image = BrandAssets.menuBarImage(recording: recording)
        }
        button.setAccessibilityLabel(controller.menuTitle)
    }

    @objc private func handleStatusButtonClick(_ sender: Any?) {
        let windowToPreserve = resolveWorkspaceWindowToPreserve()
        toggle()
        if let windowToPreserve {
            restorePreservedWorkspaceWindow(windowToPreserve)
        }
    }

    private func syncStatusButtonHighlight() {
        guard let button = statusItem?.button else { return }
        let active = isPresented
        button.highlight(active)
        // Re-apply after the mouseDown/mouseUp tracking cycle completes so AppKit's cell
        // neither clears our active highlight on mouseUp nor leaves a stale highlight on dismiss.
        DispatchQueue.main.async { [weak self, weak button] in
            guard let self, let button else { return }
            button.highlight(self.isPresented)
        }
    }

    private func statusButtonScreenRect() -> NSRect? {
        guard let button = statusItem?.button, let buttonWindow = button.window else { return nil }
        let inWindow = button.convert(button.bounds, to: nil)
        return buttonWindow.convertToScreen(inWindow)
    }

    // MARK: - Panel Construction & Layout

    private func ensurePanel() {
        guard panel == nil, let controller, let updates else { return }

        let initialRect = NSRect(x: 0, y: 0, width: Self.popoverWidth, height: 420)
        let panel = MenuBarPopoverPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("corvanib-menubar-popover")
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true
        panel.worksWhenModal = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let rootView = MenuContent(controller: controller, updates: updates)
        let hosting = MenuBarHostingView(rootView: rootView)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.frame = initialRect
        hosting.autoresizingMask = [.width, .height]

        let glass = NSGlassEffectView(frame: initialRect)
        glass.autoresizingMask = [.width, .height]
        glass.cornerRadius = Self.cornerRadius
        glass.tintColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 18 / 255, green: 18 / 255, blue: 22 / 255, alpha: 0.42)
                : NSColor(red: 250 / 255, green: 249 / 255, blue: 247 / 255, alpha: 0.50)
        }
        glass.contentView = hosting
        panel.contentView = glass

        self.panel = panel
        self.glassView = glass
        self.hostingView = hosting
        controller.menuBarWindow = panel

        // Trigger initial layout so MenuContent's @Environment(\.openSettings) wires up immediately.
        hosting.layoutSubtreeIfNeeded()
    }

    /// Invisibly displays the panel for a single runloop turn at startup so `NSGlassEffectView`'s
    /// backdrop/shadow pipeline and SwiftUI's hover tracking areas are warm before the first click.
    private func prewarmPanelIfNeeded() {
        guard !hasPrewarmedPanel, let panel, let hostingView else { return }
        hasPrewarmedPanel = true
        updatePanelGeometry(animated: false)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel else { return }
            if !self.isPresented {
                panel.orderOut(nil)
            }
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1
        }
    }

    private func updatePanelGeometry(animated: Bool, anchorRect: NSRect? = nil) {
        guard let panel, let hostingView else { return }

        let buttonRect = anchorRect ?? statusButtonScreenRect()
        let anchorPoint = buttonRect.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorPoint) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rawHeight: CGFloat
        if measuredContentHeight > 0 {
            rawHeight = measuredContentHeight
        } else {
            hostingView.invalidateIntrinsicContentSize()
            hostingView.layoutSubtreeIfNeeded()
            rawHeight = max(120, ceil(hostingView.fittingSize.height))
        }

        let topY: CGFloat
        if let buttonRect {
            topY = min(buttonRect.minY - Self.menuBarGap, visibleFrame.maxY - Self.menuBarGap)
        } else if isPresented {
            topY = panel.frame.maxY
        } else {
            topY = visibleFrame.maxY - Self.menuBarGap
        }

        let maxHeight = max(160, topY - (visibleFrame.minY + Self.screenMargin))
        let targetHeight = min(ceil(rawHeight), floor(maxHeight))

        let desiredX: CGFloat
        if let buttonRect {
            // Match macOS menu bar popovers: center under status item, clamped cleanly to screen edges.
            desiredX = round(buttonRect.midX - Self.popoverWidth / 2)
        } else if isPresented {
            desiredX = panel.frame.minX
        } else {
            desiredX = visibleFrame.maxX - Self.popoverWidth - Self.screenMargin
        }

        let minX = visibleFrame.minX + Self.screenMargin
        let maxX = max(minX, visibleFrame.maxX - Self.popoverWidth - Self.screenMargin)
        let clampedX = min(max(desiredX, minX), maxX)
        let originY = round(topY - targetHeight)

        let targetFrame = NSRect(x: clampedX, y: originY, width: Self.popoverWidth, height: targetHeight)
        let contentBounds = NSRect(origin: .zero, size: targetFrame.size)
        let panelChanged = abs(panel.frame.origin.x - targetFrame.origin.x) > 0.5
            || abs(panel.frame.origin.y - targetFrame.origin.y) > 0.5
            || abs(panel.frame.width - targetFrame.width) > 0.5
            || abs(panel.frame.height - targetFrame.height) > 0.5
        let glassChanged = glassView.map {
            abs($0.frame.origin.x - contentBounds.origin.x) > 0.5
                || abs($0.frame.origin.y - contentBounds.origin.y) > 0.5
                || abs($0.frame.width - contentBounds.width) > 0.5
                || abs($0.frame.height - contentBounds.height) > 0.5
        } ?? false
        let hostingChanged = abs(hostingView.frame.origin.x - contentBounds.origin.x) > 0.5
            || abs(hostingView.frame.origin.y - contentBounds.origin.y) > 0.5
            || abs(hostingView.frame.width - contentBounds.width) > 0.5
            || abs(hostingView.frame.height - contentBounds.height) > 0.5
        if panelChanged || glassChanged || hostingChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            panel.setFrame(targetFrame, display: true, animate: animated)
            glassView?.frame = contentBounds
            hostingView.frame = contentBounds
            glassView?.layoutSubtreeIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            CATransaction.commit()
            panel.invalidateShadow()
        }
    }

    // MARK: - Outside-Click & Escape Dismissal

    private func installDismissalMonitors() {
        removeDismissalMonitors()

        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: mouseMask, handler: { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleOutsideMouseDown()
            }
        }) {
            dismissalMonitors.append(globalMouse)
        }

        if let localMouse = NSEvent.addLocalMonitorForEvents(matching: mouseMask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleOutsideMouseDown()
            }
            return event
        }) {
            dismissalMonitors.append(localMouse)
        }

        // Keep button highlight accurate after mouseUp completes on the status item.
        if let localMouseUp = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp], handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                self.syncStatusButtonHighlight()
            }
            return event
        }) {
            dismissalMonitors.append(localMouseUp)
        }

        if let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor [weak self] in
                self?.dismiss()
            }
        }) {
            dismissalMonitors.append(globalKey)
        }

        if let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isPresented else { return false }
                self.dismiss()
                return true
            }
            return handled ? nil : event
        }) {
            dismissalMonitors.append(localKey)
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss()
            }
        }
    }

    private func removeDismissalMonitors() {
        for monitor in dismissalMonitors {
            NSEvent.removeMonitor(monitor)
        }
        dismissalMonitors.removeAll()
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
    }

    private func handleOutsideMouseDown() {
        guard isPresented, let panel else { return }
        let screenPoint = NSEvent.mouseLocation

        if panel.frame.contains(screenPoint) {
            return
        }
        if let buttonRect = statusButtonScreenRect(), buttonRect.contains(screenPoint) {
            return
        }
        if let activeAnchorRect, activeAnchorRect.insetBy(dx: -2, dy: -6).contains(screenPoint) {
            return
        }
        if HistoryFlyoutPresenter.shared.contains(screenPoint: screenPoint) {
            return
        }
        // Keep the popover open while interacting with an open NSMenu dropdown (e.g., Talon mode menu).
        let clickedOpenPopupMenu = NSApp.windows.contains { window in
            window.isVisible
                && window !== panel
                && window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                && window.frame.contains(screenPoint)
        }
        if clickedOpenPopupMenu {
            return
        }

        dismiss()
    }
}

// MARK: - Non-Activating History Flyout Panel

/// Presents the "Recent Dictations" flyout in a sibling non-activating Liquid Glass panel beside
/// the menu bar popover so hovering or clicking history items never steals focus from open apps.
@MainActor
final class HistoryFlyoutPresenter {
    static let shared = HistoryFlyoutPresenter()

    private static let width: CGFloat = 300
    private static let cornerRadius: CGFloat = 14
    private static let anchorGap: CGFloat = 8
    private static let screenMargin: CGFloat = 8

    private var panel: MenuBarPopoverPanel?
    private var onHoverChange: ((Bool) -> Void)?

    private init() {}

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func contains(screenPoint: NSPoint) -> Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(screenPoint)
    }

    func show<Content: View>(
        anchorView: NSView,
        content: Content,
        onHoverChange: @escaping (Bool) -> Void
    ) {
        guard let anchorWindow = anchorView.window, anchorWindow.isVisible else {
            dismiss()
            return
        }
        self.onHoverChange = onHoverChange

        let rowInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let rowScreen = anchorWindow.convertToScreen(rowInWindow)

        let hosting = MenuBarHostingView(rootView: content)
        hosting.sizingOptions = []
        let fitting = hosting.fittingSize
        let size = NSSize(
            width: max(Self.width, ceil(fitting.width)),
            height: max(60, min(380, ceil(fitting.height)))
        )

        let screen = anchorWindow.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: rowScreen.midX, y: rowScreen.midY)) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Prefer opening to the leading (left) side of the menu bar popover; flip to trailing if cramped.
        let parentFrame = anchorWindow.frame
        let leadingX = parentFrame.minX - Self.anchorGap - size.width
        let trailingX = parentFrame.maxX + Self.anchorGap
        let targetX: CGFloat
        if leadingX >= visibleFrame.minX + Self.screenMargin {
            targetX = leadingX
        } else if trailingX + size.width <= visibleFrame.maxX - Self.screenMargin {
            targetX = trailingX
        } else {
            let maxX = max(visibleFrame.minX + Self.screenMargin, visibleFrame.maxX - Self.screenMargin - size.width)
            targetX = min(max(leadingX, visibleFrame.minX + Self.screenMargin), maxX)
        }

        let desiredTopY = rowScreen.maxY + 8
        let rawY = desiredTopY - size.height
        let maxY = max(visibleFrame.minY + Self.screenMargin, visibleFrame.maxY - Self.screenMargin - size.height)
        let clampedY = min(max(rawY, visibleFrame.minY + Self.screenMargin), maxY)
        let frame = NSRect(x: round(targetX), y: round(clampedY), width: size.width, height: size.height)

        let panel = ensurePanel(initialRect: frame)
        panel.appearance = anchorWindow.effectiveAppearance
        hosting.appearance = anchorWindow.effectiveAppearance
        hosting.frame = NSRect(origin: .zero, size: frame.size)

        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: frame.size))
        glass.cornerRadius = Self.cornerRadius
        glass.tintColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 18 / 255, green: 18 / 255, blue: 22 / 255, alpha: 0.48)
                : NSColor(red: 250 / 255, green: 249 / 255, blue: 247 / 255, alpha: 0.56)
        }
        glass.contentView = hosting
        panel.contentView = glass
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }

    func dismiss() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        }
        panel.contentView = nil
        onHoverChange?(false)
        onHoverChange = nil
    }

    private func ensurePanel(initialRect: NSRect) -> MenuBarPopoverPanel {
        if let panel { return panel }
        let created = MenuBarPopoverPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.identifier = NSUserInterfaceItemIdentifier("corvanib.menubar.history")
        created.isFloatingPanel = true
        created.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.acceptsMouseMovedEvents = true
        created.worksWhenModal = true
        created.becomesKeyOnlyIfNeeded = false
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.animationBehavior = .none
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel = created
        return created
    }
}

// MARK: - Zero-Flash Active Workspace Status Item Click Interceptor

private struct StatusItemHitTarget: Sendable {
    let cgRect: CGRect
    let appKitAnchorRect: NSRect
}

/// Intercepts left/right clicks on Corvanib's `NSStatusItem` ONLY while Corvanib is active as an
/// `.accessory` app with a visible workspace window (Quill, Conspiracy, Talon).
///
/// Consuming the click in a session `CGEventTap` before WindowServer processes it as a menu-bar
/// hit prevents macOS from briefly activating the background `.regular` `menuBarOwningApplication`
/// (which would otherwise flash another app over Quill/Conspiracy for 1–2 frames before our
/// `NSStatusItem` action could re-activate Corvanib). When Corvanib is not active or is `.regular`,
/// the tap stays completely disabled with zero overhead.
private final class StatusItemClickInterceptor: @unchecked Sendable {
    private struct State: Sendable {
        var isEnabled = false
        var targets: [StatusItemHitTarget] = []
        var swallowedButton: Int?
        nonisolated(unsafe) var tap: CFMachPort?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let onInterceptedClick: @Sendable (NSRect) -> Void
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var tapStoppedSemaphore: DispatchSemaphore?

    init(onInterceptedClick: @escaping @Sendable (NSRect) -> Void) {
        self.onInterceptedClick = onInterceptedClick
    }

    deinit {
        stopTap()
    }

    func update(enabled: Bool, targets: [StatusItemHitTarget]) {
        if enabled && tapThread == nil {
            _ = startTap()
        }
        let tap = stateLock.withLock { state -> CFMachPort? in
            state.isEnabled = enabled
            state.targets = targets
            if !enabled {
                state.swallowedButton = nil
            }
            return state.tap
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: enabled)
            if let rl = tapRunLoop {
                CFRunLoopWakeUp(rl)
            }
        }
    }

    private func startTap() -> Bool {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: statusItemClickTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        let ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let runLoopBox = OSAllocatedUnfairLock<CFRunLoop?>(initialState: nil)

        stateLock.withLock { $0.tap = tap }

        let thread = Thread {
            let rl = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(rl, source, .commonModes)
            runLoopBox.withLock { $0 = rl }
            ready.signal()

            CFRunLoopRun()

            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
            stopped.signal()
        }
        thread.name = "com.corvanib.menubar-click-tap"
        thread.qualityOfService = .userInteractive
        thread.start()

        ready.wait()
        guard let rl = runLoopBox.withLock({ $0 }) else {
            stateLock.withLock { $0.tap = nil }
            CFMachPortInvalidate(tap)
            return false
        }

        self.tapRunLoop = rl
        self.tapThread = thread
        self.tapStoppedSemaphore = stopped
        return true
    }

    private func stopTap() {
        let tap = stateLock.withLock { state -> CFMachPort? in
            state.isEnabled = false
            state.targets = []
            state.swallowedButton = nil
            let existing = state.tap
            state.tap = nil
            return existing
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl = tapRunLoop {
            CFRunLoopStop(rl)
            tapStoppedSemaphore?.wait()
        }
        tapRunLoop = nil
        tapThread = nil
        tapStoppedSemaphore = nil
    }

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let (tap, enabled) = stateLock.withLock { ($0.tap, $0.isEnabled) }
            if let tap, enabled {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .leftMouseDown, .rightMouseDown:
            // Allow ⌘-drag rearranging of macOS menu bar items.
            if event.flags.contains(.maskCommand) {
                return Unmanaged.passUnretained(event)
            }
            let location = event.location
            let button = (type == .leftMouseDown) ? 0 : 1
            let matchedAnchor: NSRect? = stateLock.withLock { state in
                guard state.isEnabled else { return nil }
                guard let hit = state.targets.first(where: { $0.cgRect.contains(location) }) else {
                    return nil
                }
                state.swallowedButton = button
                return hit.appKitAnchorRect
            }
            if let matchedAnchor {
                onInterceptedClick(matchedAnchor)
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp, .rightMouseUp:
            let button = (type == .leftMouseUp) ? 0 : 1
            let shouldSwallow = stateLock.withLock { state -> Bool in
                guard state.swallowedButton == button else { return false }
                state.swallowedButton = nil
                return true
            }
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

private func statusItemClickTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let interceptor = Unmanaged<StatusItemClickInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
    return interceptor.handleTapEvent(type: type, event: event)
}
