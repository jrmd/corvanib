import AppKit
import Combine
import CorvanibCore
import SwiftUI

@MainActor
final class ScreenshotEditorWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let minimumSize = NSSize(width: 820, height: 520)
    private static let topHeaderHeight: CGFloat = 52
    private static let stageHorizontalChrome: CGFloat = 128
    private static let stageVerticalChrome: CGFloat = 160
    private static let actionsToolbarItemID = NSToolbarItem.Identifier("TalonHeaderActions")

    private var state: ScreenshotEditorState
    private let onVisibilityChanged: @MainActor (Bool) -> Void

    private var window: NSWindow?
    private var hostingView: NSHostingView<ScreenshotEditorRootView>?
    private var toolbarActionsView: TalonToolbarActionsView?
    private var pinnedCancellable: AnyCancellable?
    private var keyMonitor: Any?
    private var scrollMagnifyMonitor: Any?
    private var isCurrentlyVisible = false

    init(
        state: ScreenshotEditorState,
        onVisibilityChanged: @escaping @MainActor (Bool) -> Void
    ) {
        self.state = state
        self.onVisibilityChanged = onVisibilityChanged
        super.init()
    }

    var isEditorKeyWindow: Bool {
        guard let window, window.isVisible else { return false }
        return window.isKeyWindow && NSApp.isActive
    }

    func showWindow() {
        let win: NSWindow
        if let existing = window {
            win = existing
        } else {
            win = buildWindow(for: state)
            window = win
        }

        #if DEBUG
        applyDebugAppearance(to: win)
        #endif
        applyPinnedState(state.isPinned, to: win)
        bindStateObservers()
        installKeyMonitorIfNeeded()

        notifyVisibility(true)

        focusWindow()
    }

    func focusWindow() {
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let verifyFocus: @MainActor () -> Void = { [weak window] in
            guard let window, window.isVisible else { return }
            if !(window.isKeyWindow && NSApp.isActive) {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
        DispatchQueue.main.async(execute: verifyFocus)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: verifyFocus)
    }

    func replaceState(_ newState: ScreenshotEditorState) {
        state = newState
        if let window {
            let root = ScreenshotEditorRootView(state: newState)
            if let hostingView {
                hostingView.rootView = root
            } else {
                let bounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
                let hosting = NSHostingView(rootView: root)
                hosting.sizingOptions = []
                hosting.autoresizingMask = [.width, .height]
                hosting.frame = bounds
                window.contentView = makeGlassContainer(hosting: hosting, frame: bounds)
                hostingView = hosting
            }
            toolbarActionsView?.bind(to: newState)
            let frame = Self.preferredWindowFrame(for: newState.screenshot)
            window.setFrame(frame, display: true, animate: false)
            applyPinnedState(newState.isPinned, to: window)
            bindStateObservers()
        }
    }

    func closeWindow() {
        removeKeyMonitor()
        pinnedCancellable?.cancel()
        pinnedCancellable = nil
        if let window {
            window.delegate = nil
            window.orderOut(nil)
            window.toolbar?.delegate = nil
            window.toolbar = nil
            if let glass = window.contentView as? NSGlassEffectView {
                glass.contentView = nil
            }
            window.contentView = nil
            window.close()
        }
        window = nil
        hostingView = nil
        toolbarActionsView = nil
        notifyVisibility(false)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        state.cancelVoiceAnnotationIfNeeded()
        removeKeyMonitor()
        pinnedCancellable?.cancel()
        pinnedCancellable = nil
        let closing = notification.object as? NSWindow ?? window
        closing?.delegate = nil
        closing?.toolbar?.delegate = nil
        closing?.toolbar = nil
        if let glass = closing?.contentView as? NSGlassEffectView {
            glass.contentView = nil
        }
        closing?.contentView = nil
        window = nil
        hostingView = nil
        toolbarActionsView = nil
        notifyVisibility(false)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.actionsToolbarItemID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.actionsToolbarItemID]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == Self.actionsToolbarItemID else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.isBordered = false
        item.visibilityPriority = .high
        let view: TalonToolbarActionsView
        if let existing = toolbarActionsView {
            view = existing
        } else {
            let created = makeToolbarActionsView(for: state)
            toolbarActionsView = created
            view = created
        }
        item.view = view
        return item
    }

    // MARK: - Window Construction & Sizing

    private func buildWindow(for state: ScreenshotEditorState) -> NSWindow {
        let frame = Self.preferredWindowFrame(for: state.screenshot)
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = String(localized: "Talon", comment: "Window title for the Talon screenshot annotation editor.")
        win.identifier = NSUserInterfaceItemIdentifier("talon")
        win.titleVisibility = .hidden
        // Keep `titlebarAppearsTransparent = false` to avoid a macOS WindowServer bug where
        // dragging across mixed-scale displays teleports the window off the cursor.
        win.titlebarAppearsTransparent = false
        win.titlebarSeparatorStyle = .none
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.isMovableByWindowBackground = false
        win.isReleasedWhenClosed = false
        win.minSize = Self.minimumSize
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        // Unified 52pt toolbar centers the traffic lights on one horizontal line with the Talon
        // brand mark and hosts native AppKit NSButton controls directly in NSToolbarView so every
        // button receives clicks while `titlebarAppearsTransparent = false` keeps dragging rock-solid.
        toolbarActionsView = makeToolbarActionsView(for: state)
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("TalonToolbar"))
        toolbar.allowsUserCustomization = false
        toolbar.allowsDisplayModeCustomization = false
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        win.toolbar = toolbar
        win.toolbarStyle = .unified

        win.delegate = self

        let contentBounds = NSRect(origin: .zero, size: frame.size)
        let root = ScreenshotEditorRootView(state: state)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = contentBounds
        hosting.autoresizingMask = [.width, .height]
        hostingView = hosting

        win.contentView = makeGlassContainer(hosting: hosting, frame: contentBounds)

        win.setFrame(frame, display: true)
        #if DEBUG
        applyDebugAppearance(to: win)
        #endif
        return win
    }

    private func makeToolbarActionsView(for state: ScreenshotEditorState) -> TalonToolbarActionsView {
        TalonToolbarActionsView(state: state) { [weak self] in
            guard let self else { return }
            self.state.saveAs(relativeTo: self.window)
        }
    }

    private func makeGlassContainer(hosting: NSView, frame: NSRect) -> NSGlassEffectView {
        // Warm-tinted macOS 26 Liquid Glass surface matching Murder Mode across Light and Dark appearance.
        let glass = NSGlassEffectView(frame: frame)
        glass.cornerRadius = 0
        glass.tintColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 10 / 255, green: 10 / 255, blue: 14 / 255, alpha: 0.56)
                : NSColor(red: 247 / 255, green: 245 / 255, blue: 242 / 255, alpha: 0.64)
        }
        glass.contentView = hosting
        return glass
    }

    #if DEBUG
    private func applyDebugAppearance(to window: NSWindow) {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-obLight") {
            window.appearance = NSAppearance(named: .aqua)
        } else if args.contains("-obDark") {
            window.appearance = NSAppearance(named: .darkAqua)
        }
    }
    #endif

    private static func preferredWindowFrame(for screenshot: CapturedScreenshot) -> NSRect {
        let targetScreen = ScreenshotGeometry.screen(mostIntersecting: screenshot.sourceScreenFrame)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let maxW = max(minimumSize.width, (visible.width * 0.88).rounded(.down))
        let maxH = max(minimumSize.height, (visible.height * 0.88).rounded(.down))

        let availStageW = max(240, maxW - stageHorizontalChrome)
        let availStageH = max(220, maxH - topHeaderHeight - stageVerticalChrome)

        let imgW = max(1, screenshot.logicalSize.width)
        let imgH = max(1, screenshot.logicalSize.height)
        let isTall = (imgH / imgW) > 2.0
        let width: CGFloat
        let height: CGFloat
        if isTall {
            let fitWidthScale = min(1.0, availStageW / imgW)
            let fittedImgW = (imgW * fitWidthScale).rounded(.up)
            width = min(maxW, max(minimumSize.width, fittedImgW + stageHorizontalChrome))
            height = maxH
        } else {
            let fitScale = min(1.0, min(availStageW / imgW, availStageH / imgH))
            let fittedImgW = (imgW * fitScale).rounded(.up)
            let fittedImgH = (imgH * fitScale).rounded(.up)
            width = min(maxW, max(minimumSize.width, fittedImgW + stageHorizontalChrome))
            height = min(maxH, max(minimumSize.height, fittedImgH + topHeaderHeight + stageVerticalChrome))
        }

        let originX = visible.minX + ((visible.width - width) * 0.5).rounded()
        let originY = visible.minY + ((visible.height - height) * 0.5).rounded()
        return NSRect(x: originX, y: originY, width: width, height: height)
    }

    private func bindStateObservers() {
        pinnedCancellable?.cancel()
        pinnedCancellable = state.$isPinned
            .removeDuplicates()
            .sink { [weak self] pinned in
                guard let self, let window = self.window else { return }
                self.applyPinnedState(pinned, to: window)
            }
    }

    private func applyPinnedState(_ pinned: Bool, to window: NSWindow) {
        window.level = pinned ? .floating : .normal
    }

    private func notifyVisibility(_ visible: Bool) {
        guard isCurrentlyVisible != visible else { return }
        isCurrentlyVisible = visible
        onVisibilityChanged(visible)
    }

    // MARK: - Keyboard Shortcuts

    private func installKeyMonitorIfNeeded() {
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
        }
        if scrollMagnifyMonitor == nil {
            scrollMagnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self else { return event }
                return self.handleScrollOrMagnify(event)
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = scrollMagnifyMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMagnifyMonitor = nil
        }
    }

    private func handleScrollOrMagnify(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, state.editingTextItemID == nil else { return event }
        let contentBounds = window.contentLayoutRect
        let loc = event.locationInWindow
        let inStage = loc.y < (window.frame.height - Self.topHeaderHeight) && contentBounds.contains(loc)
        guard inStage else { return event }

        switch event.type {
        case .magnify:
            let factor = max(0.5, 1.0 + event.magnification)
            state.setCustomZoom(state.lastRenderedScale * factor)
            return nil

        case .scrollWheel:
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.contains(.command) {
                let dy = event.scrollingDeltaY
                if abs(dy) > 0.01 {
                    let factor = dy > 0 ? 1.06 : (1.0 / 1.06)
                    state.setCustomZoom(state.lastRenderedScale * factor)
                }
                return nil
            }
            let canScroll = state.lastMaxScroll.width > 0.5 || state.lastMaxScroll.height > 0.5
            guard canScroll else { return event }
            let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 24.0
            let dx = -event.scrollingDeltaX * mult
            let dy = -event.scrollingDeltaY * mult
            state.scrollBy(dx: dx, dy: dy)
            return nil

        default:
            return event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = modifiers.contains(.command)
        let hasShift = modifiers.contains(.shift)
        let hasOption = modifiers.contains(.option)
        let hasControl = modifiers.contains(.control)
        let keyCode = event.keyCode
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // 0. Universal Copy & Close shortcut (⌘↵) works from every mode
        //    (inline text editing, pending crop, active voice recording, or idle).
        if hasCommand && !hasShift && !hasOption && !hasControl && (keyCode == 36 || keyCode == 76) {
            if state.selectedTool == .crop && state.draftCropRect != nil {
                state.applyCrop()
            }
            state.copyAndClose()
            return nil
        }

        let isTypingText = state.editingTextItemID != nil || (window.firstResponder is NSTextView)

        // 1. Active voice recording / transcribing controls
        if state.voicePhase.isRecording {
            if keyCode == 53 { // Escape
                state.cancelVoiceAnnotation()
                return nil
            }
            if !isTypingText && (keyCode == 49 || keyCode == 36 || keyCode == 76) { // Space / Return / Enter
                state.stopVoiceAnnotation()
                return nil
            }
        } else if state.voicePhase.isTranscribing, keyCode == 53 {
            state.cancelVoiceAnnotation()
            return nil
        }

        // 2. While editing inline text, preserve normal typing & standard text commands
        if isTypingText {
            if keyCode == 53 { // Escape finishes inline edit (removes empty new text box)
                state.commitEditingText()
                return nil
            }
            if hasCommand && !hasOption && !hasControl && chars == "s" {
                if hasShift {
                    state.saveAs(relativeTo: window)
                } else {
                    state.saveQuick()
                }
                return nil
            }
            return event
        }

        // 3. Command shortcuts
        if hasCommand && !hasOption && !hasControl {
            if chars == "w" && !hasShift {
                window.performClose(nil)
                return nil
            }
            if chars == "z" {
                if hasShift {
                    state.redo()
                } else {
                    state.undo()
                }
                return nil
            }
            if chars == "c" && !hasShift {
                state.copyToClipboard()
                return nil
            }
            if chars == "s" {
                if hasShift {
                    state.saveAs(relativeTo: window)
                } else {
                    state.saveQuick()
                }
                return nil
            }
            if chars == "=" || chars == "+" {
                state.zoomIn()
                return nil
            }
            if chars == "-" || chars == "_" {
                state.zoomOut()
                return nil
            }
            if chars == "0" && !hasShift {
                state.resetZoom()
                return nil
            }
            if chars == "1" && !hasShift {
                state.zoomActualSize()
                return nil
            }
            return event
        }

        // Ignore shortcuts with Option or Control held.
        guard !hasCommand && !hasOption && !hasControl else { return event }

        // 4. Special keys (Delete, Escape, Return, Scroll Navigation)
        if keyCode == 116 { // Page Up
            state.scrollPage(direction: -1)
            return nil
        }
        if keyCode == 121 { // Page Down
            state.scrollPage(direction: 1)
            return nil
        }
        if keyCode == 115 { // Home
            state.scrollToTop()
            return nil
        }
        if keyCode == 119 { // End
            state.scrollToBottom()
            return nil
        }
        if keyCode == 51 || keyCode == 117 { // Backspace / Forward Delete
            if state.selectedItemID != nil {
                state.deleteSelected()
                return nil
            }
        }

        if keyCode == 53 { // Escape
            if state.selectedTool == .crop {
                state.cancelCrop()
                return nil
            }
            if state.selectedItemID != nil {
                state.selectItem(nil)
                return nil
            }
            return event
        }

        if (keyCode == 36 || keyCode == 76) && state.selectedTool == .crop {
            state.applyCrop()
            return nil
        }

        // 5. Single-key tool shortcuts
        if !hasShift, let tool = Self.tool(forKey: chars) {
            state.selectTool(tool)
            return nil
        }

        return event
    }

    private static func tool(forKey key: String) -> AnnotationTool? {
        switch key {
        case "v": .select
        case "a": .arrow
        case "r": .rectangle
        case "o": .ellipse
        case "p": .freehand
        case "h": .highlighter
        case "t": .text
        case "m": .voiceCallout
        case "b": .blur
        case "s": .spotlight
        case "c": .crop
        default: nil
        }
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = scrollMagnifyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

// MARK: - Native AppKit Toolbar Actions Cluster

/// Native AppKit `NSButton`-backed trailing header controls hosted directly inside Talon's unified
/// `NSToolbar`. Using real `NSControl`s avoids macOS 26/27 `NSToolbarItemViewer` click interception
/// and `GlassEffectContainer` width clipping while matching Talon's exact visual design.
@MainActor
private final class TalonToolbarActionsView: NSView {
    private weak var state: ScreenshotEditorState?
    private let onSaveAs: () -> Void
    private var cancellables: Set<AnyCancellable> = []

    private let undoButton: TalonInnerCapsuleButton
    private let redoButton: TalonInnerCapsuleButton
    private let undoRedoCapsule: TalonSplitCapsuleContainer
    private let pinButton: TalonStandaloneCapsuleButton
    private let saveButton: TalonInnerCapsuleButton
    private let saveMenuButton: TalonInnerCapsuleButton
    private let saveSplitCapsule: TalonSplitCapsuleContainer
    private let copyButton: TalonStandaloneCapsuleButton
    private let copyAndCloseButton: TalonPrimaryCapsuleButton

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(state: ScreenshotEditorState, onSaveAs: @escaping () -> Void) {
        self.onSaveAs = onSaveAs

        undoButton = TalonInnerCapsuleButton(
            symbolName: "arrow.uturn.backward",
            symbolPointSize: 12,
            symbolWeight: .semibold,
            title: nil,
            fixedWidth: 28
        )
        redoButton = TalonInnerCapsuleButton(
            symbolName: "arrow.uturn.forward",
            symbolPointSize: 12,
            symbolWeight: .semibold,
            title: nil,
            fixedWidth: 28
        )
        undoRedoCapsule = TalonSplitCapsuleContainer(leading: undoButton, trailing: redoButton)

        pinButton = TalonStandaloneCapsuleButton(
            symbolName: "pin",
            title: String(localized: "Pin", comment: "Toggle button to float the Talon window above other windows.")
        )

        saveButton = TalonInnerCapsuleButton(
            symbolName: "square.and.arrow.down",
            symbolPointSize: 11.5,
            symbolWeight: .semibold,
            title: String(localized: "Save", comment: "Quick-save screenshot PNG button."),
            leadingPadding: 9,
            trailingPadding: 7
        )
        saveMenuButton = TalonInnerCapsuleButton(
            symbolName: "chevron.down",
            symbolPointSize: 9,
            symbolWeight: .bold,
            title: nil,
            fixedWidth: 22,
            secondaryTint: true
        )
        saveSplitCapsule = TalonSplitCapsuleContainer(leading: saveButton, trailing: saveMenuButton)

        copyButton = TalonStandaloneCapsuleButton(
            symbolName: "doc.on.doc",
            title: String(localized: "Copy", comment: "Copy annotated screenshot to clipboard button.")
        )

        copyAndCloseButton = TalonPrimaryCapsuleButton(
            title: String(localized: "Copy & Close", comment: "Primary button that copies the screenshot and closes the editor."),
            shortcutHint: "⌘↵"
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        undoButton.toolTip = String(localized: "Undo (⌘Z)", comment: "Tooltip for Undo annotation button.")
        redoButton.toolTip = String(localized: "Redo (⇧⌘Z)", comment: "Tooltip for Redo annotation button.")
        saveButton.toolTip = String(localized: "Save PNG (⌘S)", comment: "Tooltip for saving the screenshot directly to the screenshots folder.")
        saveMenuButton.toolTip = String(localized: "Save options (⇧⌘S for Save As…)", comment: "Tooltip for Save menu chevron.")
        copyButton.toolTip = String(localized: "Copy PNG (⌘C)", comment: "Tooltip for copying the screenshot to clipboard.")
        copyAndCloseButton.toolTip = String(localized: "Copy & Close (⌘↵)", comment: "Tooltip for copying the screenshot and closing the editor.")

        undoButton.onClick = { [weak self] in self?.state?.undo() }
        redoButton.onClick = { [weak self] in self?.state?.redo() }
        pinButton.onClick = { [weak self] in self?.state?.isPinned.toggle() }
        saveButton.onClick = { [weak self] in self?.state?.saveQuick() }
        saveMenuButton.onClick = { [weak self] in self?.presentSaveMenu() }
        copyButton.onClick = { [weak self] in self?.state?.copyToClipboard() }
        copyAndCloseButton.onClick = { [weak self] in
            guard let state = self?.state else { return }
            if state.selectedTool == .crop && state.draftCropRect != nil {
                state.applyCrop()
            }
            state.copyAndClose()
        }

        let stack = NSStackView(views: [
            undoRedoCapsule,
            pinButton,
            saveSplitCapsule,
            copyButton,
            copyAndCloseButton,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 36),
        ])

        bind(to: state)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func bind(to newState: ScreenshotEditorState) {
        cancellables.removeAll()
        state = newState
        applyState(canUndo: newState.canUndo, canRedo: newState.canRedo, isPinned: newState.isPinned)

        newState.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let s = self.state else { return }
                self.applyState(canUndo: s.canUndo, canRedo: s.canRedo, isPinned: s.isPinned)
            }
            .store(in: &cancellables)
    }

    private var lastAppliedState: (canUndo: Bool, canRedo: Bool, isPinned: Bool)?

    private func applyState(canUndo: Bool, canRedo: Bool, isPinned: Bool) {
        if let last = lastAppliedState, last == (canUndo, canRedo, isPinned) {
            return
        }
        lastAppliedState = (canUndo, canRedo, isPinned)
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        pinButton.isAccentHighlighted = isPinned
        pinButton.symbolName = isPinned ? "pin.fill" : "pin"
        pinButton.toolTip = isPinned
            ? String(localized: "Unpin window", comment: "Tooltip to stop floating the screenshot editor above other windows.")
            : String(localized: "Pin on top", comment: "Tooltip to float the screenshot editor above other windows.")
    }

    private func presentSaveMenu() {
        let menu = NSMenu()
        let quick = NSMenuItem(
            title: String(localized: "Save (⌘S)", comment: "Menu item to save screenshot to default folder."),
            action: #selector(handleMenuQuickSave),
            keyEquivalent: ""
        )
        quick.target = self
        menu.addItem(quick)

        let saveAs = NSMenuItem(
            title: String(localized: "Save As… (⇧⌘S)", comment: "Menu item to open Save As panel for screenshot."),
            action: #selector(handleMenuSaveAs),
            keyEquivalent: ""
        )
        saveAs.target = self
        menu.addItem(saveAs)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: saveMenuButton.bounds.height + 4), in: saveMenuButton)
    }

    @objc private func handleMenuQuickSave() {
        state?.saveQuick()
    }

    @objc private func handleMenuSaveAs() {
        onSaveAs()
    }
}

