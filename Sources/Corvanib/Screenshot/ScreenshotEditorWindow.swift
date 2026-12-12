import AppKit
import Combine
import CorvanibCore
import SwiftUI

@MainActor
final class ScreenshotEditorWindowController: NSObject, NSWindowDelegate {
    private static let minimumSize = NSSize(width: 820, height: 520)
    private static let topHeaderHeight: CGFloat = 52
    private static let stageHorizontalChrome: CGFloat = 128
    private static let stageVerticalChrome: CGFloat = 160

    private var state: ScreenshotEditorState
    private let onVisibilityChanged: @MainActor (Bool) -> Void

    private var window: NSWindow?
    private var hostingView: NSHostingView<ScreenshotEditorRootView>?
    private var pinnedCancellable: AnyCancellable?
    private var keyMonitor: Any?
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

        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        win.orderFrontRegardless()
    }

    func focusWindow() {
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func replaceState(_ newState: ScreenshotEditorState) {
        state = newState
        if let window {
            let root = ScreenshotEditorRootView(state: newState) { [weak self] in
                guard let self else { return }
                self.state.saveAs(relativeTo: self.window)
            }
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
            window.close()
        }
        window = nil
        hostingView = nil
        notifyVisibility(false)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        state.cancelVoiceAnnotationIfNeeded()
        removeKeyMonitor()
        pinnedCancellable?.cancel()
        pinnedCancellable = nil
        window?.delegate = nil
        window = nil
        hostingView = nil
        notifyVisibility(false)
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
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.isMovableByWindowBackground = false
        win.isReleasedWhenClosed = false
        win.minSize = Self.minimumSize
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        // Unified empty toolbar centers the macOS 26 traffic lights vertically inside the 52pt TalonTopBar.
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("TalonToolbar"))
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        win.toolbar = toolbar
        win.toolbarStyle = .unified

        win.delegate = self

        let contentBounds = NSRect(origin: .zero, size: frame.size)
        let root = ScreenshotEditorRootView(state: state) { [weak self] in
            guard let self else { return }
            self.state.saveAs(relativeTo: self.window)
        }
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
        let fitScale = min(1.0, min(availStageW / imgW, availStageH / imgH))

        let fittedImgW = (imgW * fitScale).rounded(.up)
        let fittedImgH = (imgH * fitScale).rounded(.up)

        let width = min(maxW, max(minimumSize.width, fittedImgW + stageHorizontalChrome))
        let height = min(maxH, max(minimumSize.height, fittedImgH + topHeaderHeight + stageVerticalChrome))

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
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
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
            return event
        }

        // Ignore shortcuts with Option or Control held.
        guard !hasCommand && !hasOption && !hasControl else { return event }

        // 4. Special keys (Delete, Escape, Return)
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
    }
}

// MARK: - Root Editor SwiftUI View

private struct ScreenshotEditorRootView: View {
    @ObservedObject var state: ScreenshotEditorState
    let onSaveAs: () -> Void

    var body: some View {
        ZStack {
            // Subtle adaptive veil over the Liquid Glass window surface.
            TalonUI.stageBackdropTint
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                TalonTopBar(
                    state: state,
                    onSaveAs: onSaveAs
                )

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
        .ignoresSafeArea(.container, edges: .top)
        .tint(.corvanibAccent)
    }
}
