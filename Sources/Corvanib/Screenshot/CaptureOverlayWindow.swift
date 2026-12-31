import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

// MARK: - Overlay Outcome & Shared State

enum CaptureOverlayOutcome {
    case region(CGRect, NSScreen)
    case window(CaptureWindowCandidate)
    case scrolling(CGRect, NSScreen)
    case fullScreen(NSScreen)
    case cancelled
}

@MainActor
final class CaptureOverlayHUDModel: ObservableObject {
    @Published var mode: ScreenshotCaptureMode
    @Published var isDragging = false

    init(mode: ScreenshotCaptureMode) {
        self.mode = mode
    }
}

// MARK: - Multi-Monitor Overlay Session

@MainActor
final class CaptureOverlaySession {
    private let hudModel: CaptureOverlayHUDModel
    private let windowCandidates: [CaptureWindowCandidate]
    private var frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot]
    private var onOverlayPresented: (@MainActor () -> Void)?
    private var onFinish: ((CaptureOverlayOutcome) -> Void)?

    private var entries: [ScreenOverlayEntry] = []
    private var activeScreenID: CGDirectDisplayID?
    private var dragOriginGlobal: NSPoint?
    private var dragCurrentGlobal: NSPoint?
    private var dragScreen: NSScreen?
    private var hoveredWindow: CaptureWindowCandidate?

    private var localEventMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var isTornDown = false

    private struct ScreenOverlayEntry {
        let screen: NSScreen
        let displayID: CGDirectDisplayID?
        let panel: CaptureOverlayPanel
        let canvas: CaptureCanvasView
        let hudHost: CaptureHUDHostingView<CaptureModeHUDView>
    }

    init(
        initialMode: ScreenshotCaptureMode,
        windowCandidates: [CaptureWindowCandidate],
        frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot] = [:],
        onOverlayPresented: (@MainActor () -> Void)? = nil,
        onFinish: @escaping (CaptureOverlayOutcome) -> Void
    ) {
        let normalizedMode: ScreenshotCaptureMode = (initialMode == .fullScreen) ? .region : initialMode
        self.hudModel = CaptureOverlayHUDModel(mode: normalizedMode)
        self.windowCandidates = windowCandidates
        self.frozenDisplays = frozenDisplays
        self.onOverlayPresented = onOverlayPresented
        self.onFinish = onFinish
    }

    deinit {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
        }
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
    }

    func present() {
        guard !isTornDown else { return }

        let initialMouse = NSEvent.mouseLocation
        let initialScreen = ScreenshotGeometry.screen(containing: initialMouse)
        activeScreenID = initialScreen.flatMap(ScreenshotGeometry.displayID(for:))

        for screen in NSScreen.screens {
            let entry = makeOverlayEntry(for: screen)
            entries.append(entry)
        }

        guard !entries.isEmpty else {
            finish(with: .cancelled)
            return
        }

        installEventMonitor()
        observeScreenChanges()

        if hudModel.mode == .window {
            hoveredWindow = hitTestWindow(at: initialMouse)
        }

        syncAllCanvases()

        // Render and order every frozen overlay panel front BEFORE activating Corvanib so
        // open menus, popovers, dropdowns, and tooltips stay visually frozen without flashing away.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let keyEntry = entries.first { $0.displayID == activeScreenID } ?? entries.first
        for entry in entries {
            entry.panel.displayIfNeeded()
        }
        for entry in entries where entry.panel !== keyEntry?.panel {
            entry.panel.orderFrontRegardless()
        }
        if let key = keyEntry {
            key.panel.orderFrontRegardless()
        }
        CATransaction.commit()
        CATransaction.flush()
        frozenDisplays.removeAll()

        let presentedCallback = onOverlayPresented
        onOverlayPresented = nil
        presentedCallback?()

        // Force-activate so our borderless panel reliably becomes key and receives Space/Esc/F/Return
        // even when Corvanib is `.accessory` and another app was frontmost (e.g. via global shortcut).
        // Cooperative `NSApp.activate()` is ignored by macOS 14+ when another app is active.
        activateOverlayPanel(keyEntry)

        applyCursor(for: initialMouse)
    }

    private func activateOverlayPanel(_ entry: ScreenOverlayEntry?) {
        NSApp.activate(ignoringOtherApps: true)
        guard let entry else { return }
        entry.panel.makeKeyAndOrderFront(nil)
        entry.panel.makeFirstResponder(entry.canvas)

        // Verify on the next runloop turn and shortly after in case an asynchronous transition
        // (such as menu bar dismissal or activation handoff) raced with initial focus.
        let verifyFocus: @MainActor () -> Void = { [weak self, weak panel = entry.panel, weak canvas = entry.canvas] in
            guard let self, !self.isTornDown, let panel, panel.isVisible else { return }
            if !(panel.isKeyWindow && NSApp.isActive) {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
            if let canvas, panel.firstResponder !== canvas {
                panel.makeFirstResponder(canvas)
            }
        }
        DispatchQueue.main.async(execute: verifyFocus)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: verifyFocus)
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }

        frozenDisplays.removeAll()
        onOverlayPresented = nil

        for entry in entries {
            entry.panel.onKeyDown = nil
            entry.panel.onCancel = nil
            entry.panel.orderOut(nil)
            entry.panel.contentView = nil
            entry.panel.close()
        }
        entries.removeAll()

        NSCursor.arrow.set()
    }

    // MARK: - Panel Construction

    private func makeOverlayEntry(for screen: NSScreen) -> ScreenOverlayEntry {
        let displayID = ScreenshotGeometry.displayID(for: screen)
        let panel = CaptureOverlayPanel(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.setFrame(screen.frame, display: false)
        panel.identifier = NSUserInterfaceItemIdentifier("talon-capture-overlay")
        panel.title = "Talon Capture Overlay"
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // Suppress macOS's default window zoom-in animation so the frozen display appears
        // instantaneously on a single frame without jumping.
        panel.animationBehavior = .none
        // Belt-and-suspenders exclusion so WindowServer never composites the overlay into captures.
        panel.sharingType = .none

        panel.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event)
        }
        panel.onCancel = { [weak self] in
            self?.finish(with: .cancelled)
        }

        let rootBounds = NSRect(origin: .zero, size: screen.frame.size)
        let canvas = CaptureCanvasView(frame: rootBounds, screen: screen)
        canvas.autoresizingMask = [.width, .height]
        canvas.onMouseMoved = { [weak self] globalPoint in
            self?.handleMouseMoved(at: globalPoint, on: screen)
        }
        canvas.onMouseDown = { [weak self] globalPoint in
            self?.handleMouseDown(at: globalPoint, on: screen)
        }
        canvas.onMouseDragged = { [weak self] globalPoint in
            self?.handleMouseDragged(to: globalPoint)
        }
        canvas.onMouseUp = { [weak self] globalPoint in
            self?.handleMouseUp(at: globalPoint)
        }
        canvas.onRightClick = { [weak self] in
            self?.finish(with: .cancelled)
        }
        canvas.onCursorUpdate = { [weak self] in
            self?.applyCursor(for: NSEvent.mouseLocation)
        }

        let hudView = CaptureModeHUDView(
            model: hudModel,
            onSelectMode: { [weak self] mode in
                self?.switchMode(to: mode)
            },
            onCaptureFullScreen: { [weak self] in
                self?.triggerFullScreenCapture()
            },
            onCancel: { [weak self] in
                self?.finish(with: .cancelled)
            }
        )
        let hudHost = CaptureHUDHostingView(rootView: hudView)
        hudHost.translatesAutoresizingMaskIntoConstraints = true
        let fitting = hudHost.fittingSize
        hudHost.frame = Self.hudFrame(for: fitting, on: screen)
        canvas.hudView = hudHost
        canvas.addSubview(hudHost)

        let frozenSnapshot: FrozenDisplaySnapshot? = {
            if let displayID, let exact = frozenDisplays[displayID] {
                return exact
            }
            return frozenDisplays.values.first { $0.screenFrame.equalTo(screen.frame) }
        }()

        if let frozenSnapshot {
            let container = NSView(frame: rootBounds)
            container.wantsLayer = true
            let backdrop = CaptureBackdropView(
                frame: rootBounds,
                image: frozenSnapshot.image,
                scale: frozenSnapshot.displayScale
            )
            backdrop.autoresizingMask = [.width, .height]
            container.addSubview(backdrop)
            container.addSubview(canvas)
            panel.contentView = container
        } else {
            panel.contentView = canvas
        }

        return ScreenOverlayEntry(
            screen: screen,
            displayID: displayID,
            panel: panel,
            canvas: canvas,
            hudHost: hudHost
        )
    }

    private static func hudFrame(for size: CGSize, on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let localVisibleX = visible.minX - screen.frame.minX
        let localVisibleY = visible.minY - screen.frame.minY
        let x = round(localVisibleX + (visible.width - size.width) / 2)
        let y = round(max(localVisibleY + 24, 24))
        return NSRect(x: x, y: y, width: ceil(size.width), height: ceil(size.height))
    }

    // MARK: - Event Monitors

    private func installEventMonitor() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .rightMouseDown]) { [weak self] event in
            guard let self, !self.isTornDown else { return event }
            switch event.type {
            case .rightMouseDown:
                self.finish(with: .cancelled)
                return nil
            case .keyDown:
                if self.handleKeyDown(event) {
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func observeScreenChanges() {
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finish(with: .cancelled)
            }
        }
    }

    // MARK: - Mode & Input Handling

    @discardableResult
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommandLikeModifier = !modifiers.intersection([.command, .control, .option]).isEmpty

        switch event.keyCode {
        case 53: // Escape
            finish(with: .cancelled)
            return true

        case 49: // Space
            guard !hudModel.isDragging, !hasCommandLikeModifier else { return true }
            let nextMode: ScreenshotCaptureMode = hudModel.mode == .region ? .window : .region
            switchMode(to: nextMode)
            return true

        case 36, 76: // Return / Keypad Enter
            guard !hudModel.isDragging, !hasCommandLikeModifier else { return true }
            triggerFullScreenCapture()
            return true

        case 1: // S
            guard !hudModel.isDragging, !hasCommandLikeModifier else { return true }
            switchMode(to: .scrolling)
            return true

        case 3: // F
            guard !hudModel.isDragging, !hasCommandLikeModifier else { return true }
            triggerFullScreenCapture()
            return true

        default:
            return false
        }
    }

    private func switchMode(to mode: ScreenshotCaptureMode) {
        guard mode != .fullScreen else {
            triggerFullScreenCapture()
            return
        }
        guard hudModel.mode != mode else { return }

        dragOriginGlobal = nil
        dragCurrentGlobal = nil
        dragScreen = nil
        hudModel.isDragging = false
        hudModel.mode = mode

        let mouse = NSEvent.mouseLocation
        hoveredWindow = (mode == .window && !isPointOverHUD(mouse)) ? hitTestWindow(at: mouse) : nil
        syncAllCanvases()
        applyCursor(for: mouse)
    }

    private func triggerFullScreenCapture() {
        let mouse = NSEvent.mouseLocation
        let targetScreen = ScreenshotGeometry.screen(containing: mouse)
            ?? entries.first(where: { $0.displayID == activeScreenID })?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let targetScreen else {
            finish(with: .cancelled)
            return
        }
        finish(with: .fullScreen(targetScreen))
    }

    private func handleMouseMoved(at globalPoint: NSPoint, on screen: NSScreen) {
        let newScreenID = ScreenshotGeometry.displayID(for: screen)
        let screenChanged = activeScreenID != newScreenID
        if screenChanged {
            activeScreenID = newScreenID
            if let entry = entries.first(where: { $0.displayID == newScreenID }),
               !(entry.panel.isKeyWindow && NSApp.isActive) {
                NSApp.activate(ignoringOtherApps: true)
                entry.panel.makeKeyAndOrderFront(nil)
                entry.panel.makeFirstResponder(entry.canvas)
            }
        }

        let overHUD = isPointOverHUD(globalPoint)
        var hoveredWindowChanged = false
        if hudModel.mode == .window {
            let nextWindow = overHUD ? nil : hitTestWindow(at: globalPoint)
            if nextWindow?.windowID != hoveredWindow?.windowID {
                hoveredWindow = nextWindow
                hoveredWindowChanged = true
            }
        }

        if screenChanged || hoveredWindowChanged {
            syncAllCanvases()
        }
        applyCursor(for: globalPoint)
    }

    private func handleMouseDown(at globalPoint: NSPoint, on screen: NSScreen) {
        guard !isPointOverHUD(globalPoint) else { return }

        switch hudModel.mode {
        case .region, .scrolling:
            dragScreen = screen
            dragOriginGlobal = clamp(globalPoint, to: screen.frame)
            dragCurrentGlobal = dragOriginGlobal
            hudModel.isDragging = true
            syncAllCanvases()

        case .window:
            if let candidate = hitTestWindow(at: globalPoint) ?? hoveredWindow {
                finish(with: .window(candidate))
            }

        case .fullScreen:
            finish(with: .fullScreen(screen))
        }
    }

    private func handleMouseDragged(to globalPoint: NSPoint) {
        guard (hudModel.mode == .region || hudModel.mode == .scrolling), let dragScreen else { return }
        dragCurrentGlobal = clamp(globalPoint, to: dragScreen.frame)
        syncAllCanvases()
    }

    private func handleMouseUp(at globalPoint: NSPoint) {
        guard (hudModel.mode == .region || hudModel.mode == .scrolling), let origin = dragOriginGlobal, let screen = dragScreen else { return }
        let clampedEnd = clamp(globalPoint, to: screen.frame)
        let rect = Self.normalizedRect(from: origin, to: clampedEnd)

        dragOriginGlobal = nil
        dragCurrentGlobal = nil
        dragScreen = nil
        hudModel.isDragging = false

        let minSide: CGFloat = hudModel.mode == .scrolling ? 32 : 4
        // Ignore tiny accidental clicks so the user can start a fresh drag.
        guard rect.width >= minSide, rect.height >= minSide else {
            syncAllCanvases()
            applyCursor(for: globalPoint)
            return
        }

        if hudModel.mode == .scrolling {
            finish(with: .scrolling(rect, screen))
        } else {
            finish(with: .region(rect, screen))
        }
    }

    // MARK: - Rendering & Helpers

    private func syncAllCanvases() {
        let activeSelectionRect: CGRect?
        if let origin = dragOriginGlobal, let current = dragCurrentGlobal {
            activeSelectionRect = Self.normalizedRect(from: origin, to: current)
        } else {
            activeSelectionRect = nil
        }

        frozenDisplays.removeAll()
        onOverlayPresented = nil

        for entry in entries {
            let isActive = entry.displayID == activeScreenID || (activeScreenID == nil && entry.screen == entries.first?.screen)
            if entry.hudHost.isHidden != !isActive {
                entry.hudHost.isHidden = !isActive
            }
            entry.hudHost.allowsInteraction = !hudModel.isDragging
            entry.hudHost.alphaValue = hudModel.isDragging ? 0.22 : 1.0

            let nextMode = hudModel.mode
            let nextSelection = (dragScreen == entry.screen) ? activeSelectionRect : nil
            let nextHovered = (hudModel.mode == .window) ? hoveredWindow : nil

            let canvasChanged = entry.canvas.mode != nextMode
                || entry.canvas.selectionRectGlobal != nextSelection
                || entry.canvas.hoveredWindow?.windowID != nextHovered?.windowID
            if canvasChanged {
                entry.canvas.mode = nextMode
                entry.canvas.selectionRectGlobal = nextSelection
                entry.canvas.hoveredWindow = nextHovered
                entry.canvas.needsDisplay = true
            }
        }
    }

    private func applyCursor(for globalPoint: NSPoint) {
        if isPointOverHUD(globalPoint) && !hudModel.isDragging {
            NSCursor.arrow.set()
            return
        }
        switch hudModel.mode {
        case .region, .scrolling:
            NSCursor.crosshair.set()
        case .window:
            if hoveredWindow != nil {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        case .fullScreen:
            NSCursor.arrow.set()
        }
    }

    private func isPointOverHUD(_ globalPoint: NSPoint) -> Bool {
        for entry in entries where !entry.hudHost.isHidden && entry.hudHost.allowsInteraction {
            let local = NSPoint(
                x: globalPoint.x - entry.screen.frame.minX,
                y: globalPoint.y - entry.screen.frame.minY
            )
            if entry.hudHost.frame.contains(local) {
                return true
            }
        }
        return false
    }

    private func hitTestWindow(at globalPoint: NSPoint) -> CaptureWindowCandidate? {
        windowCandidates.first { $0.appKitFrame.contains(globalPoint) }
    }

    private func clamp(_ point: NSPoint, to rect: CGRect) -> NSPoint {
        NSPoint(
            x: min(rect.maxX, max(rect.minX, point.x)),
            y: min(rect.maxY, max(rect.minY, point.y))
        )
    }

    private static func normalizedRect(from a: NSPoint, to b: NSPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func finish(with outcome: CaptureOverlayOutcome) {
        teardown()
        let callback = onFinish
        onFinish = nil
        callback?(outcome)
    }
}

// MARK: - Overlay Panel & Canvas View

private final class CaptureOverlayPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Void)?
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func keyDown(with event: NSEvent) {
        onKeyDown?(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private final class CaptureBackdropView: NSView {
    private let image: CGImage
    private let backingScale: CGFloat

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        self.image = image
        self.backingScale = max(1, scale)
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let layer else { return }
        layer.contents = image
        layer.contentsGravity = .resize
        layer.contentsScale = backingScale
        layer.isOpaque = true
    }
}

private final class CaptureHUDHostingView<Content: View>: NSHostingView<Content> {
    var allowsInteraction = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard allowsInteraction else { return nil }
        return super.hitTest(point)
    }
}

