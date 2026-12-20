import AppKit
import SwiftUI
import CorvanibCore

// MARK: - Anchor & Persistent Position

enum FloaterHorizontalAnchor: Equatable {
    case leading, center, trailing

    var swiftUIAlignment: HorizontalAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

enum FloaterVerticalAnchor: Equatable {
    case bottom, top

    var swiftUIAlignment: VerticalAlignment {
        switch self {
        case .bottom: .bottom
        case .top: .top
        }
    }
}

/// Normalized position of the resting Corvanib logo badge within the screen's visible area.
struct FloaterPosition: Equatable {
    /// 0 = left edge (inset), 1 = right edge (inset).
    var xRatio: Double
    /// 0 = bottom edge (inset), 1 = top edge (inset).
    var yRatio: Double

    private static let xKey = "floaterPositionX"
    private static let yKey = "floaterPositionY"
    static let edgeInset: CGFloat = 14
    static let centerSnapThreshold: CGFloat = 28
    static let edgeSnapThreshold: CGFloat = 24

    static var hasSaved: Bool {
        UserDefaults.standard.object(forKey: xKey) != nil && UserDefaults.standard.object(forKey: yKey) != nil
    }

    static func load() -> FloaterPosition? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: xKey) != nil, defaults.object(forKey: yKey) != nil else { return nil }
        return FloaterPosition(
            xRatio: min(1, max(0, defaults.double(forKey: xKey))),
            yRatio: min(1, max(0, defaults.double(forKey: yKey)))
        )
    }

    func save() {
        UserDefaults.standard.set(xRatio, forKey: Self.xKey)
        UserDefaults.standard.set(yRatio, forKey: Self.yKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: xKey)
        UserDefaults.standard.removeObject(forKey: yKey)
    }

    /// Safe screen bounds for the resting corvid's bottom-left origin.
    /// Leaves enough room below for the compact dictation bar to open beneath the stationary bird.
    private static func safeBadgeBounds(badgeSize: CGFloat, on screen: NSScreen) -> (minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat) {
        let visible = screen.visibleFrame
        let minX = visible.minX + edgeInset
        let maxX = max(minX, visible.maxX - edgeInset - badgeSize)
        let minY = max(visible.minY + edgeInset, screen.frame.minY + 46)
        let maxY = max(minY, visible.maxY - edgeInset - badgeSize)
        return (minX, maxX, minY, maxY)
    }

    /// Default resting badge origin: bottom-center above the Dock.
    static func defaultBadgeOrigin(badgeSize: CGFloat, on screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let bounds = safeBadgeBounds(badgeSize: badgeSize, on: screen)
        return NSPoint(
            x: round(visible.midX - badgeSize / 2),
            y: round(bounds.minY)
        )
    }

    func badgeOrigin(badgeSize: CGFloat, on screen: NSScreen) -> NSPoint {
        let bounds = Self.safeBadgeBounds(badgeSize: badgeSize, on: screen)
        return NSPoint(
            x: round(bounds.minX + CGFloat(xRatio) * (bounds.maxX - bounds.minX)),
            y: round(bounds.minY + CGFloat(yRatio) * (bounds.maxY - bounds.minY))
        )
    }

    static func clampBadgeOrigin(_ origin: NSPoint, badgeSize: CGFloat, on screen: NSScreen) -> NSPoint {
        let bounds = safeBadgeBounds(badgeSize: badgeSize, on: screen)
        return NSPoint(
            x: min(bounds.maxX, max(bounds.minX, origin.x)),
            y: min(bounds.maxY, max(bounds.minY, origin.y))
        )
    }

    /// Snaps the resting badge to nearby screen edges or horizontal center, returning nil position if docked back at bottom-center.
    static func snapBadgeOrigin(_ origin: NSPoint, badgeSize: CGFloat, on screen: NSScreen) -> (badgeOrigin: NSPoint, position: FloaterPosition?) {
        let visible = screen.visibleFrame
        let bounds = safeBadgeBounds(badgeSize: badgeSize, on: screen)
        var x = min(bounds.maxX, max(bounds.minX, origin.x))
        var y = min(bounds.maxY, max(bounds.minY, origin.y))
        let defaultX = visible.midX - badgeSize / 2

        let centeredHorizontally: Bool
        if abs(x - defaultX) <= centerSnapThreshold {
            x = defaultX
            centeredHorizontally = true
        } else if abs(x - bounds.minX) <= edgeSnapThreshold {
            x = bounds.minX
            centeredHorizontally = false
        } else if abs(x - bounds.maxX) <= edgeSnapThreshold {
            x = bounds.maxX
            centeredHorizontally = false
        } else {
            centeredHorizontally = false
        }

        let dockedBottom: Bool
        if abs(y - bounds.minY) <= edgeSnapThreshold {
            y = bounds.minY
            dockedBottom = true
        } else if abs(y - bounds.maxY) <= edgeSnapThreshold {
            y = bounds.maxY
            dockedBottom = false
        } else {
            dockedBottom = false
        }

        let snapped = NSPoint(x: round(x), y: round(y))
        if centeredHorizontally && dockedBottom {
            return (snapped, nil)
        }
        let spanX = max(1, bounds.maxX - bounds.minX)
        let spanY = max(1, bounds.maxY - bounds.minY)
        let pos = FloaterPosition(
            xRatio: Double((x - bounds.minX) / spanX),
            yRatio: Double((y - bounds.minY) / spanY)
        )
        return (snapped, pos)
    }

    /// Chooses which direction the logo expands so it always grows inward from nearby screen edges.
    static func anchors(for badgeOrigin: NSPoint, badgeSize: CGFloat, on screen: NSScreen) -> (FloaterHorizontalAnchor, FloaterVerticalAnchor) {
        let visible = screen.visibleFrame
        let relX = (badgeOrigin.x + badgeSize / 2 - visible.minX) / max(1, visible.width)
        let relY = (badgeOrigin.y + badgeSize / 2 - visible.minY) / max(1, visible.height)

        let horizontal: FloaterHorizontalAnchor
        if relX < 0.30 {
            horizontal = .leading
        } else if relX > 0.70 {
            horizontal = .trailing
        } else {
            horizontal = .center
        }
        let vertical: FloaterVerticalAnchor = relY > 0.65 ? .top : .bottom
        return (horizontal, vertical)
    }
}

// MARK: - Companion Size

enum FloaterSize: String, CaseIterable, Identifiable {
    case small
    case medium
    case large
    case extraLarge

    var id: String { rawValue }

    static let defaultsKey = "floaterSize"

    static func load() -> FloaterSize {
        FloaterSize(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .medium
    }

    var points: CGFloat {
        switch self {
        case .small: 44
        case .medium: 56
        case .large: 72
        case .extraLarge: 96
        }
    }

    var localizedName: String {
        switch self {
        case .small: String(localized: "Small", comment: "Small size option for the floating crow companion.")
        case .medium: String(localized: "Medium", comment: "Medium size option for the floating crow companion.")
        case .large: String(localized: "Large", comment: "Large size option for the floating crow companion.")
        case .extraLarge: String(localized: "XL", comment: "Extra-large size option for the floating crow companion.")
        }
    }
}

// MARK: - Model

@MainActor
final class FloaterModel: ObservableObject {
    @Published var phase: IslandPhase = .hidden
    @Published var livePreview = ""
    @Published var isHovered = false
    @Published var isDragging = false
    @Published var isContextMenuOpen = false
    @Published var isCelebratingPaste = false
    @Published var horizontalAnchor: FloaterHorizontalAnchor = .center
    @Published var verticalAnchor: FloaterVerticalAnchor = .bottom
    @Published var floaterSize: FloaterSize = FloaterSize.load()
    @Published var corvidSpecies: CorvidSpecies = CorvidSpecies.load()
    /// When true (`OverlayStyle.bottomCapsule`), hides the companion sprite, disables dragging,
    /// hides the panel while idle, and keeps the capsule permanently centered at the bottom.
    @Published var capsuleOnly = false
    /// Vertical distance (in points) between the resting corvid's bottom edge and the physical bottom of its screen.
    @Published var availableSpaceBelowCrow: CGFloat = 100

