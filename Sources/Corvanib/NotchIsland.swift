import AppKit
import ApplicationServices
import SwiftUI
import CorvanibCore

// MARK: - Model

enum IslandAction: Equatable {
    case openMicrophoneSettings, openSetup, openSettings
    var label: String {
        switch self {
        case .openSetup:
            String(localized: "Open Corvanib", comment: "Button in the dictation overlay that brings the app forward.")
        case .openMicrophoneSettings, .openSettings:
            String(localized: "Open Settings", comment: "Button in the dictation overlay that opens Settings.")
        }
    }
}

enum IslandPhase: Equatable {
    case hidden
    case listening
    case working(String)
    case pasted(preview: String, app: String?, seconds: Double?, verb: String)
    case error(title: String, message: String, action: IslandAction?)
}

struct NotchMetrics: Equatable {
    var notchWidth: CGFloat = 186
    var height: CGFloat = 37
    var hasNotch = true

    /// Measured from the screen, never hard-coded: the notch is the gap between the two menu-bar clearance areas.
    @MainActor static func measure(_ screen: NSScreen) -> NotchMetrics {
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return NotchMetrics(notchWidth: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top, hasNotch: true)
        }
        let bar = screen.frame.maxY - screen.visibleFrame.maxY
        return NotchMetrics(notchWidth: 110, height: max(24, bar), hasNotch: false)
    }
}

@MainActor
final class IslandModel: ObservableObject {
    @Published var phase: IslandPhase = .hidden
    @Published var metrics = NotchMetrics()
    @Published var compact = false
    @Published var livePreview = ""

    static let panelWidth: CGFloat = 640
    static let maxExtraHeight: CGFloat = 64

    var hasLivePreview: Bool { phase == .listening && !livePreview.isEmpty }

    var size: CGSize {
        let notch = metrics.notchWidth, h = metrics.height
        if compact {
            let baseWidth = max(notch, 184)
            switch phase {
            case .hidden: return CGSize(width: notch, height: h)
            case .listening: return hasLivePreview ? CGSize(width: max(baseWidth, 256), height: h + 58) : CGSize(width: baseWidth, height: h + 36)
            case .working(let label): return CGSize(width: max(baseWidth, min(Self.compactWorkingWidth(for: label), 256)), height: h + 34)
            case .pasted: return CGSize(width: max(notch + 68, 272), height: h + 40)
            case .error: return CGSize(width: max(notch + 84, 300), height: h + 58)
            }
        }
        switch phase {
        case .hidden: return CGSize(width: notch, height: h)
        case .listening: return CGSize(width: notch + 2 * 144, height: hasLivePreview ? h + 28 : h)
        case .working(let label): return CGSize(width: min(notch + 2 * Self.workingWingWidth(for: label), Self.panelWidth), height: h)
        case .pasted: return CGSize(width: min(notch + 2 * 140, Self.panelWidth), height: h + 38)
        case .error: return CGSize(width: min(notch + 2 * 140, Self.panelWidth), height: h + 46)
        }
    }

    private static let workingFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    /// Right-wing width that fits the sparkles icon, label and padding on one line across localizations.
    static func workingWingWidth(for label: String) -> CGFloat {
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: workingFont]).width)
        return max(92, textWidth + 44)
    }

    static func compactWorkingWidth(for label: String) -> CGFloat {
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: workingFont]).width)
        return textWidth + 72
    }
}

// MARK: - Presenter

@MainActor
final class OverlayPresenter {
    static let shared = OverlayPresenter()
    private let model = IslandModel()
    private var panel: NSPanel?
    private let floater = FloatingPillController()
    private var activeStyle: OverlayStyle = .notch
    private weak var controller: AppController?
    private var dismissTask: Task<Void, Never>?
    private var collapseTask: Task<Void, Never>?
    /// Remembered so hovering the floating pill pauses a pending toast dismissal and resumes it when the pointer leaves.
    private var pendingDismissDelay: Double?
    private var dismissPaused = false
    /// Bumped on every `show` and `hide` so a queued async expansion can never overwrite a later dismissal.
    private var showGeneration = 0
    /// The phase VoiceOver last heard, so a repeated update does not repeat the announcement.
    private var announcedKey: String?

    private init() {
        floater.onDismissTimerPauseChange = { [weak self] paused in
            self?.setDismissPaused(paused)
        }
    }