private final class CaptureCanvasView: NSView {
    let targetScreen: NSScreen
    var mode: ScreenshotCaptureMode = .region
    var selectionRectGlobal: CGRect?
    var hoveredWindow: CaptureWindowCandidate?
    weak var hudView: NSView?

    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseDown: ((NSPoint) -> Void)?
    var onMouseDragged: ((NSPoint) -> Void)?
    var onMouseUp: ((NSPoint) -> Void)?
    var onRightClick: (() -> Void)?
    var onCursorUpdate: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?

    init(frame: NSRect, screen: NSScreen) {
        self.targetScreen = screen
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        onCursorUpdate?()
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(NSEvent.mouseLocation)
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseMoved?(NSEvent.mouseLocation)
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(NSEvent.mouseLocation)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let dimColor = NSColor(white: 0, alpha: 0.32).cgColor
        let cutout = activeCutoutLocalRect()

        // Dimmed exterior with a bright cutout around the active region or hovered window.
        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(bounds)
        if let cutout {
            if mode == .window {
                path.addRoundedRect(in: cutout.rect, cornerWidth: 10, cornerHeight: 10)
            } else {
                path.addRect(cutout.rect)
            }
        }
        ctx.addPath(path)
        ctx.setFillColor(dimColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        guard let cutout else { return }

        if mode == .window {
            drawWindowHighlight(cutout.rect, label: cutout.badgeText, in: ctx)
        } else {
            drawRegionHighlight(cutout.rect, label: cutout.badgeText, in: ctx)
        }
    }

    private func activeCutoutLocalRect() -> (rect: CGRect, badgeText: String)? {
        if (mode == .region || mode == .scrolling), let globalRect = selectionRectGlobal, globalRect.width >= 1, globalRect.height >= 1 {
            let local = localRect(fromGlobal: globalRect).intersection(bounds)
            guard !local.isNull, local.width >= 1, local.height >= 1 else { return nil }
            let w = Int(round(globalRect.width))
            let h = Int(round(globalRect.height))
            if mode == .scrolling {
                let scrollTag = String(localized: "Scroll", comment: "Short suffix shown on the selection size badge in scrolling capture mode.")
                return (local, "\(w) × \(h) · \(scrollTag)")
            }
            return (local, "\(w) × \(h)")
        }

        if mode == .window, let candidate = hoveredWindow {
            let local = localRect(fromGlobal: candidate.appKitFrame).intersection(bounds)
            guard !local.isNull, local.width >= 4, local.height >= 4 else { return nil }
            let w = Int(round(candidate.scWindow.frame.width))
            let h = Int(round(candidate.scWindow.frame.height))
            let name = candidate.appName.isEmpty ? candidate.title : candidate.appName
            let badge = name.isEmpty ? "\(w) × \(h)" : "\(name) · \(w) × \(h)"
            return (local, badge)
        }

        return nil
    }

    private func localRect(fromGlobal rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - targetScreen.frame.minX,
            y: rect.minY - targetScreen.frame.minY,
            width: rect.width,
            height: rect.height
        )
    }