    /// Set briefly right after a drag finishes so releasing on top of a button never accidentally triggers it.
    var suppressNextClick = false

    static let panelSize = CGSize(width: 440, height: 248)
    static let padX: CGFloat = 20
    static let padY: CGFloat = 18
    /// Panel room reserved below `restingCrowRect` so the active bar can open directly beneath the stationary bird.
    static let belowReserve: CGFloat = 76

    var badgeSize: CGFloat {
        floaterSize.points
    }

    var hasLivePreview: Bool {
        phase == .listening && !livePreview.isEmpty
    }

    var qaStateString: String {
        let phaseSlug: String
        switch phase {
        case .hidden: phaseSlug = "hidden"
        case .listening: phaseSlug = "listening"
        case .working: phaseSlug = "working"
        case .pasted: phaseSlug = "pasted"
        case .error: phaseSlug = "error"
        }
        return "phase=\(phaseSlug),dragging=\(isDragging),celebrating=\(isCelebratingPaste)"
    }

    var pillSize: CGSize {
        switch phase {
        case .hidden:
            return CGSize(width: badgeSize, height: badgeSize)
        case .listening:
            return hasLivePreview ? CGSize(width: 332, height: 62) : CGSize(width: 286, height: 38)
        case .working(let label):
            let textWidth = ceil((label as NSString).size(withAttributes: [.font: Self.workingFont]).width)
            let extra: CGFloat = isHovered ? 86 : 62
            return CGSize(width: min(max(168, textWidth + extra), 330), height: 36)
        case .pasted:
            return CGSize(width: 344, height: 52)
        case .error:
            return CGSize(width: 338, height: 66)
        }
    }

    var cornerRadius: CGFloat {
        switch phase {
        case .hidden:
            return badgeSize / 2
        case .working:
            return pillSize.height / 2
        case .listening:
            return hasLivePreview ? 22 : pillSize.height / 2
        case .pasted:
            return 22
        case .error:
            return 24
        }
    }