    private var currentPhase: IslandPhase {
        activeStyle.usesFloatingPanel ? floater.model.phase : model.phase
    }

    func update(controller: AppController) {
        self.controller = controller
        activeStyle = controller.overlayStyle
        #if DEBUG
        if debugHold { return }
        #endif
        if controller.isPracticing {
            hideNotch(immediate: false)
            floater.deactivate()
            return
        }
        switch activeStyle {
        case .notch, .compactNotch:
            floater.deactivate()
            model.compact = (activeStyle == .compactNotch)
            ensurePanel(controller)
        case .floater, .bottomCapsule:
            hideNotch(immediate: true)
            floater.activate(controller: controller, screen: targetScreen(), capsuleOnly: activeStyle == .bottomCapsule)
        }
        switch controller.status {
        case .listening: show(.listening)
        case .transcribing: show(.working(String(localized: "Transcribing…", comment: "Overlay label while speech is being turned into text.")))
        case .tidying: show(.working(String(localized: "Tidying…", comment: "Overlay label while the clean-up model rewrites the transcript.")))
        case .rewriting: show(.working(String(localized: "Rewriting…", comment: "Overlay label while the local language model rewrites selected text.")))
        case .error:
            show(errorPhase(controller))
            scheduleDismiss(after: 6)
        case .idle:
            // Pasted and error states keep their own timers; a bare Idle only ends listening/working.
            switch currentPhase {
            case .listening, .working: scheduleDismiss(after: 0.45)
            default: break
            }
        case .preparing:
            // Only show the island when the user pressed the shortcut after an idle unload; background downloads stay in Settings/menu.
            if controller.isReloadingForDictation {
                show(.working(String(localized: "Loading models…", comment: "Overlay label while local models reload after being unloaded.")))
            }
        }
        updateLiveTranscript(controller: controller)
    }

    /// Switches cleanly between overlay styles at runtime, carrying over any visible dictation phase.
    func updateStyle(controller: AppController) {
        let carriedPhase = currentPhase
        let carriedDelay = pendingDismissDelay
        dismissTask?.cancel()
        collapseTask?.cancel()
        dismissPaused = false
        activeStyle = controller.overlayStyle
        switch activeStyle {
        case .notch, .compactNotch:
            floater.deactivate()
            model.compact = (activeStyle == .compactNotch)
            ensurePanel(controller)
        case .floater, .bottomCapsule:
            hideNotch(immediate: true)
            if !controller.isPracticing {
                floater.activate(controller: controller, screen: targetScreen(), capsuleOnly: activeStyle == .bottomCapsule)
            }
        }
        if !controller.isPracticing, carriedPhase != .hidden {
            if activeStyle.usesFloatingPanel, case .pasted = carriedPhase {
                update(controller: controller)
                return
            }
            show(carriedPhase)
            updateLiveTranscript(controller: controller)
            if let carriedDelay { scheduleDismiss(after: carriedDelay) }
        } else {
            update(controller: controller)
        }
    }

    /// Updates the live partial transcript shown inside the listening overlay.
    func updateLiveTranscript(controller: AppController) {
        let preview = (controller.status == .listening && controller.showLivePreview)
            ? LivePreviewFormatter.displayText(controller.liveTranscript)
            : ""
        if model.livePreview != preview {
            model.livePreview = preview
        }
        floater.updateLivePreview(preview)
    }

    func resetFloaterPosition() {
        floater.resetPosition(screen: targetScreen())
    }

    func updateFloaterSize(_ size: FloaterSize) {
        floater.updateSize(size, screen: targetScreen())
    }

    func updateCorvidSpecies(_ species: CorvidSpecies) {
        floater.updateSpecies(species)
    }

    /// Hides the active state at once, for a dictation the user abandoned (the floater returns to its resting sliver).
    func dismiss() { hide() }

    func showPasted(text: String, appName: String?, seconds: Double?,
                    verb: String = String(localized: "Pasted", comment: "Overlay label after a dictation was pasted into the frontmost app.")) {
        switch activeStyle {
        case .floater:
            dismissTask?.cancel()
            pendingDismissDelay = nil
            showGeneration &+= 1
            announcedKey = nil
            floater.celebratePaste()
            announce(verb)
            return
        case .bottomCapsule:
            hide()
            announce(verb)
            return
        case .notch, .compactNotch:
            break
        }
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        show(.pasted(preview: String(flat.prefix(120)), app: appName, seconds: seconds, verb: verb))
        scheduleDismiss(after: 1.6)
    }