    private func drawRegionHighlight(_ rect: CGRect, label: String, in ctx: CGContext) {
        let strokeRect = rect.insetBy(dx: -0.75, dy: -0.75)

        // Subtle dark outer stroke keeps the 1.5pt white border crisp on pure white backgrounds.
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(white: 0, alpha: 0.45).cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(strokeRect)
        ctx.restoreGState()

        drawDimensionBadge(label, anchoredTo: rect, in: ctx)
    }

    private func drawWindowHighlight(_ rect: CGRect, label: String, in ctx: CGContext) {
        let radius: CGFloat = 10
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(white: 0, alpha: 0.42).cgColor)
        ctx.setLineWidth(3.0)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()

        drawDimensionBadge(label, anchoredTo: rect, in: ctx)
    }

    private func drawDimensionBadge(_ text: String, anchoredTo rect: CGRect, in ctx: CGContext) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let textSize = attributed.size()

        let padX: CGFloat = 9
        let padY: CGFloat = 4
        let pillSize = CGSize(
            width: ceil(textSize.width) + padX * 2,
            height: ceil(textSize.height) + padY * 2
        )
        let gap: CGFloat = 8

        var originX = rect.maxX - pillSize.width
        var originY = rect.minY - pillSize.height - gap

        // Keep pill visible inside screen bounds and clear of the bottom mode HUD.
        let minAllowedY: CGFloat = {
            if let hudView, !hudView.isHidden {
                return hudView.frame.maxY + 12
            }
            return 12
        }()

        if originY < minAllowedY {
            // Try placing inside the bottom-right corner of the selection if there is room.
            if rect.height >= pillSize.height + 20 && rect.width >= pillSize.width + 20 {
                originY = rect.minY + 10
                originX = rect.maxX - pillSize.width - 10
            } else if rect.maxY + gap + pillSize.height <= bounds.maxY - 12 {
                originY = rect.maxY + gap
            } else {
                originY = max(12, min(bounds.maxY - pillSize.height - 12, rect.midY - pillSize.height / 2))
            }
        }

        originX = max(12, min(bounds.maxX - pillSize.width - 12, originX))
        let pillRect = CGRect(x: round(originX), y: round(originY), width: pillSize.width, height: pillSize.height)

        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.86).cgColor)
        ctx.fillPath()

        ctx.addPath(pillPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()

        let textPoint = NSPoint(
            x: round(pillRect.minX + padX),
            y: round(pillRect.minY + (pillRect.height - textSize.height) / 2)
        )
        attributed.draw(at: textPoint)
    }
}