    /// Rect of any pill size inside the panel in AppKit (bottom-left) view coordinates.
    static func rectInPanel(
        size: CGSize,
        horizontal: FloaterHorizontalAnchor,
        vertical: FloaterVerticalAnchor
    ) -> NSRect {
        let x: CGFloat
        switch horizontal {
        case .leading:
            x = padX
        case .center:
            x = (panelSize.width - size.width) / 2
        case .trailing:
            x = panelSize.width - padX - size.width
        }
        let y: CGFloat
        switch vertical {
        case .bottom:
            y = padY
        case .top:
            y = panelSize.height - padY - size.height
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Rect of the resting pixel crow inside the panel for the given size & anchors.
    /// Leaves `belowReserve` space underneath when bottom-anchored so the dictation bar can appear below the bird.
    static func restingBadgeRectInPanel(
        badgeSize: CGFloat,
        horizontal: FloaterHorizontalAnchor,
        vertical: FloaterVerticalAnchor
    ) -> NSRect {
        let x: CGFloat
        switch horizontal {
        case .leading:
            x = padX
        case .center:
            x = (panelSize.width - badgeSize) / 2
        case .trailing:
            x = panelSize.width - padX - badgeSize
        }
        let y: CGFloat = vertical == .top
            ? panelSize.height - padY - badgeSize
            : belowReserve
        return NSRect(x: x, y: y, width: badgeSize, height: badgeSize)
    }

    /// Exact rect of the perched crow in AppKit coordinates — never moves when hovering.
    var restingCrowRect: NSRect {
        Self.restingBadgeRectInPanel(badgeSize: badgeSize, horizontal: horizontalAnchor, vertical: verticalAnchor)
    }

    /// Exact rect of the sleek bar during active phases (`listening`, `working`, `error`).
    /// Opens directly beneath the stationary corvid's talons whenever there is room on screen;
    /// only nudges upward if the bird is pinned right against the physical bottom edge of the display.
    var activeBarRect: NSRect {
        let barSize = pillSize
        if capsuleOnly {
            let x = (Self.panelSize.width - barSize.width) / 2
            return NSRect(x: round(x), y: Self.padY, width: barSize.width, height: barSize.height)
        }
        let crow = restingCrowRect
        let footOverlap = round(badgeSize * 0.11)
        let x: CGFloat
        switch horizontalAnchor {
        case .leading:
            x = Self.padX
        case .center:
            x = (Self.panelSize.width - barSize.width) / 2
        case .trailing:
            x = Self.panelSize.width - Self.padX - barSize.width
        }
        let idealBarY = crow.minY + footOverlap - barSize.height
        let minAllowedBarY = crow.minY - max(0, availableSpaceBelowCrow - 8)
        let barY = max(Self.padY, max(idealBarY, minAllowedBarY))
        return NSRect(x: round(x), y: round(barY), width: barSize.width, height: barSize.height)
    }

    /// Exact rect of the pixel corvid during active phases — stays planted at `restingCrowRect`
    /// while the bar opens below its talons (lifting only if clamped at the bottom screen edge).
    var activeCrowRect: NSRect {
        let crow = restingCrowRect
        let bar = activeBarRect
        let footOverlap = round(badgeSize * 0.11)
        let y = max(crow.minY, bar.maxY - footOverlap)
        return NSRect(x: crow.minX, y: round(y), width: crow.width, height: crow.height)
    }

    /// Exact visual rect of the current active bar + perched corvid (or resting corvid) in AppKit coordinates.
    var visiblePillRect: NSRect {
        if phase == .hidden {
            return restingCrowRect
        }
        return activeBarRect.union(activeCrowRect)
    }

    /// Tight interactive hit rects (in AppKit bottom-left panel coordinates).
    /// Outside these rects, the panel sets `ignoresMouseEvents = true` so clicks, scrolling,
    /// hover, and cursor changes pass straight through to underlying apps.
    var hitRects: [NSRect] {
        if capsuleOnly {
            return phase == .hidden ? [] : [activeBarRect]
        }
        let crowHit = (phase == .hidden ? restingCrowRect : activeCrowRect)
            .insetBy(dx: badgeSize * 0.08, dy: badgeSize * 0.06)
        if phase == .hidden {
            return [crowHit]
        }
        return [crowHit, activeBarRect]
    }

    /// Tight hover tracking rects matching the visible corvid silhouette (plus the active bar when shown).
    var trackingRects: [NSRect] {
        if capsuleOnly {
            return phase == .hidden ? [] : [activeBarRect]
        }
        if phase == .hidden {
            return [restingCrowRect.insetBy(dx: badgeSize * 0.11, dy: badgeSize * 0.09)]
        }
        return hitRects
    }

    func containsHitPoint(_ point: NSPoint) -> Bool {
        hitRects.contains { $0.contains(point) }
    }

    func containsTrackingPoint(_ point: NSPoint) -> Bool {
        trackingRects.contains { $0.contains(point) }
    }

    private static let workingFont = NSFont.systemFont(ofSize: 13, weight: .medium)
}

// MARK: - Non-Activating Panel & Hosting View

/// Floating borderless panel that receives clicks, hover, drag and right-click menus without stealing focus from the active app.
private final class NonActivatingFloaterPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class FloaterHostingView<Content: View>: NSHostingView<Content>, NSMenuDelegate {
    var hitTestPredicate: (NSPoint) -> Bool = { _ in false }
    var trackingRectsProvider: () -> [NSRect] = { [] }
    var onPointerActivity: () -> Void = {}
    var contextMenuProvider: () -> NSMenu? = { nil }
    var onContextMenuOpenChange: (Bool) -> Void = { _ in }

    private var pillTrackingAreas: [NSTrackingArea] = []

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Converts an AppKit window-space (bottom-left) rect into `self`'s local coordinate space
    /// (`NSHostingView` is flipped on macOS, so `NSTrackingArea` and `convert(..., from: nil)` use top-left origin).
    private func viewRect(fromWindowRect rect: NSRect) -> NSRect {
        guard isFlipped else { return rect }
        return NSRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `hitTest(_:)` receives `point` in the superview's (unflipped window) coordinate space.
        guard hitTestPredicate(point) else { return nil }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea()
    }

    func refreshTrackingArea() {
        for area in pillTrackingAreas { removeTrackingArea(area) }
        pillTrackingAreas.removeAll()
        let localMouse = window.map { convert($0.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil) }
        for windowRect in trackingRectsProvider() {
            let rect = viewRect(fromWindowRect: windowRect)
            var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways]
            if let localMouse, rect.contains(localMouse) {
                options.insert(.assumeInside)
            }
            let area = NSTrackingArea(rect: rect, options: options, owner: self, userInfo: nil)
            addTrackingArea(area)
            pillTrackingAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        // Ignore NSHostingView's own internal full-bounds tracking area so wiggling the mouse nearby never triggers hover.
        guard let area = event.trackingArea, pillTrackingAreas.contains(where: { $0 === area }) else { return }
        onPointerActivity()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        // `event.trackingArea` is only valid on mouseEntered/mouseExited/cursorUpdate; calling it on mouseMoved throws NSInternalInconsistencyException.
        onPointerActivity()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard let area = event.trackingArea, pillTrackingAreas.contains(where: { $0 === area }) else { return }
        onPointerActivity()
    }

    override func rightMouseDown(with event: NSEvent) {
        let windowPoint = event.locationInWindow
        guard hitTestPredicate(windowPoint), let menu = contextMenuProvider() else {
            super.rightMouseDown(with: event)
            return
        }
        let local = convert(windowPoint, from: nil)
        menu.delegate = self
        menu.popUp(positioning: nil, at: local, in: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // Handled explicitly in rightMouseDown via NSMenu.popUp so AppKit does not activate Corvanib.
        nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        onContextMenuOpenChange(true)
    }

    func menuDidClose(_ menu: NSMenu) {
        onContextMenuOpenChange(false)
    }
}

// MARK: - Floater Controller

@MainActor
final class FloatingPillController: NSObject {
    let model = FloaterModel()
    private var panel: NonActivatingFloaterPanel?
    private var hostingView: FloaterHostingView<FloatingPillView>?
    private weak var controller: AppController?

    private var savedPosition: FloaterPosition? = FloaterPosition.load()
    private var hoverCollapseTask: Task<Void, Never>?
    private var pasteCelebrationTask: Task<Void, Never>?
    private var hidePanelTask: Task<Void, Never>?
    private var showGeneration = 0
    private var dragBadgeOffset = CGPoint.zero
    private var currentDragBadgeOrigin: NSPoint?
    private var screenObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    #if DEBUG
    private static let qaTriggerPasteNotification = Notification.Name("com.bonusobjective.murmur.dev.qa.triggerPaste")
    private var qaPasteObserver: NSObjectProtocol?
    private var qaPasteTask: Task<Void, Never>?
    #endif
    private var mouseMonitors: [Any] = []
    private var dragState = FloaterDragStateMachine(dragThreshold: 6)
    private var keepAppActiveAfterMenu = false

    var onDismissTimerPauseChange: ((Bool) -> Void)?

    deinit {
        #if DEBUG
        qaPasteTask?.cancel()
        if let qaPasteObserver { DistributedNotificationCenter.default().removeObserver(qaPasteObserver) }
        #endif
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let activeSpaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver) }
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
    }

    func activate(controller: AppController, screen: NSScreen?, capsuleOnly: Bool = false) {
        self.controller = controller
        let wasCapsuleOnly = model.capsuleOnly
        model.capsuleOnly = capsuleOnly
        model.floaterSize = controller.floaterSize
        model.corvidSpecies = controller.corvidSpecies

        if capsuleOnly {
            _ = dragState.cancel()
            currentDragBadgeOrigin = nil
            model.isDragging = false
            model.suppressNextClick = false
            model.isCelebratingPaste = false
            model.horizontalAnchor = .center
            model.verticalAnchor = .bottom
            if model.phase == .hidden {
                hoverCollapseTask?.cancel()
                hoverCollapseTask = nil
                model.isHovered = false
                panel?.ignoresMouseEvents = true
                notifyDismissTimerPauseState()
                if wasCapsuleOnly && hidePanelTask != nil {
                    // Let an in-flight fade-out finish cleanly before ordering the panel out.
                    return
                }
                hidePanelTask?.cancel()
                hidePanelTask = nil
                panel?.orderOut(nil)
                removeMouseMonitors()
                return
            }
            notifyDismissTimerPauseState()
        }

        hidePanelTask?.cancel()
        hidePanelTask = nil
        ensurePanel(controller)
        guard let panel else { return }
        positionPanel(on: screen ?? targetFallbackScreen(), animated: false)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        installMouseMonitors()
        hostingView?.refreshTrackingArea()
        syncMouseInteraction()
    }

    func updateSize(_ size: FloaterSize, screen: NSScreen?) {
        guard model.floaterSize != size else { return }
        model.floaterSize = size
        guard let panel, panel.isVisible else { return }
        positionPanel(on: screen ?? panel.screen ?? targetFallbackScreen(), animated: true)
    }

    func updateSpecies(_ species: CorvidSpecies) {
        guard model.corvidSpecies != species else { return }
        model.corvidSpecies = species
    }

    func deactivate() {
        removeMouseMonitors()
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        pasteCelebrationTask?.cancel()
        #if DEBUG
        qaPasteTask?.cancel()
        qaPasteTask = nil
        if let qaPasteObserver {
            DistributedNotificationCenter.default().removeObserver(qaPasteObserver)
            self.qaPasteObserver = nil
        }
        #endif
        hidePanelTask?.cancel()
        hidePanelTask = nil
        showGeneration &+= 1
        _ = dragState.cancel()
        currentDragBadgeOrigin = nil
        model.suppressNextClick = false
        model.isHovered = false
        model.isDragging = false
        model.isContextMenuOpen = false
        model.isCelebratingPaste = false
        model.livePreview = ""
        model.phase = .hidden
        notifyDismissTimerPauseState()
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        hostingView = nil
    }

    func updateLivePreview(_ text: String) {
        guard model.livePreview != text else { return }
        let sizeChanged = model.livePreview.isEmpty != text.isEmpty
        model.livePreview = text
        if sizeChanged {
            syncMouseInteraction()
            DispatchQueue.main.async { [weak self] in
                self?.hostingView?.refreshTrackingArea()
                self?.syncMouseInteraction()
            }
        }
    }

    func show(_ phase: IslandPhase, controller: AppController, screen: NSScreen?) {
        self.controller = controller
        hidePanelTask?.cancel()
        hidePanelTask = nil
        showGeneration &+= 1
        let generation = showGeneration

        let wasVisible = panel?.isVisible == true
        ensurePanel(controller)
        guard let panel else { return }

        if model.capsuleOnly {
            positionPanel(on: screen ?? targetFallbackScreen(), animated: false)
            installMouseMonitors()
            pasteCelebrationTask?.cancel()
            model.isCelebratingPaste = false
            if !wasVisible {
                model.phase = .hidden
                panel.orderFrontRegardless()
                // Let the hidden state lay out first so the bottom capsule springs smoothly into view.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.showGeneration == generation else { return }
                    self.model.phase = phase
                    self.hostingView?.refreshTrackingArea()
                    self.syncMouseInteraction()
                }
            } else {
                model.phase = phase
                syncMouseInteraction()
                DispatchQueue.main.async { [weak self] in
                    self?.hostingView?.refreshTrackingArea()
                    self?.syncMouseInteraction()
                }
            }
            return
        }

        if !panel.isVisible {
            positionPanel(on: screen ?? targetFallbackScreen(), animated: false)
            panel.orderFrontRegardless()
        } else if savedPosition == nil, !model.isDragging, let screen {
            // In default bottom-center mode, follow the screen that holds the focused window.
            let targetBadge = FloaterPosition.defaultBadgeOrigin(badgeSize: model.badgeSize, on: screen)
            let targetOrigin = panelOrigin(for: targetBadge, horizontal: .center, vertical: .bottom)
            if abs(panel.frame.origin.x - targetOrigin.x) > 2 || abs(panel.frame.origin.y - targetOrigin.y) > 2 {
                positionPanel(on: screen, animated: false)
            }
        }
        installMouseMonitors()
        pasteCelebrationTask?.cancel()
        model.isCelebratingPaste = false
        model.phase = phase
        syncMouseInteraction()
        DispatchQueue.main.async { [weak self] in
            self?.hostingView?.refreshTrackingArea()
            self?.syncMouseInteraction()
        }
    }