    #if DEBUG
    private var debugHold = false
    func debugShow(_ name: String, controller: AppController, compact: Bool = false) {
        self.controller = controller
        activeStyle = compact ? .compactNotch : .notch
        model.compact = compact
        floater.deactivate()
        ensurePanel(controller)
        debugHold = true
        showDebugPhase(name)
    }

    func debugShowFloater(_ name: String, controller: AppController, capsuleOnly: Bool = false) {
        self.controller = controller
        activeStyle = capsuleOnly ? .bottomCapsule : .floater
        hideNotch(immediate: true)
        floater.activate(controller: controller, screen: targetScreen(), capsuleOnly: capsuleOnly)
        debugHold = true
        if name == "idle" {
            floater.returnToRest()
            floater.debugForceHover(false)
            return
        }
        if name == "hover" {
            floater.returnToRest()
            floater.debugForceHover(true)
            return
        }
        showDebugPhase(name)
    }

    private func showDebugPhase(_ name: String) {
        switch name {
        case "listening", "warning": show(.listening)
        case "working": show(.working("Tidying…"))
        case "rewriting": show(.working("Rewriting…"))
        case "transcribing": show(.working("Transcribing…"))
        case "pasted": show(.pasted(preview: "Pick up oat milk and book the van MOT for Friday.", app: "Notes", seconds: 0.4, verb: "Pasted"))
        case "error": show(.error(title: "No mic", message: "No microphone found. Pick an input.", action: .openMicrophoneSettings))
        default: break
        }
    }
    #endif

    func perform(_ action: IslandAction) {
        switch action {
        case .openMicrophoneSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
        case .openSetup:
            controller?.showOnboarding = true
        case .openSettings:
            controller?.openSettingsWindow()
        }
        hide()
    }

    // MARK: Internals

    private func errorPhase(_ controller: AppController) -> IslandPhase {
        let message = controller.errorMessage ?? String(localized: "Something went wrong.", comment: "Fallback message in the dictation overlay when no error text is available.")
        let failed = String(localized: "Couldn’t dictate", comment: "Title of the dictation overlay when a dictation failed.")
        guard let kind = controller.lastError?.kind else { return .error(title: failed, message: message, action: nil) }
        switch kind {
        case .microphoneDenied:
            return .error(title: String(localized: "No mic access", comment: "Title of the dictation overlay when microphone permission was refused."),
                          message: String(localized: "Corvanib can’t use the microphone.", comment: "Message in the dictation overlay when microphone permission was refused."),
                          action: .openMicrophoneSettings)
        case .noMicrophone:
            return .error(title: String(localized: "No mic", comment: "Title of the dictation overlay when no microphone was found."),
                          message: String(localized: "No microphone found. Pick an input.", comment: "Message in the dictation overlay when no microphone was found."),
                          action: .openMicrophoneSettings)
        case .modelsNotReady:
            return .error(title: String(localized: "Models not ready", comment: "Title of the dictation overlay when the models are still loading."),
                          message: String(localized: "Corvanib is still setting up its local models.", comment: "Message in the dictation overlay when the models are still loading."),
                          action: .openSetup)
        case .microphoneChanged:
            return .error(title: String(localized: "Microphone changed", comment: "Title of the dictation overlay when the audio input changed mid-recording."), message: message, action: nil)
        case .rewriteModelUnavailable:
            return .error(title: String(localized: "No rewrite model", comment: "Title of the dictation overlay when Voice Rewrite is triggered without a rewrite backend available."),
                          message: String(localized: "Turn on Apple Intelligence or add a custom model in Models.", comment: "Message in the dictation overlay when Voice Rewrite needs Apple Intelligence or a custom model."),
                          action: .openSettings)
        case .noSelectedText:
            return .error(title: String(localized: "No text selected", comment: "Title of the dictation overlay when Voice Rewrite is triggered without selected text."),
                          message: String(localized: "Select text first, then use Voice Rewrite.", comment: "Message in the dictation overlay when Voice Rewrite is triggered with no text selected."),
                          action: nil)
        case .busy, .modelChanged, .other:
            return .error(title: failed, message: message, action: nil)
        }
    }