@MainActor
private final class TalonSplitCapsuleContainer: NSView {
    private let divider = NSView()

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(leading: NSView, trailing: NSView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true

        let row = NSStackView(views: [leading, divider, trailing])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 14),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    private func updateChrome() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.10)
            : NSColor.white.withAlphaComponent(0.74)).cgColor
        layer?.borderWidth = 0.85
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.18)
            : NSColor.black.withAlphaComponent(0.14)).cgColor
        divider.layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.12)).cgColor
    }
}

@MainActor
private final class TalonInnerCapsuleButton: NSButton {
    var onClick: (() -> Void)?
    private let symbolName: String
    private let symbolPointSize: CGFloat
    private let symbolWeight: NSFont.Weight
    private let labelTitle: String?
    private let fixedWidth: CGFloat?
    private let leadingPadding: CGFloat
    private let trailingPadding: CGFloat
    private let secondaryTint: Bool
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    init(
        symbolName: String,
        symbolPointSize: CGFloat,
        symbolWeight: NSFont.Weight,
        title: String?,
        fixedWidth: CGFloat? = nil,
        leadingPadding: CGFloat = 0,
        trailingPadding: CGFloat = 0,
        secondaryTint: Bool = false
    ) {
        self.symbolName = symbolName
        self.symbolPointSize = symbolPointSize
        self.symbolWeight = symbolWeight
        self.labelTitle = title
        self.fixedWidth = fixedWidth
        self.leadingPadding = leadingPadding
        self.trailingPadding = trailingPadding
        self.secondaryTint = secondaryTint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.masksToBounds = true
        target = self
        action = #selector(handleAction)
        if let fixedWidth {
            widthAnchor.constraint(equalToConstant: fixedWidth).isActive = true
        }
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        if let fixedWidth {
            return NSSize(width: fixedWidth, height: 24)
        }
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + leadingPadding + trailingPadding, height: 24)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func handleAction() {
        onClick?()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        alphaValue = isEnabled ? 1.0 : 0.34
        let hoverFill = isDark
            ? NSColor.white.withAlphaComponent(0.12)
            : NSColor.black.withAlphaComponent(0.075)
        layer?.backgroundColor = (isHovered && isEnabled) ? hoverFill.cgColor : NSColor.clear.cgColor

        let fg: NSColor
        if secondaryTint {
            fg = isDark ? NSColor.white.withAlphaComponent(0.68) : NSColor.black.withAlphaComponent(0.56)
        } else {
            fg = isDark ? NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.93, alpha: 1) : NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.13, alpha: 1)
        }

        let symConfig = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: labelTitle ?? symbolName)?
            .withSymbolConfiguration(symConfig)
        contentTintColor = fg
        image = img

        if let labelTitle {
            imagePosition = .imageLeading
            imageHugsTitle = true
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: fg,
            ]
            attributedTitle = NSAttributedString(string: " " + labelTitle, attributes: attrs)
        } else {
            imagePosition = .imageOnly
            title = ""
        }
        invalidateIntrinsicContentSize()
    }
}