    func celebratePaste() {
        pasteCelebrationTask?.cancel()
        model.livePreview = ""
        model.phase = .hidden
        model.isCelebratingPaste = true
        syncMouseInteraction()
        DispatchQueue.main.async { [weak self] in
            self?.hostingView?.refreshTrackingArea()
            self?.syncMouseInteraction()
        }
        pasteCelebrationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled, let self else { return }
            self.model.isCelebratingPaste = false
        }
    }

    func returnToRest() {
        showGeneration &+= 1
        hidePanelTask?.cancel()
        hidePanelTask = nil
        model.livePreview = ""
        model.phase = .hidden

        if model.capsuleOnly {
            hoverCollapseTask?.cancel()
            hoverCollapseTask = nil
            _ = dragState.cancel()
            model.isHovered = false
            model.isDragging = false
            notifyDismissTimerPauseState()
            panel?.ignoresMouseEvents = true
            let generation = showGeneration
            hidePanelTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(260))
                guard !Task.isCancelled, let self, self.showGeneration == generation else { return }
                guard self.model.capsuleOnly, self.model.phase == .hidden else { return }
                self.panel?.orderOut(nil)
                self.removeMouseMonitors()
            }
            return
        }

        syncMouseInteraction()
        DispatchQueue.main.async { [weak self] in
            self?.hostingView?.refreshTrackingArea()
            self?.syncMouseInteraction()
        }
    }

    func resetPosition(screen: NSScreen?) {
        FloaterPosition.clear()
        savedPosition = nil
        controller?.hasCustomFloaterPosition = false
        guard let targetScreen = screen ?? panel?.screen ?? targetFallbackScreen() else { return }
        positionPanel(on: targetScreen, animated: true)
    }

    #if DEBUG
    func debugForceHover(_ hovered: Bool) {
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        model.isHovered = hovered
        hostingView?.refreshTrackingArea()
    }

    private func handleQATriggerPaste() {
        guard let controller, controller.overlayStyle == .floater else { return }
        qaPasteTask?.cancel()
        ensurePanel(controller)
        show(
            .pasted(preview: "QA Paste Check", app: nil, seconds: 0.4, verb: "Pasted"),
            controller: controller,
            screen: panel?.screen ?? targetFallbackScreen()
        )
        let generation = showGeneration
        qaPasteTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.showGeneration == generation else { return }
            guard self.controller?.overlayStyle == .floater else { return }
            self.qaPasteTask = nil
            self.celebratePaste()
        }
    }
    #endif

    // MARK: Drag & Snap

    private func applyDragActions(_ actions: [FloaterDragStateMachine.Action]) {
        for action in actions {
            switch action {
            case .beginDrag(let startPoint, let currentPoint):
                beginDrag(startPoint: startPoint, currentPoint: currentPoint)
            case .updateDrag(let currentPoint):
                updateDrag(at: currentPoint)
            case .endDrag:
                endDrag()
            }
        }
    }

    private func beginDrag(startPoint: CGPoint, currentPoint: CGPoint) {
        guard let panel else { return }
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        model.isDragging = true
        model.suppressNextClick = true
        panel.ignoresMouseEvents = false
        notifyDismissTimerPauseState()

        let badgeRect = FloaterModel.restingBadgeRectInPanel(badgeSize: model.badgeSize, horizontal: model.horizontalAnchor, vertical: model.verticalAnchor)
        let badgeOrigin = NSPoint(x: panel.frame.origin.x + badgeRect.origin.x, y: panel.frame.origin.y + badgeRect.origin.y)
        if model.phase == .hidden {
            // Center the crow under the pointer so tucking it into any edge or corner is effortless.
            dragBadgeOffset = CGPoint(x: -model.badgeSize / 2, y: -model.badgeSize / 2)
        } else {
            dragBadgeOffset = CGPoint(x: badgeOrigin.x - startPoint.x, y: badgeOrigin.y - startPoint.y)
        }

        updateDrag(at: currentPoint)
    }

    private func updateDrag(at screenPoint: CGPoint) {
        guard let panel else { return }
        let proposedBadge = NSPoint(x: screenPoint.x + dragBadgeOffset.x, y: screenPoint.y + dragBadgeOffset.y)
        let screen = screenContaining(point: screenPoint) ?? panel.screen ?? targetFallbackScreen()
        let clampedBadge: NSPoint
        if let screen {
            clampedBadge = FloaterPosition.clampBadgeOrigin(proposedBadge, badgeSize: model.badgeSize, on: screen)
            model.availableSpaceBelowCrow = max(0, clampedBadge.y - screen.frame.minY)
        } else {
            clampedBadge = proposedBadge
        }
        currentDragBadgeOrigin = clampedBadge
        panel.setFrameOrigin(panelOrigin(for: clampedBadge, horizontal: model.horizontalAnchor, vertical: model.verticalAnchor))
    }

    private func endDrag() {
        guard model.isDragging, let panel else { return }
        model.isDragging = false
        let currentBadge = currentDragBadgeOrigin ?? {
            let rect = FloaterModel.restingBadgeRectInPanel(badgeSize: model.badgeSize, horizontal: model.horizontalAnchor, vertical: model.verticalAnchor)
            return NSPoint(x: panel.frame.origin.x + rect.origin.x, y: panel.frame.origin.y + rect.origin.y)
        }()
        currentDragBadgeOrigin = nil

        let badgeCenter = NSPoint(x: currentBadge.x + model.badgeSize / 2, y: currentBadge.y + model.badgeSize / 2)
        if let screen = screenContaining(point: badgeCenter) ?? panel.screen ?? targetFallbackScreen() {
            let result = FloaterPosition.snapBadgeOrigin(currentBadge, badgeSize: model.badgeSize, on: screen)
            savedPosition = result.position
            if let position = result.position {
                position.save()
                controller?.hasCustomFloaterPosition = true
            } else {
                FloaterPosition.clear()
                controller?.hasCustomFloaterPosition = false
            }

            let (newH, newV) = FloaterPosition.anchors(for: result.badgeOrigin, badgeSize: model.badgeSize, on: screen)
            model.availableSpaceBelowCrow = max(0, result.badgeOrigin.y - screen.frame.minY)
            if newH != model.horizontalAnchor || newV != model.verticalAnchor {
                // Re-anchor without shifting the badge visually on screen before animating the snap.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    model.horizontalAnchor = newH
                    model.verticalAnchor = newV
                }
                panel.setFrameOrigin(panelOrigin(for: currentBadge, horizontal: newH, vertical: newV))
                CATransaction.commit()
            }
            animatePanelOrigin(to: panelOrigin(for: result.badgeOrigin, horizontal: newH, vertical: newV))
        }

        // Release click suppression on the next run-loop turn so any button receiving this same mouseUp ignores it.
        DispatchQueue.main.async { [weak self] in
            self?.model.suppressNextClick = false
            guard let self else { return }
            self.hostingView?.refreshTrackingArea()
            self.syncMouseInteraction()
            self.controller?.restoreTargetApplicationNow()
            self.notifyDismissTimerPauseState()
        }
    }

    // MARK: Internals

    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let globalMask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseUp, .rightMouseUp, .otherMouseUp
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: globalMask, handler: { [weak self] event in
            self?.handleMouseEvent(event, isLocal: false)
        }) {
            mouseMonitors.append(global)
        }

        let localMask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp
        ]
        if let local = NSEvent.addLocalMonitorForEvents(matching: localMask, handler: { [weak self] event in
            self?.handleMouseEvent(event, isLocal: true)
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func removeMouseMonitors() {
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
    }

    private func handleMouseEvent(_ event: NSEvent, isLocal: Bool) {
        switch event.type {
        case .leftMouseDown:
            let inHitRect = isLocal
                && event.window === panel
                && !event.modifierFlags.contains(.control)
                && model.containsHitPoint(event.locationInWindow)
            applyDragActions(dragState.leftMouseDown(inHitRect: inHitRect, screenPoint: NSEvent.mouseLocation))
            let buttons = NSEvent.pressedMouseButtons | (inHitRect ? 1 : 0)
            syncMouseInteraction(pressedMouseButtons: buttons)
        case .leftMouseDragged:
            applyDragActions(dragState.leftMouseDragged(screenPoint: NSEvent.mouseLocation, allowDrag: !model.capsuleOnly))
            let buttons = NSEvent.pressedMouseButtons | (dragState.isPressedInPanel ? 1 : 0)
            syncMouseInteraction(pressedMouseButtons: buttons)
        case .leftMouseUp:
            applyDragActions(dragState.leftMouseUp(screenPoint: NSEvent.mouseLocation))
            let mask = (event.buttonNumber >= 0 && event.buttonNumber < Int.bitWidth) ? (1 << event.buttonNumber) : 1
            let remainingButtons = NSEvent.pressedMouseButtons & ~mask
            syncMouseInteraction(pressedMouseButtons: remainingButtons)
        case .rightMouseUp, .otherMouseUp:
            let mask = (event.buttonNumber >= 0 && event.buttonNumber < Int.bitWidth) ? (1 << event.buttonNumber) : 0
            let remainingButtons = NSEvent.pressedMouseButtons & ~mask
            syncMouseInteraction(pressedMouseButtons: remainingButtons)
        case .mouseMoved:
            if dragState.isPressedInPanel {
                let leftPressed = (NSEvent.pressedMouseButtons & 1) != 0
                applyDragActions(dragState.mouseMoved(leftButtonPressed: leftPressed))
            }
            // Ultra-fast resting exit: 99%+ of global pointer moves are far outside the panel while idle.
            if let panel,
               panel.ignoresMouseEvents,
               !model.isHovered,
               !model.isDragging,
               !model.isContextMenuOpen,
               !dragState.isPressedInPanel,
               !panel.frame.contains(NSEvent.mouseLocation) {
                return
            }
            syncMouseInteraction()
        default:
            syncMouseInteraction()
        }
    }

    /// Dynamically toggles `panel.ignoresMouseEvents` so only the visible companion sprite and active bar
    /// capture pointer events; every transparent pixel of the 440×248 panel passes clicks, scrolls,
    /// hover, and cursor changes straight through to underlying apps.
    private func syncMouseInteraction(
        at screenPoint: NSPoint = NSEvent.mouseLocation,
        pressedMouseButtons: Int = NSEvent.pressedMouseButtons
    ) {
        guard let panel, panel.isVisible else { return }

        let frame = panel.frame
        let insidePanel = frame.contains(screenPoint)
        let localPoint = NSPoint(x: screenPoint.x - frame.minX, y: screenPoint.y - frame.minY)
        let insideHit = insidePanel && model.containsHitPoint(localPoint)
        let insideTracking = insidePanel && model.containsTrackingPoint(localPoint)

        let shouldCaptureMouse = dragState.shouldCaptureMouse(
            insideHit: insideHit,
            isContextMenuOpen: model.isContextMenuOpen,
            pressedMouseButtons: pressedMouseButtons
        )
        let desiredIgnores = !shouldCaptureMouse

        if panel.ignoresMouseEvents != desiredIgnores {
            panel.ignoresMouseEvents = desiredIgnores
        }

        if !model.isDragging && !model.isContextMenuOpen {
            handleHoverChange(
                dragState.shouldShowHover(
                    insideTracking: insideTracking,
                    isContextMenuOpen: model.isContextMenuOpen,
                    pressedMouseButtons: pressedMouseButtons
                )
            )
        }
    }

    private func panelOrigin(
        for badgeOrigin: NSPoint,
        horizontal: FloaterHorizontalAnchor,
        vertical: FloaterVerticalAnchor
    ) -> NSPoint {
        let badgeRect = FloaterModel.restingBadgeRectInPanel(badgeSize: model.badgeSize, horizontal: horizontal, vertical: vertical)
        return NSPoint(
            x: round(badgeOrigin.x - badgeRect.origin.x),
            y: round(badgeOrigin.y - badgeRect.origin.y)
        )
    }

    private func ensurePanel(_ controller: AppController) {
        guard panel == nil else { return }
        let size = FloaterModel.panelSize
        let p = NonActivatingFloaterPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.identifier = NSUserInterfaceItemIdentifier("corvanib-floater")
        p.title = "Corvanib Companion"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar + 2
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.acceptsMouseMovedEvents = true
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.worksWhenModal = true
        p.isMovable = false
        p.isMovableByWindowBackground = false
        p.becomesKeyOnlyIfNeeded = false

        let rootView = FloatingPillView(
            model: model,
            controller: controller
        )
        let host = FloaterHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: size)
        host.hitTestPredicate = { [weak self] point in self?.model.containsHitPoint(point) ?? false }
        host.trackingRectsProvider = { [weak self] in self?.model.trackingRects ?? [] }
        host.onPointerActivity = { [weak self] in self?.syncMouseInteraction() }
        host.contextMenuProvider = { [weak self] in self?.buildContextMenu() }
        host.onContextMenuOpenChange = { [weak self] open in self?.handleContextMenuOpen(open) }

        p.contentView = host
        panel = p
        hostingView = host

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let screen = panel.screen ?? self.targetFallbackScreen()
                self.positionPanel(on: screen, animated: false)
            }
        }

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.dragState.isPressedInPanel && (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.applyDragActions(self.dragState.mouseMoved(leftButtonPressed: false))
                }
                self.syncMouseInteraction()
            }
        }

        #if DEBUG
        if qaPasteObserver == nil {
            qaPasteObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.qaTriggerPasteNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleQATriggerPaste()
                }
            }
        }
        #endif
    }

    private func notifyDismissTimerPauseState() {
        onDismissTimerPauseChange?(model.isHovered || model.isDragging || model.isContextMenuOpen)
    }

    private func handleHoverChange(_ hovering: Bool) {
        if hovering {
            hoverCollapseTask?.cancel()
            hoverCollapseTask = nil
            if !model.isHovered {
                model.isHovered = true
                hostingView?.refreshTrackingArea()
                notifyDismissTimerPauseState()
            }
        } else {
            guard model.isHovered else { return }
            // Keep an already-running collapse countdown rather than resetting it on every mouse move elsewhere.
            guard hoverCollapseTask == nil else { return }
            hoverCollapseTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, let self else { return }
                self.hoverCollapseTask = nil
                guard !self.model.isDragging, !self.model.isContextMenuOpen else { return }
                self.model.isHovered = false
                self.hostingView?.refreshTrackingArea()
                self.syncMouseInteraction()
                self.notifyDismissTimerPauseState()
            }
        }
    }

    private func handleContextMenuOpen(_ open: Bool) {
        model.isContextMenuOpen = open
        applyDragActions(dragState.cancel())
        if open {
            keepAppActiveAfterMenu = false
        }
        syncMouseInteraction()
        notifyDismissTimerPauseState()
        if !open {
            // Defer checking `keepAppActiveAfterMenu` to the next runloop turn because AppKit
            // delivers `menuDidClose(_:)` BEFORE invoking the chosen NSMenuItem's action selector
            // (which sets `keepAppActiveAfterMenu = true` for Conspiracy, Quill, or Settings).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let shouldRestore = !self.keepAppActiveAfterMenu
                self.keepAppActiveAfterMenu = false
                if shouldRestore {
                    self.controller?.restoreTargetApplicationNow()
                }
            }
        }
    }

    private func bottomCapsulePanelOrigin(on screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let capsuleBottomY = max(visible.minY + FloaterPosition.edgeInset, screen.frame.minY + 18)
        return NSPoint(
            x: round(visible.midX - FloaterModel.panelSize.width / 2),
            y: round(capsuleBottomY - FloaterModel.padY)
        )
    }

    private func positionPanel(on screen: NSScreen?, animated: Bool) {
        guard let panel, let screen else { return }
        if model.capsuleOnly {
            if model.horizontalAnchor != .center || model.verticalAnchor != .bottom {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    model.horizontalAnchor = .center
                    model.verticalAnchor = .bottom
                }
            }
            let targetOrigin = bottomCapsulePanelOrigin(on: screen)
            if animated {
                animatePanelOrigin(to: targetOrigin)
            } else {
                panel.setFrameOrigin(targetOrigin)
                hostingView?.refreshTrackingArea()
                syncMouseInteraction()
            }
            return
        }
        let badgeOrigin: NSPoint
        if let savedPosition {
            badgeOrigin = savedPosition.badgeOrigin(badgeSize: model.badgeSize, on: screen)
        } else {
            badgeOrigin = FloaterPosition.defaultBadgeOrigin(badgeSize: model.badgeSize, on: screen)
        }
        let (h, v) = FloaterPosition.anchors(for: badgeOrigin, badgeSize: model.badgeSize, on: screen)
        model.availableSpaceBelowCrow = max(0, badgeOrigin.y - screen.frame.minY)
        if h != model.horizontalAnchor || v != model.verticalAnchor {
            // Preserve the crow's current screen position while switching internal panel anchors so the slide is seamless.
            let oldRect = FloaterModel.restingBadgeRectInPanel(
                badgeSize: model.badgeSize,
                horizontal: model.horizontalAnchor,
                vertical: model.verticalAnchor
            )
            let currentBadgeOrigin = NSPoint(
                x: panel.frame.origin.x + oldRect.origin.x,
                y: panel.frame.origin.y + oldRect.origin.y
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                model.horizontalAnchor = h
                model.verticalAnchor = v
            }
            if animated {
                panel.setFrameOrigin(panelOrigin(for: currentBadgeOrigin, horizontal: h, vertical: v))
            }
            CATransaction.commit()
        }
        let targetOrigin = panelOrigin(for: badgeOrigin, horizontal: h, vertical: v)
        if animated {
            animatePanelOrigin(to: targetOrigin)
        } else {
            panel.setFrameOrigin(targetOrigin)
            hostingView?.refreshTrackingArea()
            syncMouseInteraction()
        }
    }

    private func animatePanelOrigin(to origin: NSPoint) {
        guard let panel else { return }
        let targetFrame = NSRect(origin: origin, size: panel.frame.size)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.model.isDragging else { return }
                self.hostingView?.refreshTrackingArea()
                self.syncMouseInteraction()
            }
        }
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
    }

    private func targetFallbackScreen() -> NSScreen? {
        screenContaining(point: NSEvent.mouseLocation) ?? NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: Context Menu

    private func buildContextMenu() -> NSMenu? {
        guard let controller else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false

        switch controller.status {
        case .listening:
            let stopItem = makeMenuItem(
                title: String(localized: "Stop & Paste", comment: "Context menu item on the floating companion to finish recording and paste."),
                symbol: "stop.circle.fill",
                action: #selector(menuToggleDictation)
            )
            menu.addItem(stopItem)
            let cancelItem = makeMenuItem(
                title: String(localized: "Cancel Dictation", comment: "Context menu item on the floating companion to discard the current recording."),
                symbol: "xmark.circle",
                action: #selector(menuCancelDictation)
            )
            menu.addItem(cancelItem)
        case .transcribing, .tidying, .rewriting:
            let stopItem = makeMenuItem(
                title: String(localized: "Stop Dictation", comment: "Context menu item on the floating companion to abort an in-progress dictation."),
                symbol: "xmark.circle",
                action: #selector(menuCancelDictation)
            )
            menu.addItem(stopItem)
        case .idle, .error:
            let startItem = makeMenuItem(
                title: String(localized: "Start Dictation", comment: "Context menu item on the floating companion to begin recording."),
                symbol: "mic.fill",
                action: #selector(menuToggleDictation)
            )
            menu.addItem(startItem)
            if controller.conspiracyEnabled || controller.murderMode.isRecording {
                let meetingItem = makeMenuItem(
                    title: controller.murderMode.isRecording
                        ? String(localized: "Show Active Meeting…", comment: "Context menu item to bring up an ongoing Conspiracy recording.")
                        : String(localized: "Start Conspiracy Meeting", comment: "Context menu item on the floating companion to start a new Conspiracy meeting."),
                    symbol: "waveform.and.person.filled",
                    action: #selector(menuStartMurderModeMeeting)
                )
                if let conspiracyIcon = Self.pixelMenuIcon(named: "MurderModeIcon", pointSize: 16) {
                    meetingItem.image = conspiracyIcon
                }
                menu.addItem(meetingItem)
            }
            if controller.quillEnabled {
                let quillOpenItem = makeMenuItem(
                    title: String(localized: "Open Quill", comment: "Context menu item on the floating companion to open the Quill notes window."),
                    symbol: "doc.text",
                    action: #selector(menuOpenQuill)
                )
                quillOpenItem.image = PixelQuillIcon.nsImage(pointSize: 16)
                menu.addItem(quillOpenItem)
                let quillVoiceItem = makeMenuItem(
                    title: String(localized: "New Voice Note", comment: "Context menu item on the floating companion to create a new Quill voice note and start dictating."),
                    symbol: "mic.badge.plus",
                    action: #selector(menuNewQuillVoiceNote)
                )
                quillVoiceItem.image = PixelQuillIcon.nsImage(pointSize: 16)
                menu.addItem(quillVoiceItem)
            }
        case .preparing:
            let busyItem = NSMenuItem(
                title: String(localized: "Preparing Models…", comment: "Disabled context menu item while local models load."),
                action: nil,
                keyEquivalent: ""
            )
            busyItem.isEnabled = false
            menu.addItem(busyItem)
        }

        menu.addItem(.separator())

        let cleanupItem = makeMenuItem(
            title: String(localized: "Clean-up", comment: "Context menu toggle for transcript clean-up."),
            symbol: "sparkles",
            action: #selector(menuToggleCleanup)
        )
        cleanupItem.state = controller.cleanupEnabled ? .on : .off
        cleanupItem.isEnabled = controller.modelsReady
        menu.addItem(cleanupItem)

        if controller.lastInserted != nil {
            let pasteLastItem = makeMenuItem(
                title: String(localized: "Paste Last Dictation", comment: "Context menu item to re-paste the last dictation."),
                symbol: "doc.on.clipboard",
                action: #selector(menuPasteLast)
            )
            menu.addItem(pasteLastItem)
            FloatingPillRecleanMenu.appendItems(
                to: menu,
                controller: controller,
                target: self,
                useRawAction: #selector(menuUseRawLast),
                recleanAction: #selector(menuRecleanLast(_:))
            )
        }

        menu.addItem(.separator())

        let styleSubmenuItem = NSMenuItem(
            title: String(localized: "Overlay Style", comment: "Context menu submenu for picking the dictation overlay style."),
            action: nil,
            keyEquivalent: ""
        )
        styleSubmenuItem.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)
        let styleSubmenu = NSMenu()
        for style in OverlayStyle.allCases {
            let item = NSMenuItem(title: style.localizedName, action: #selector(menuSelectStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = controller.overlayStyle == style ? .on : .off
            item.image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil)
            styleSubmenu.addItem(item)
        }
        styleSubmenuItem.submenu = styleSubmenu
        menu.addItem(styleSubmenuItem)

        if !model.capsuleOnly {
            let companionSubmenuItem = NSMenuItem(
                title: String(localized: "Companion", comment: "Context menu submenu for picking which UK corvid species is your companion."),
                action: nil,
                keyEquivalent: ""
            )
            companionSubmenuItem.image = controller.corvidSpecies.menuThumbnailImage()
                ?? NSImage(systemSymbolName: "bird", accessibilityDescription: nil)
            let companionSubmenu = NSMenu()
            for species in CorvidSpecies.allCases {
                let item = NSMenuItem(title: species.localizedName, action: #selector(menuSelectSpecies(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = species.rawValue
                item.state = controller.corvidSpecies == species ? .on : .off
                item.image = species.menuThumbnailImage()
                companionSubmenu.addItem(item)
            }
            companionSubmenuItem.submenu = companionSubmenu
            menu.addItem(companionSubmenuItem)

            let sizeSubmenuItem = NSMenuItem(
                title: String(localized: "Companion Size", comment: "Context menu submenu for resizing the floating pixel corvid companion."),
                action: nil,
                keyEquivalent: ""
            )
            sizeSubmenuItem.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
            let sizeSubmenu = NSMenu()
            for option in FloaterSize.allCases {
                let item = NSMenuItem(title: option.localizedName, action: #selector(menuSelectSize(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = option.rawValue
                item.state = controller.floaterSize == option ? .on : .off
                sizeSubmenu.addItem(item)
            }
            sizeSubmenuItem.submenu = sizeSubmenu
            menu.addItem(sizeSubmenuItem)

            let resetItem = makeMenuItem(
                title: String(localized: "Reset Position", comment: "Context menu item to snap the floating companion back to bottom-center."),
                symbol: "arrow.counterclockwise",
                action: #selector(menuResetPosition)
            )
            resetItem.isEnabled = savedPosition != nil
            menu.addItem(resetItem)
        }

        menu.addItem(.separator())

        let settingsItem = makeMenuItem(
            title: String(localized: "Settings…", comment: "Context menu item to open Corvanib Settings."),
            symbol: "gearshape",
            action: #selector(menuOpenSettings)
        )
        menu.addItem(settingsItem)

        return menu
    }

    private func makeMenuItem(title: String, symbol: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    private struct MenuIconKey: Hashable {
        let assetName: String
        let pointSize: Int
    }

    private static var cachedPixelMenuIcons: [MenuIconKey: NSImage] = [:]

    private static func pixelMenuIcon(named assetName: String, pointSize: CGFloat) -> NSImage? {
        let key = MenuIconKey(assetName: assetName, pointSize: Int((pointSize * 10).rounded()))
        if let cached = cachedPixelMenuIcons[key] { return cached }
        guard let source = NSImage(named: NSImage.Name(assetName)) else { return nil }
        let targetSize = NSSize(width: pointSize, height: pointSize)
        let rendered = NSImage(size: targetSize, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .none
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        rendered.isTemplate = false
        cachedPixelMenuIcons[key] = rendered
        return rendered
    }

    @objc private func menuToggleDictation() {
        controller?.toggleDictationFromOverlay()
    }

    @objc private func menuCancelDictation() {
        controller?.cancelDictationFromOverlay()
    }

    @objc private func menuToggleCleanup() {
        controller?.cleanupEnabled.toggle()
    }

    @objc private func menuPasteLast() {
        // Dispatch past NSMenu teardown and use the menu-paste path so the previous app regains focus before ⌘V.
        DispatchQueue.main.async { [weak self] in
            self?.controller?.pasteLastDictation(fromMenu: true)
        }
    }

    @objc private func menuUseRawLast() {
        DispatchQueue.main.async { [weak self] in
            self?.controller?.useRawLastDictation(fromMenu: true)
        }
    }

    @objc private func menuRecleanLast(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let model = CleanupModel(rawValue: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.controller?.recleanLastDictation(using: model, fromMenu: true)
        }
    }

    @objc private func menuSelectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = OverlayStyle(rawValue: raw) else { return }
        controller?.overlayStyle = style
    }

    @objc private func menuSelectSpecies(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let species = CorvidSpecies(rawValue: raw) else { return }
        controller?.corvidSpecies = species
    }

    @objc private func menuSelectSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let size = FloaterSize(rawValue: raw) else { return }
        controller?.floaterSize = size
    }

    @objc private func menuStartMurderModeMeeting() {
        keepAppActiveAfterMenu = true
        DispatchQueue.main.async { [weak self] in
            self?.controller?.startMurderModeMeeting()
        }
    }

    @objc private func menuOpenQuill() {
        keepAppActiveAfterMenu = true
        DispatchQueue.main.async { [weak self] in
            self?.controller?.openQuill()
        }
    }

    @objc private func menuNewQuillVoiceNote() {
        keepAppActiveAfterMenu = true
        DispatchQueue.main.async { [weak self] in
            self?.controller?.openQuillAndStartVoiceNote()
        }
    }

    @objc private func menuResetPosition() {
        resetPosition(screen: panel?.screen)
    }

    @objc private func menuOpenSettings() {
        keepAppActiveAfterMenu = true
        controller?.openSettingsWindow()
    }
}

// MARK: - Views

struct FloatingPillView: View {
    @ObservedObject var model: FloaterModel
    @ObservedObject var controller: AppController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.26, dampingFraction: 0.82)
    }

    private var borderStrokeColor: Color {
        switch model.phase {
        case .error:
            return islandRed.opacity(0.48)
        case .pasted:
            return Color.corvanibGreen.opacity(0.36)
        case .listening:
            return Color.corvanibBone.opacity(0.30)
        default:
            return Color.corvanibBone.opacity(0.22)
        }
    }

    private var surfaceFill: Color {
        Color(red: 0.055, green: 0.055, blue: 0.070).opacity(0.95)
    }

    private func swiftUICenter(for appKitRect: NSRect) -> CGPoint {
        CGPoint(x: appKitRect.midX, y: FloaterModel.panelSize.height - appKitRect.midY)
    }

    var body: some View {
        let panelSize = FloaterModel.panelSize
        let crowRect = model.phase == .hidden ? model.restingCrowRect : model.activeCrowRect
        let crowOnRight = model.horizontalAnchor == .trailing

        ZStack(alignment: .topLeading) {
            Color.clear

            Text(verbatim: model.qaStateString)
                .font(.system(size: 1))
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityIdentifier("corvanib-floater-state")
                .accessibilityLabel(Text(verbatim: "corvanib-floater-state"))
                .accessibilityValue(Text(verbatim: model.qaStateString))

            if model.phase != .hidden {
                activeBarLayer(crowOnRight: model.capsuleOnly ? false : crowOnRight)
            }

            if !model.capsuleOnly {
                // Single persistent corvid across resting & active phases — exact same size,
                // smoothly lifting onto the bar's top rim as the bar glides in beneath its talons.
                corvidCompanionLayer(crowRect: crowRect, facingLeft: crowOnRight)
            }
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .animation(animation, value: model.phase)
        .animation(animation, value: model.hasLivePreview)
        .animation(animation, value: model.isHovered)
        .animation(animation, value: model.isDragging)
        .animation(animation, value: model.floaterSize)
        .environment(\.colorScheme, .dark)
    }

    private func corvidCompanionLayer(crowRect: NSRect, facingLeft: Bool) -> some View {
        let isResting = model.phase == .hidden
        return Button {
            guard !model.suppressNextClick else { return }
            if model.phase == .hidden || model.phase == .listening {
                controller.toggleDictationFromOverlay()
            }
        } label: {
            companionCrow(
                size: crowRect.width,
                facingLeft: facingLeft,
                showGroundShadow: isResting
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(FloaterPressButtonStyle(isDragging: model.isDragging))
        .frame(width: crowRect.width, height: crowRect.height)
        .overlay {
            MeteredCrowPizazzOverlay(
                phase: model.phase,
                isHovered: model.isHovered,
                isDragging: model.isDragging,
                isCelebratingPaste: model.isCelebratingPaste,
                meter: controller.audioLevelMeter,
                crowOriginOffset: .zero,
                species: model.corvidSpecies
            )
            .frame(width: crowRect.width + 44, height: crowRect.height + 44)
            .allowsHitTesting(false)
        }
        .scaleEffect(model.isDragging && isResting ? 1.05 : 1.0)
        .position(swiftUICenter(for: crowRect))
        .help(String(localized: "Click to dictate. Drag to move to any edge or corner, or right-click for options.", comment: "Tooltip on the resting floating pixel crow."))
        .accessibilityLabel(String(localized: "Start Dictation", comment: "Accessibility label for the resting floating Corvanib logo."))
    }

    private func activeBarLayer(crowOnRight: Bool) -> some View {
        let barRect = model.activeBarRect
        let shape = RoundedRectangle(cornerRadius: model.cornerRadius, style: .continuous)

        return ZStack {
            shape
                .fill(surfaceFill)
                .overlay(
                    MeteredFloaterBayerSurface(
                        phase: model.phase,
                        meter: controller.audioLevelMeter,
                        crowOnRight: crowOnRight
                    )
                    .clipShape(shape)
                    .allowsHitTesting(false)
                )
                .overlay(
                    shape.fill(
                        LinearGradient(
                            colors: [.white.opacity(0.09), .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .allowsHitTesting(false)
                )
                .overlay(
                    shape.strokeBorder(borderStrokeColor, lineWidth: model.phase == .listening ? 1.0 : 0.85)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.46), radius: 12, y: 4)
                .shadow(
                    color: model.phase == .listening ? Color.corvanibBone.opacity(0.11) : .clear,
                    radius: 9,
                    y: 0
                )

            activePillContent
                .clipShape(shape)
        }
        .frame(width: barRect.width, height: barRect.height)
        .contentShape(shape)
        .position(swiftUICenter(for: barRect))
        .transition(
            model.capsuleOnly
                ? .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: 6))
                : .opacity.combined(with: .scale(scale: 0.96))
        )
    }

    @ViewBuilder private var activePillContent: some View {
        Group {
            switch model.phase {
            case .hidden:
                EmptyView()
            case .listening:
                listeningContent
            case .working(let label):
                workingContent(label: label)
            case .pasted(let preview, let app, let seconds, let verb):
                pastedContent(preview: preview, app: app, seconds: seconds, verb: verb)
            case .error(let title, let message, let action):
                errorContent(title: title, message: message, action: action)
            }
        }
        .id(contentIdentity)
        .transition(.opacity.animation(.easeInOut(duration: 0.13)))
    }

    private var contentIdentity: String {
        switch model.phase {
        case .hidden: "hidden"
        case .listening: "listening"
        case .working: "working"
        case .pasted: "pasted"
        case .error: "error"
        }
    }

    private func companionCrow(size: CGFloat, facingLeft: Bool, showGroundShadow: Bool = false) -> some View {
        MeteredLivingPixelCrow(
            phase: model.phase,
            isHovered: model.isHovered,
            isDragging: model.isDragging,
            isCelebratingPaste: model.isCelebratingPaste,
            meter: controller.audioLevelMeter,
            facingLeft: facingLeft,
            size: size,
            species: model.corvidSpecies,
            showGroundShadow: showGroundShadow,
            needsSetup: !controller.permissionsReady || !controller.modelsReady
        )
    }

    private var listeningContent: some View {
        VStack(spacing: model.hasLivePreview ? 2 : 0) {
            HStack(spacing: 8) {
                FloaterCircleButton(
                    symbol: "xmark",
                    symbolSize: 9.5,
                    diameter: 24,
                    foreground: .white.opacity(0.84),
                    background: .white.opacity(0.11),
                    hoverBackground: .white.opacity(0.22),
                    help: String(localized: "Cancel dictation (Esc)", comment: "Tooltip on the cancel button while the floating companion is listening."),
                    accessibilityLabel: String(localized: "Cancel Dictation", comment: "Accessibility label for discarding a recording from the floating companion.")
                ) {
                    guard !model.suppressNextClick else { return }
                    controller.cancelDictationFromOverlay()
                }

                DitheredAudioWave(controller: controller, dotPitch: 2.0)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)

                ListeningTimer(start: controller.listeningStartedAt, limit: controller.activeMaximumDuration)

                FloaterCircleButton(
                    symbol: "stop.fill",
                    symbolSize: 9.5,
                    diameter: 24,
                    foreground: .white,
                    background: islandRed,
                    hoverBackground: islandRed.opacity(0.85),
                    help: String(localized: "Stop and paste dictation", comment: "Tooltip on the stop button while the floating companion is listening."),
                    accessibilityLabel: String(localized: "Stop and Paste", comment: "Accessibility label for stopping dictation from the floating companion.")
                ) {
                    guard !model.suppressNextClick else { return }
                    controller.toggleDictationFromOverlay()
                }
            }
            .padding(.horizontal, model.hasLivePreview ? 10 : 8)
            .frame(height: 36)

            if model.hasLivePreview {
                LivePreviewLine(text: model.livePreview, fontSize: 11.5)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func workingContent(label: String) -> some View {
        HStack(spacing: 8) {
            IslandSpinner(leadingPadding: 2)
            ShimmerText(text: label)
            if model.isHovered {
                Spacer(minLength: 2)
                FloaterCircleButton(
                    symbol: "xmark",
                    symbolSize: 9,
                    diameter: 20,
                    foreground: .white.opacity(0.75),
                    background: .white.opacity(0.10),
                    hoverBackground: .white.opacity(0.20),
                    help: String(localized: "Stop dictation", comment: "Tooltip on the cancel button while processing."),
                    accessibilityLabel: String(localized: "Stop Dictation", comment: "Accessibility label for stopping an in-progress dictation.")
                ) {
                    guard !model.suppressNextClick else { return }
                    controller.cancelDictationFromOverlay()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, model.isHovered ? 8 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pastedContent(preview: String, app: String?, seconds: Double?, verb: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(preview)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    Text(app.map { "\(verb) · \($0)" } ?? verb)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.corvanibGreen.opacity(0.92))
                        .lineLimit(1)
                    if let seconds {
                        Text(String(format: "%.1f s", seconds))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.42))
                    }
                }
            }
            Spacer(minLength: 4)
            FloatingPillPastedActions(controller: controller) { model.suppressNextClick }
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorContent(title: String, message: String, action: IslandAction?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(islandRed)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    guard !model.suppressNextClick else { return }
                    OverlayPresenter.shared.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Dismiss", comment: "Accessibility label for dismissing an overlay error."))
            }
            HStack(spacing: 8) {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let action {
                    Button {
                        guard !model.suppressNextClick else { return }
                        OverlayPresenter.shared.perform(action)
                    } label: {
                        Text(action.label)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 23)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FloaterCircleButton: View {
    let symbol: String
    let symbolSize: CGFloat
    let diameter: CGFloat
    let foreground: Color
    let background: Color
    let hoverBackground: Color
    let help: String
    let accessibilityLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(hovering ? hoverBackground : background)
                Image(systemName: symbol)
                    .font(.system(size: symbolSize, weight: .bold))
                    .foregroundStyle(foreground)
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
        }
        .buttonStyle(FloaterPressButtonStyle())
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct FloaterPressButtonStyle: ButtonStyle {
    var isDragging: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isDragging
        configuration.label
            .scaleEffect(pressed ? 0.94 : 1)
            .opacity(pressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.1), value: pressed)
    }
}