    private func ensurePanel(_ controller: AppController) {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: IslandModel.panelWidth, height: 100), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar + 2
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.isMovableByWindowBackground = false
        p.contentView = NSHostingView(rootView: DictationIsland(model: model, controller: controller))
        panel = p
    }

    private func show(_ phase: IslandPhase) {
        dismissTask?.cancel()
        pendingDismissDelay = nil
        collapseTask?.cancel()
        showGeneration &+= 1
        let generation = showGeneration

        if activeStyle.usesFloatingPanel {
            if let notchPanel = panel {
                notchPanel.orderOut(nil)
                notchPanel.contentView = nil
                panel = nil
            }
            guard let controller else { return }
            if phase != .listening { floater.updateLivePreview("") }
            floater.show(phase, controller: controller, screen: targetScreen())
            announce(phase)
            return
        }

        guard let panel, let screen = targetScreen() else { return }
        if phase != .listening { model.livePreview = "" }
        let metrics = NotchMetrics.measure(screen)
        model.metrics = metrics
        model.compact = (activeStyle == .compactNotch)
        let height = metrics.height + IslandModel.maxExtraHeight
        panel.setFrame(NSRect(x: screen.frame.midX - IslandModel.panelWidth / 2, y: screen.frame.maxY - height, width: IslandModel.panelWidth, height: height), display: false)
        if case .error = phase { panel.ignoresMouseEvents = false } else { panel.ignoresMouseEvents = true }
        if !panel.isVisible { model.phase = .hidden; panel.orderFrontRegardless() }
        if model.phase == .hidden {
            // Let the collapsed shape lay out first so the spring has something to grow from.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.showGeneration == generation else { return }
                self.model.phase = phase
            }
        } else {
            model.phase = phase
        }
        announce(phase)
    }

    /// VoiceOver hears the state changes the island shows visually.
    private func announce(_ phase: IslandPhase) {
        let key = phase.contentKey
        guard key != announcedKey else { return }
        announcedKey = key
        switch phase {
        case .hidden: return
        case .listening: announce(String(localized: "Listening", comment: "Dictation state: the microphone is recording."))
        case .working(let label): announce(label.replacingOccurrences(of: "…", with: ""))
        case .pasted(_, _, _, let verb): announce(verb)
        case .error(let title, _, _): announce(title)
        }
    }

    /// Posts an announcement for something the island does not show, such as the recording hitting its limit.
    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func setDismissPaused(_ paused: Bool) {
        let effectivePaused = activeStyle.usesFloatingPanel && paused
        guard dismissPaused != effectivePaused else { return }
        dismissPaused = effectivePaused
        if effectivePaused {
            dismissTask?.cancel()
            dismissTask = nil
        } else if let remaining = pendingDismissDelay {
            startDismissTimer(after: min(remaining, 1.2))
        }
    }

    private func scheduleDismiss(after seconds: Double) {
        dismissTask?.cancel()
        pendingDismissDelay = seconds
        if activeStyle.usesFloatingPanel && dismissPaused { return }
        startDismissTimer(after: seconds)
    }

    private func startDismissTimer(after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private func hide() {
        dismissTask?.cancel()
        pendingDismissDelay = nil
        showGeneration &+= 1
        announcedKey = nil
        if activeStyle.usesFloatingPanel {
            floater.returnToRest()
            return
        }
        hideNotch(immediate: false)
    }

    private func hideNotch(immediate: Bool) {
        collapseTask?.cancel()
        guard panel?.isVisible == true else {
            model.phase = .hidden
            return
        }
        model.phase = .hidden
        if immediate {
            panel?.orderOut(nil)
            return
        }
        collapseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.4))
            guard !Task.isCancelled, let self, self.model.phase == .hidden else { return }
            self.panel?.orderOut(nil)
        }
    }

    /// Prefers the screen holding the focused window (where text will land), falling back to the pointer's screen.
    private func targetScreen() -> NSScreen? {
        if let screen = focusedWindowScreen() { return screen }
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main
    }

    private func focusedWindowScreen() -> NSScreen? {
        guard AXIsProcessTrusted(), let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let appRef, CFGetTypeID(appRef) == AXUIElementGetTypeID() else { return nil }
        let app = appRef as! AXUIElement
        AXUIElementSetMessagingTimeout(app, 0.25)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else { return nil }
        let window = windowRef as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.25)
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        // Accessibility coordinates start at the primary display's top-left; AppKit screens use bottom-left.
        let center = NSPoint(x: pos.x + size.width / 2, y: primaryHeight - (pos.y + size.height / 2))
        return NSScreen.screens.first { $0.frame.contains(center) }
    }
}