@MainActor
private final class TalonStandaloneCapsuleButton: NSButton {
    var onClick: (() -> Void)?
    var symbolName: String {
        didSet { updateAppearance() }
    }
    var isAccentHighlighted: Bool = false {
        didSet { updateAppearance() }
    }

    private let labelTitle: String
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(symbolName: String, title: String) {
        self.symbolName = symbolName
        self.labelTitle = title
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.masksToBounds = true
        imagePosition = .imageLeading
        imageHugsTitle = true
        target = self
        action = #selector(handleAction)
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 24, height: 30)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func handleAction() {
        onClick?()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let amber = NSColor(calibratedRed: 0.92, green: 0.68, blue: 0.24, alpha: 1)

        let fill: NSColor
        let stroke: NSColor
        let fg: NSColor
        if isAccentHighlighted {
            fill = amber.withAlphaComponent(isHovered ? (isDark ? 0.28 : 0.24) : (isDark ? 0.18 : 0.16))
            stroke = amber.withAlphaComponent(isDark ? 0.48 : 0.45)
            fg = isDark
                ? NSColor(calibratedRed: 0.922, green: 0.773, blue: 0.502, alpha: 1)
                : NSColor(calibratedRed: 0.640, green: 0.431, blue: 0.110, alpha: 1)
        } else {
            fill = isDark
                ? NSColor.white.withAlphaComponent(isHovered ? 0.17 : 0.10)
                : NSColor.white.withAlphaComponent(isHovered ? 0.94 : 0.74)
            stroke = isDark
                ? NSColor.white.withAlphaComponent(0.18)
                : NSColor.black.withAlphaComponent(0.14)
            fg = isDark
                ? NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.93, alpha: 1)
                : NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.13, alpha: 1)
        }

        layer?.backgroundColor = fill.cgColor
        layer?.borderWidth = 0.85
        layer?.borderColor = stroke.cgColor

        let symConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: labelTitle)?
            .withSymbolConfiguration(symConfig)
        contentTintColor = fg

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: fg,
        ]
        attributedTitle = NSAttributedString(string: " " + labelTitle, attributes: attrs)
        invalidateIntrinsicContentSize()
    }
}