// MARK: - Floating Mode Switcher HUD

private enum TalonUI {
    static let text = OB.text
    static let secondaryText = OB.secondary
    static let primaryForeground = OB.primaryForeground
    static let primaryGradient = OB.primaryGradient
    static let hairlineStrong = Color(
        light: Color.black.opacity(0.14),
        dark: Color.white.opacity(0.18)
    )
}

private struct CaptureModeHUDView: View {
    @ObservedObject var model: CaptureOverlayHUDModel
    let onSelectMode: (ScreenshotCaptureMode) -> Void
    let onCaptureFullScreen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                PixelTalonIcon(size: 18)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)

                Text(String(localized: "Talon", comment: "Brand badge label in the Talon screenshot capture HUD."))
                    .font(.system(size: 12, weight: .bold))
                    .tracking(-0.2)
                    .foregroundStyle(TalonUI.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.leading, 6)
            .padding(.trailing, 2)

            Rectangle()
                .fill(TalonUI.hairlineStrong)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 4)

            modeButton(
                title: String(localized: "Region", comment: "Capture overlay HUD button for region screenshot mode."),
                systemImage: "viewfinder",
                shortcut: nil,
                isActive: model.mode == .region
            ) {
                onSelectMode(.region)
            }

            modeButton(
                title: String(localized: "Window", comment: "Capture overlay HUD button for window screenshot mode."),
                systemImage: "macwindow",
                shortcut: "Space",
                isActive: model.mode == .window
            ) {
                onSelectMode(.window)
            }

            modeButton(
                title: String(localized: "Scrolling", comment: "Capture overlay HUD button for auto-scrolling screenshot mode."),
                systemImage: "scroll",
                shortcut: "S",
                isActive: model.mode == .scrolling
            ) {
                onSelectMode(.scrolling)
            }

            modeButton(
                title: String(localized: "Full Screen", comment: "Capture overlay HUD button for full-screen capture."),
                systemImage: "rectangle.inset.filled",
                shortcut: "F",
                isActive: false
            ) {
                onCaptureFullScreen()
            }

            Rectangle()
                .fill(TalonUI.hairlineStrong)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 4)

            modeButton(
                title: String(localized: "Cancel", comment: "Capture overlay HUD button to cancel taking a screenshot."),
                systemImage: "xmark",
                shortcut: "Esc",
                isActive: false
            ) {
                onCancel()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .background(Color(red: 0.08, green: 0.084, blue: 0.10, opacity: 0.56), in: .capsule)
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(TalonUI.hairlineStrong, lineWidth: 0.9)
        )
        .overlay(alignment: .topLeading) {
            Text(verbatim: model.mode.rawValue)
                .font(.system(size: 1))
                .lineLimit(1)
                .frame(width: 1, height: 1)
                .clipped()
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityIdentifier("talon-hud-mode")
                .accessibilityLabel(Text(verbatim: "talon-hud-mode"))
                .accessibilityValue(Text(verbatim: model.mode.rawValue))
        }
        .shadow(color: .black.opacity(0.42), radius: 18, x: 0, y: 7)
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }

    private func modeButton(
        title: String,
        systemImage: String,
        shortcut: String?,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(isActive ? TalonUI.primaryForeground.opacity(0.72) : TalonUI.secondaryText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            (isActive ? TalonUI.primaryForeground.opacity(0.14) : Color.white.opacity(0.10)),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }
            }
            .foregroundStyle(isActive ? TalonUI.primaryForeground : TalonUI.text.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(isActive ? AnyShapeStyle(TalonUI.primaryGradient) : AnyShapeStyle(Color.clear))
            )
            .clipShape(Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }
}