// MARK: - Views

let islandRed = Color(red: 0.88, green: 0.34, blue: 0.36)

struct DictationIsland: View {
    @ObservedObject var model: IslandModel
    @ObservedObject var controller: AppController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = model.size
        ZStack(alignment: .top) {
            UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 0, style: .continuous)
                .fill(Color.black)
                .frame(width: size.width, height: size.height)
                .opacity(model.phase == .hidden && !model.metrics.hasNotch ? 0 : 1)
            Group {
                if model.compact {
                    compactContent
                } else {
                    content
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16, style: .continuous))
        }
        .frame(width: IslandModel.panelWidth, height: model.metrics.height + IslandModel.maxExtraHeight, alignment: .top)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.35, dampingFraction: 0.78), value: model.phase)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.80), value: model.compact)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.30, dampingFraction: 0.82), value: model.hasLivePreview)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var compactContent: some View {
        let h = model.metrics.height
        VStack(spacing: 0) {
            Color.clear.frame(height: h)
            Group {
                switch model.phase {
                case .hidden:
                    Color.clear
                case .listening:
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            NotchCorvidCompanion(
                                phase: .listening,
                                audioLevelMeter: controller.audioLevelMeter,
                                species: controller.corvidSpecies,
                                size: 30
                            )
                            DitheredAudioWave(controller: controller, dotPitch: 2.0)
                                .frame(maxWidth: .infinity)
                                .frame(height: 26)
                            CompactWarningTimer(start: controller.listeningStartedAt, limit: controller.activeMaximumDuration)
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 14)
                        .frame(height: 36)
                        if model.hasLivePreview {
                            LivePreviewLine(text: model.livePreview, fontSize: 11.5)
                                .padding(.horizontal, 14)
                                .frame(height: 22)
                        }
                    }
                case .working(let label):
                    HStack(spacing: 7) {
                        NotchCorvidCompanion(
                            phase: model.phase,
                            audioLevel: 0,
                            species: controller.corvidSpecies,
                            size: 28
                        )
                        ShimmerText(text: label)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                case .pasted(let preview, _, let seconds, _):
                    HStack(spacing: 8) {
                        NotchCorvidCompanion(
                            phase: model.phase,
                            audioLevel: 0,
                            species: controller.corvidSpecies,
                            size: 30
                        )
                        Text(preview).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        if let seconds {
                            Text(String(format: "%.1f s", seconds)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 14)
                    .frame(height: 40)
                case .error(let title, let message, let action):
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "mic.slash").font(.system(size: 11, weight: .semibold)).foregroundStyle(islandRed)
                            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(islandRed).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            Text(message).font(.system(size: 12)).foregroundStyle(.white.opacity(0.92)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            if let action {
                                Button { OverlayPresenter.shared.perform(action) } label: {
                                    Text(action.label).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                                        .padding(.horizontal, 10).frame(height: 24).background(.white.opacity(0.14), in: .capsule)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 58)
                }
            }
            .id("compact-\(model.phase.contentKey)")
            .transition(reduceMotion
                ? .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.1)), removal: .opacity.animation(.easeOut(duration: 0.08)))
                : .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.15).delay(0.14)), removal: .opacity.animation(.easeOut(duration: 0.08))))
        }
    }

    @ViewBuilder private var content: some View {
        let h = model.metrics.height, notch = model.metrics.notchWidth
        Group {
            switch model.phase {
            case .hidden:
                Color.clear
            case .listening:
                VStack(spacing: 0) {
                    row(height: h, notch: notch) {
                        NotchCorvidCompanion(
                            phase: .listening,
                            audioLevelMeter: controller.audioLevelMeter,
                            species: controller.corvidSpecies,
                            size: min(34, h)
                        )
                        Text("Listening").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    } right: {
                        DitheredAudioWave(controller: controller, dotPitch: 2.0)
                            .frame(width: 92, height: 24)
                        ListeningTimer(start: controller.listeningStartedAt, limit: controller.activeMaximumDuration)
                    }
                    if model.hasLivePreview {
                        LivePreviewLine(text: model.livePreview, fontSize: 12.5)
                            .padding(.horizontal, 18)
                            .frame(height: 28)
                    }
                }
            case .working(let label):
                row(height: h, notch: notch) {
                    NotchCorvidCompanion(
                        phase: model.phase,
                        audioLevel: 0,
                        species: controller.corvidSpecies,
                        size: min(34, h)
                    )
                    IslandSpinner(leadingPadding: 2)
                } right: {
                    ShimmerText(text: label)
                }
            case .pasted(let preview, let app, let seconds, let verb):
                VStack(spacing: 0) {
                    row(height: h, notch: notch) {
                        NotchCorvidCompanion(
                            phase: model.phase,
                            audioLevel: 0,
                            species: controller.corvidSpecies,
                            size: min(34, h)
                        )
                    } right: {
                        Text(app.map { "\(verb) · \($0)" } ?? verb).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                    }
                    HStack(spacing: 10) {
                        ZStack {
                            Circle().fill(LinearGradient(colors: [Color.corvanibBone, Color.corvanibAsh], startPoint: .top, endPoint: .bottom))
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.black)
                        }.frame(width: 18, height: 18)
                        Text(preview).font(.system(size: 13.5)).foregroundStyle(.white).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 6)
                        if let seconds { Text(String(format: "%.1f s", seconds)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.white.opacity(0.4)) }
                    }
                    .padding(.horizontal, 18).frame(height: 38)
                }
            case .error(let title, let message, let action):
                VStack(spacing: 0) {
                    row(height: h, notch: notch) {
                        Image(systemName: "mic.slash").font(.system(size: 12, weight: .semibold)).foregroundStyle(islandRed)
                        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(islandRed).lineLimit(1)
                    } right: {
                        NotchCorvidCompanion(
                            phase: model.phase,
                            audioLevel: 0,
                            species: controller.corvidSpecies,
                            size: min(32, h),
                            facingLeft: true
                        )
                    }
                    HStack(spacing: 10) {
                        Text(message).font(.system(size: 13.5)).foregroundStyle(.white).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        if let action {
                            Button { OverlayPresenter.shared.perform(action) } label: {
                                Text(action.label).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 12).frame(height: 26).background(.white.opacity(0.14), in: .capsule)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18).frame(height: 46)
                }
            }
        }
        // Content arrives at ~60% of the shape's expansion; it leaves immediately.
        .id(model.phase.contentKey)
        .transition(reduceMotion
            ? .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.1)), removal: .opacity.animation(.easeOut(duration: 0.08)))
            : .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.15).delay(0.21)), removal: .opacity.animation(.easeOut(duration: 0.08))))
    }

    private func row<L: View, R: View>(height: CGFloat, notch: CGFloat, @ViewBuilder left: () -> L, @ViewBuilder right: () -> R) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) { left() }.padding(.leading, 12).frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: notch)
            HStack(spacing: 8) { right() }.padding(.trailing, 14).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: height)
    }
}