@MainActor
private final class TalonPrimaryCapsuleButton: NSButton {
    var onClick: (() -> Void)?
    private let labelTitle: String
    private let shortcutHint: String
    private let gradientLayer = CAGradientLayer()
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(title: String, shortcutHint: String) {
        self.labelTitle = title
        self.shortcutHint = shortcutHint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        layer?.insertSublayer(gradientLayer, at: 0)

        imagePosition = .imageLeading
        imageHugsTitle = true
        target = self
        action = #selector(handleAction)
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 28, height: 30)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        gradientLayer.cornerRadius = bounds.height / 2
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func handleAction() {
        onClick?()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let topColor: NSColor
        let bottomColor: NSColor
        let fg: NSColor
        if isDark {
            topColor = isHovered
                ? NSColor(calibratedRed: 0.99, green: 0.985, blue: 0.965, alpha: 1)
                : NSColor(calibratedRed: 0.965, green: 0.953, blue: 0.925, alpha: 1)
            bottomColor = isHovered
                ? NSColor(calibratedRed: 0.92, green: 0.905, blue: 0.87, alpha: 1)
                : NSColor(calibratedRed: 0.88, green: 0.862, blue: 0.822, alpha: 1)
            fg = NSColor(calibratedRed: 0.047, green: 0.047, blue: 0.059, alpha: 1)
        } else {
            topColor = isHovered
                ? NSColor(calibratedRed: 0.19, green: 0.19, blue: 0.23, alpha: 1)
                : NSColor(calibratedRed: 0.145, green: 0.145, blue: 0.18, alpha: 1)
            bottomColor = NSColor(calibratedRed: 0.075, green: 0.075, blue: 0.095, alpha: 1)
            fg = NSColor(calibratedRed: 0.957, green: 0.945, blue: 0.929, alpha: 1)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = [topColor.cgColor, bottomColor.cgColor]
        CATransaction.commit()
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.30 : 0.16).cgColor

        let symConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: labelTitle)?
            .withSymbolConfiguration(symConfig)
        contentTintColor = fg

        let text = NSMutableAttributedString(
            string: " " + labelTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: fg,
            ]
        )
        text.append(NSAttributedString(
            string: "  " + shortcutHint,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: fg.withAlphaComponent(0.68),
            ]
        ))
        attributedTitle = text
        invalidateIntrinsicContentSize()
    }
}

// MARK: - Root Editor SwiftUI View

private struct ScreenshotEditorRootView: View {
    @ObservedObject var state: ScreenshotEditorState

    var body: some View {
        ZStack {
            // Subtle adaptive veil over the Liquid Glass window surface.
            TalonUI.stageBackdropTint
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                TalonTopBar()

                ZStack(alignment: .bottom) {
                    // Corvanib's signature 4x4 Bayer ordered-dither mist stays strictly inside
                    // the canvas stage so the top header remains crisp and high-contrast.
                    DitheredBackdrop()
                        .allowsHitTesting(false)

                    ScreenshotCanvasView(state: state)
                        .id(ObjectIdentifier(state))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    TalonBottomDock(state: state)
                        .padding(.bottom, 16)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        }
        .overlay(alignment: .topLeading) {
            let dimensions = "\(state.screenshot.image.width)x\(state.screenshot.image.height)@\(String(format: "%.1f", Double(state.screenshot.displayScale)))x;logical=\(Int(round(state.screenshot.logicalSize.width)))x\(Int(round(state.screenshot.logicalSize.height)))"
            Text(verbatim: dimensions)
                .font(.system(size: 1))
                .lineLimit(1)
                .frame(width: 1, height: 1)
                .clipped()
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityIdentifier("talon-capture-dimensions")
                .accessibilityLabel(Text(verbatim: "talon-capture-dimensions"))
                .accessibilityValue(Text(verbatim: dimensions))
        }
        .ignoresSafeArea(.container, edges: .top)
        .tint(.corvanibAccent)
    }
}