private extension IslandPhase {
    /// Identity for the content cross-fade; changing text inside one state must not re-trigger it.
    var contentKey: String {
        switch self {
        case .hidden: "hidden"
        case .listening: "listening"
        case .working: "working"
        case .pasted: "pasted"
        case .error: "error"
        }
    }
}

private struct NotchCorvidCompanion: View {
    let phase: IslandPhase
    var audioLevel: Float = 0
    var audioLevelMeter: AudioLevelMeter? = nil
    let species: CorvidSpecies
    var size: CGFloat = 32
    var facingLeft: Bool = false

    var body: some View {
        if let meter = audioLevelMeter {
            LiveMeteredNotchCorvid(phase: phase, meter: meter, species: species, size: size, facingLeft: facingLeft)
        } else {
            StaticNotchCorvid(phase: phase, audioLevel: audioLevel, species: species, size: size, facingLeft: facingLeft)
        }
    }
}

private struct LiveMeteredNotchCorvid: View {
    let phase: IslandPhase
    @ObservedObject var meter: AudioLevelMeter
    let species: CorvidSpecies
    let size: CGFloat
    let facingLeft: Bool

    var body: some View {
        StaticNotchCorvid(phase: phase, audioLevel: meter.level, species: species, size: size, facingLeft: facingLeft)
    }
}

private struct StaticNotchCorvid: View {
    let phase: IslandPhase
    let audioLevel: Float
    let species: CorvidSpecies
    let size: CGFloat
    let facingLeft: Bool

    var body: some View {
        LivingPixelCrow(
            phase: phase,
            isHovered: false,
            isDragging: false,
            isCelebratingPaste: false,
            audioLevel: audioLevel,
            facingLeft: facingLeft,
            size: size,
            species: species,
            showGroundShadow: false,
            needsSetup: false
        )
        // Subtle moonlight lift so dark corvids (Carrion Crow, Raven, Rook) stay crisp against pure #000 notch black.
        .shadow(color: Color.corvanibBone.opacity(0.24), radius: 2, x: 0, y: 0)
        .overlay {
            CrowPizazzOverlay(
                phase: phase,
                isHovered: false,
                isDragging: false,
                isCelebratingPaste: false,
                audioLevel: audioLevel,
                crowOriginOffset: CGPoint(x: 0, y: 4),
                species: species
            )
            .frame(width: size + 24, height: size + 16)
            .allowsHitTesting(false)
        }
        .frame(width: size, height: size)
    }
}

struct ListeningTimer: View {
    let start: Date?
    var limit: TimeInterval = DictationPipeline.maximumDuration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let epoch = Date(timeIntervalSinceReferenceDate: 0)
    var body: some View {
        TimelineView(.periodic(from: start ?? Self.epoch, by: 0.5)) { context in
            let countdown = ListeningCountdown(elapsed: context.date.timeIntervalSince(start ?? context.date), limit: limit)
            let dim = countdown.isWarning && !reduceMotion && Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 1
            Text(countdown.formatted)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(countdown.isWarning ? Color.corvanibAmber : .white.opacity(0.6))
                .opacity(dim ? 0.65 : 1)
                .animation(.easeInOut(duration: 0.5), value: dim)
                .fixedSize()
                .onChange(of: countdown.isWarning, initial: true) { _, warning in
                    guard warning else { return }
                    OverlayPresenter.shared.announce(String(localized: "30 seconds left", comment: "VoiceOver: the dictation will stop recording in 30 seconds."))
                }
        }
    }
}

/// Only appears during the final 30-second warning so the compact under-notch strip stays purely the wave at all other times.
private struct CompactWarningTimer: View {
    let start: Date?
    var limit: TimeInterval = DictationPipeline.maximumDuration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let epoch = Date(timeIntervalSinceReferenceDate: 0)
    var body: some View {
        TimelineView(.periodic(from: start ?? Self.epoch, by: 0.5)) { context in
            let countdown = ListeningCountdown(elapsed: context.date.timeIntervalSince(start ?? context.date), limit: limit)
            let dim = countdown.isWarning && !reduceMotion && Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 1
            Group {
                if countdown.isWarning {
                    Text(countdown.formatted)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.corvanibAmber)
                        .opacity(dim ? 0.65 : 1)
                        .animation(.easeInOut(duration: 0.5), value: dim)
                        .fixedSize()
                }
            }
            .onChange(of: countdown.isWarning, initial: true) { _, warning in
                guard warning else { return }
                OverlayPresenter.shared.announce(String(localized: "30 seconds left", comment: "VoiceOver: the dictation will stop recording in 30 seconds."))
            }
        }
    }
}

struct IslandSpinner: View {
    var leadingPadding: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Group {
            if reduceMotion {
                ring(angle: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    ring(angle: context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360)
                }
            }
        }
        .padding(.leading, leadingPadding)
    }

    private func ring(angle: Double) -> some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(Color.corvanibBone, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            .frame(width: 15, height: 15)
            .rotationEffect(.degrees(angle))
    }
}

struct ShimmerText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        if reduceMotion {
            Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1).foregroundStyle(.white)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    .foregroundStyle(LinearGradient(
                        colors: [.white.opacity(0.45), .white, .white.opacity(0.45)],
                        startPoint: UnitPoint(x: phase * 2 - 1, y: 0.5), endPoint: UnitPoint(x: phase * 2, y: 0.5)))
            }
        }
    }
}
