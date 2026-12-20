import AppKit
import ApplicationServices
import CorvanibCore
import os

/// Watches the keyboard and the extra mouse buttons for the dictation shortcuts.
///
/// The primary path is a session event tap, which can swallow the event that completes a shortcut so the focused
/// app never sees it (the Globe key would otherwise open the emoji picker, a letter shortcut would type its
/// character and a middle click would open a link). Without Accessibility permission the tap cannot be created,
/// so we fall back to NSEvent monitors, which observe but cannot consume.
///
/// The active `CGEventTap` runs on a dedicated high-priority `CFRunLoop` thread and performs only microsecond
/// lock-protected state updates before returning to WindowServer, handing all app callbacks off asynchronously
/// to the main queue. This ensures AppKit, SwiftUI, Accessibility IPC, or CoreAudio work on the main thread can
/// never stall system-wide keyboard delivery. If macOS still disables the tap repeatedly due to timeouts, a
/// circuit breaker falls back to passive `NSEvent` monitors instead of trapping the keyboard in a re-enable loop.
final class HotkeyMonitor {
    private static let escapeKeyCode = 53
    /// Quick taps of the Fn/Globe key also emit a plain keyDown/keyUp with this code; ignore it for user-activity bailout.
    private static let globeKeyCode = 179
    /// Marker placed on Corvanib's own synthetic key events (such as ⌘C for reading selections) so the tap
    /// passes them through without altering held-modifier tracking.
    static let syntheticEventTag: Int64 = 0x4352564E

    private struct SharedState: Sendable {
        var tracker = ShortcutTracker()
        /// Keys and buttons whose press was consumed, so their repeats, drags and release are consumed too and the app
        /// never sees half a click.
        var swallowedKeys: Set<Int> = []
        var swallowedButtons: Set<Int> = []
        var swallowing: [Shortcut] = []
        var isCapturing = false
        /// Distinguishes overlapping recorders so a retiring recorder cannot cancel a newly started one.
        var captureToken = 0
        var hasCaptureTapHandler = false
        var hasUserActivityHandler = false
        /// Incremented whenever held state is reset or capture changes, so stale async main-queue deliveries are ignored.
        var eventGeneration = 0
        var timeoutGuard = EventTapTimeoutGuard()
        var isFallingBackToPassive = false
        nonisolated(unsafe) var activeTap: CFMachPort?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())
    private let handler: (_ tracker: ShortcutTracker) -> Void

    // Active tap lifecycle resources (main-thread managed; callbacks run on `tapThread`).
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var tapStoppedSemaphore: DispatchSemaphore?
    private var appNapActivity: NSObjectProtocol?
    private var recoveryTask: Task<Void, Never>?

    // Main-thread-only monitors & callbacks.
    private var monitors: [Any] = []
    private var userActivityMonitors: [Any] = []
    /// Set while a shortcut is being recorded: the tap hands it every event and consumes them all, so nothing the
    /// user presses reaches the system (fn would open the emoji picker) and no existing shortcut fires.
    private var capture: ((ShortcutTracker.Input) -> Void)?
    private var activeCaptureToken = 0

    /// Shortcuts whose completing key or button press is swallowed. Modifier-only shortcuts are never swallowed:
    /// consuming a flagsChanged would leave the system's modifier state wrong. Main thread only.
    var swallowing: [Shortcut] {
        get { stateLock.withLock { $0.swallowing } }
        set { stateLock.withLock { $0.swallowing = newValue } }
    }

    var onEscape: (() -> Void)?
    /// Called instead of `handler` when held state is dropped synthetically (e.g. event tap disabled or
    /// shortcut capture started), so callers can stop active holds without treating it as a quick tap.
    var onForceRelease: (() -> Void)?
    /// Optional callback invoked when the user clicks or presses a non-shortcut key while live in-field streaming is active.
    /// Setting this to non-nil temporarily monitors mouse clicks; clearing it to nil removes all overhead.
    var onUserInputActivity: (() -> Void)? {
        didSet {
            let hasHandler = onUserInputActivity != nil
            stateLock.withLock { $0.hasUserActivityHandler = hasHandler }
            updateUserActivityMonitors()
        }
    }

    var isUsingEventTap: Bool { stateLock.withLock { $0.activeTap != nil } }

    init(handler: @escaping (_ tracker: ShortcutTracker) -> Void) {
        self.handler = handler
        // One path at a time, so no event is reported twice.
        if startEventTap() { DiagnosticLog.log(.hotkey, "event tap installed (dedicated thread)") }
        else { DiagnosticLog.log(.hotkey, "event tap unavailable (accessibility?); falling back to passive monitors"); startMonitors() }
    }

    deinit {
        recoveryTask?.cancel()
        stopEventTap()
        stopMonitors()
        stopUserActivityMonitors()
    }

    /// Upgrades from passive NSEvent monitors to an active event tap once Accessibility permission is granted
    /// (or after a timeout circuit-breaker cooldown has elapsed).
    @discardableResult
    func upgradeToEventTap() -> Bool {
        guard !isUsingEventTap else { return true }
        let now = ProcessInfo.processInfo.systemUptime
        let canUpgrade = stateLock.withLock { state -> Bool in
            guard !state.isCapturing else { return false }
            if state.timeoutGuard.isTripped {
                return state.timeoutGuard.shouldAttemptRecovery(at: now)
            }
            return true
        }
        guard canUpgrade else { return false }
        guard startEventTap() else { return false }
        recoveryTask?.cancel()
        recoveryTask = nil
        stopMonitors()
        let wasRecovery = stateLock.withLock { state -> Bool in
            let tripped = state.timeoutGuard.isTripped
            state.timeoutGuard.markRecovered()
            state.isFallingBackToPassive = false
            return tripped
        }
        DiagnosticLog.log(.hotkey, wasRecovery ? "re-installed event tap after timeout cooldown" : "upgraded from passive monitors to event tap")
        return true
    }

    /// Starts handing every key and mouse event to `input` and consuming it. Returns `tapped: false` when there is no
    /// event tap to consume with; the events then still arrive through normal delivery and the shortcuts stay paused.
    func beginCapture(_ input: @escaping (ShortcutTracker.Input) -> Void) -> (token: Int, tapped: Bool) {
        let tapped = isUsingEventTap
        let token = stateLock.withLock { state -> Int in
            state.captureToken &+= 1
            state.isCapturing = true
            state.hasCaptureTapHandler = tapped
            state.tracker.reset()
            state.swallowedKeys.removeAll()
            state.swallowedButtons.removeAll()
            state.eventGeneration &+= 1
            return state.captureToken
        }
        activeCaptureToken = token
        capture = tapped ? input : nil
        notifyForceReleaseOnMain()
        return (token, tapped)
    }

    func endCapture(token: Int) {
        let matched = stateLock.withLock { state -> Bool in
            guard token == state.captureToken else { return false }
            state.isCapturing = false
            state.hasCaptureTapHandler = false
            state.tracker.reset()
            state.swallowedKeys.removeAll()
            state.swallowedButtons.removeAll()
            state.eventGeneration &+= 1
            return true
        }
        guard matched else { return }
        capture = nil
        notifyForceReleaseOnMain()
    }

    /// Forgets any held keys or buttons without emitting a release edge, for when dictation is stopped manually.
    func reset() {
        let (tap, tripped) = stateLock.withLock { state -> (CFMachPort?, Bool) in
            state.tracker.reset()
            state.swallowedKeys.removeAll()
            state.swallowedButtons.removeAll()
            state.eventGeneration &+= 1
            return (state.activeTap, state.timeoutGuard.isTripped)
        }
        if let tap, !tripped, !CGEvent.tapIsEnabled(tap: tap) {
            DiagnosticLog.log(.hotkey, "re-enabling event tap on manual reset")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func notifyForceReleaseOnMain() {
        if let onForceRelease {
            onForceRelease()
        } else {
            let snapshot = stateLock.withLock { $0.tracker }
            handler(snapshot)
        }
    }

    private static func modifiers(_ raw: UInt) -> ShortcutModifiers {
        ShortcutModifiers(rawValue: Int(raw)).intersection(.all)
    }

    // MARK: Event tap (dedicated thread)

    private func startEventTap() -> Bool {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << CGEventMask($1.rawValue) }
        // An active tap (not .listenOnly) is what allows returning nil to consume the event.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        let ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let runLoopBox = OSAllocatedUnfairLock<CFRunLoop?>(initialState: nil)

        stateLock.withLock { state in
            state.activeTap = tap
            state.isFallingBackToPassive = false
        }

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
        thread.name = "com.corvanib.hotkey-tap"
        thread.qualityOfService = .userInteractive
        thread.start()

        ready.wait()
        guard let rl = runLoopBox.withLock({ $0 }) else {
            stateLock.withLock { $0.activeTap = nil }
            CFMachPortInvalidate(tap)
            return false
        }

        self.tapRunLoop = rl
        self.tapThread = thread
        self.tapStoppedSemaphore = stopped

        // Prevent App Nap from throttling this LSUIElement process while it owns an active session event tap;
        // `.userInitiatedAllowingIdleSystemSleep` still allows normal display and system sleep.
        if appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Global dictation shortcut event tap"
            )
        }

        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopWakeUp(rl)
        return true
    }

    private func stopEventTap() {
        if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
        let tap = stateLock.withLock { state -> CFMachPort? in
            let current = state.activeTap
            state.activeTap = nil
            return current
        }
        guard let tap else { return }
        let rl = tapRunLoop
        let stopped = tapStoppedSemaphore
        self.tapRunLoop = nil
        self.tapThread = nil
        self.tapStoppedSemaphore = nil

        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
        // Wait for the dedicated run loop to exit so `hotkeyTapCallback` can never race with teardown/deinit.
        _ = stopped?.wait(timeout: .now() + 1.0)
    }

    private func enterPassiveFallbackAfterTimeouts(recentTimeouts: Int, canRetryAfterCooldown: Bool) {
        if canRetryAfterCooldown {
            DiagnosticLog.log(.hotkey, "event tap timed out \(recentTimeouts) times in a row; falling back to passive monitors (will retry after cooldown)")
        } else {
            DiagnosticLog.log(.hotkey, "event tap timed out repeatedly; staying on passive monitors for this session to keep keyboard responsive")
        }
        stopEventTap()
        if monitors.isEmpty {
            startMonitors()
        }
        notifyForceReleaseOnMain()

        recoveryTask?.cancel()
        recoveryTask = nil
        if canRetryAfterCooldown {
            let cooldown = stateLock.withLock { $0.timeoutGuard.cooldown }
            recoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(cooldown))
                guard !Task.isCancelled, let self else { return }
                self.recoveryTask = nil
                _ = self.upgradeToEventTap()
            }
        }
    }

    /// Runs on `tapThread` (never the main thread). Must remain allocation-light and strictly non-blocking:
    /// no AppKit/SwiftUI, no AX/TCC IPC, no file I/O, and no user callbacks while holding `stateLock`.
    fileprivate func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag { return pass }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            return handleTapDisabled(type: type, pass: pass)
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        let flags = Self.modifiers(UInt(event.flags.rawValue))
        let isAutorepeat = (type == .keyDown) && (event.getIntegerValueField(.keyboardEventAutorepeat) != 0)

        enum TapOutcome {
            case passOnly
            case consumeOnly
            case capture(ShortcutTracker.Input, token: Int)
            case deliver(snapshot: ShortcutTracker, generation: Int, consume: Bool, fireEscape: Bool, fireUserActivity: Bool)
        }

        let outcome: TapOutcome = stateLock.withLock { state in
            if state.isFallingBackToPassive { return .passOnly }
            if state.isCapturing && state.hasCaptureTapHandler {
                let input: ShortcutTracker.Input? = switch type {
                case .flagsChanged: .flagsChanged(keyCode, flags: flags)
                case .keyDown: isAutorepeat ? nil : .keyDown(keyCode, flags: flags)
                case .keyUp: .keyUp(keyCode, flags: flags)
                case .otherMouseDown: .buttonDown(button, flags: flags)
                case .otherMouseUp: .buttonUp(button, flags: flags)
                default: nil
                }
                if let input {
                    return .capture(input, token: state.captureToken)
                }
                return .consumeOnly
            }

            switch type {
            case .flagsChanged:
                state.tracker.apply(.flagsChanged(keyCode, flags: flags))
                return .deliver(snapshot: state.tracker, generation: state.eventGeneration, consume: false, fireEscape: false, fireUserActivity: false)
            case .keyDown:
                // A repeat of a consumed key stays consumed; any other repeat changes nothing.
                if isAutorepeat {
                    return state.swallowedKeys.contains(keyCode) ? .consumeOnly : .passOnly
                }
                state.tracker.apply(.keyDown(keyCode, flags: flags))
                let swallowed = Self.isSwallowedLocked(state, key: keyCode)
                if swallowed { state.swallowedKeys.insert(keyCode) }
                let fireEscape = (keyCode == Self.escapeKeyCode)
                let fireUserActivity = !swallowed && keyCode != Self.escapeKeyCode && keyCode != Self.globeKeyCode && state.hasUserActivityHandler
                return .deliver(snapshot: state.tracker, generation: state.eventGeneration, consume: swallowed, fireEscape: fireEscape, fireUserActivity: fireUserActivity)
            case .keyUp:
                state.tracker.apply(.keyUp(keyCode, flags: flags))
                let consumed = state.swallowedKeys.remove(keyCode) != nil
                return .deliver(snapshot: state.tracker, generation: state.eventGeneration, consume: consumed, fireEscape: false, fireUserActivity: false)
            case .otherMouseDown:
                state.tracker.apply(.buttonDown(button, flags: flags))
                let swallowed = Self.isSwallowedLocked(state, button: button)
                if swallowed { state.swallowedButtons.insert(button) }
                return .deliver(snapshot: state.tracker, generation: state.eventGeneration, consume: swallowed, fireEscape: false, fireUserActivity: false)
            case .otherMouseUp:
                state.tracker.apply(.buttonUp(button, flags: flags))
                let consumed = state.swallowedButtons.remove(button) != nil
                return .deliver(snapshot: state.tracker, generation: state.eventGeneration, consume: consumed, fireEscape: false, fireUserActivity: false)
            case .otherMouseDragged:
                return state.swallowedButtons.contains(button) ? .consumeOnly : .passOnly
            default:
                return .passOnly
            }
        }

        switch outcome {
        case .passOnly:
            return pass
        case .consumeOnly:
            return nil
        case .capture(let input, let token):
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeCaptureToken == token else { return }
                self.capture?(input)
            }
            return nil
        case .deliver(let snapshot, let generation, let consume, let fireEscape, let fireUserActivity):
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let currentGen = self.stateLock.withLock { $0.eventGeneration }
                guard currentGen == generation else { return }
                self.handler(snapshot)
                if fireEscape { self.onEscape?() }
                if fireUserActivity { self.onUserInputActivity?() }
            }
            return consume ? nil : pass
        }
    }

    private func handleTapDisabled(type: CGEventType, pass: Unmanaged<CGEvent>) -> Unmanaged<CGEvent> {
        let isTimeout = (type == .tapDisabledByTimeout)
        let now = ProcessInfo.processInfo.systemUptime

        enum DisableAction {
            case reenable(reason: String)
            case fallback(recentTimeouts: Int, canRetryAfterCooldown: Bool)
            case alreadyFallingBack
        }

        let (action, currentTap): (DisableAction, CFMachPort?) = stateLock.withLock { state in
            state.tracker.reset()
            state.swallowedKeys.removeAll()
            state.swallowedButtons.removeAll()
            state.eventGeneration &+= 1

            let active = state.activeTap
            if state.isFallingBackToPassive {
                return (.alreadyFallingBack, active)
            }
            if isTimeout {
                switch state.timeoutGuard.recordTimeout(at: now) {
                case .reenable(let count):
                    return (.reenable(reason: "callback too slow (#\(count))"), active)
                case .fallbackToPassive(let count, let canRetry):
                    state.isFallingBackToPassive = true
                    return (.fallback(recentTimeouts: count, canRetryAfterCooldown: canRetry), active)
                }
            }
            return (.reenable(reason: "user input"), active)
        }

        switch action {
        case .alreadyFallingBack:
            if let currentTap { CGEvent.tapEnable(tap: currentTap, enable: false) }
        case .reenable(let reason):
            if let currentTap { CGEvent.tapEnable(tap: currentTap, enable: true) }
            DispatchQueue.main.async { [weak self] in
                DiagnosticLog.log(.hotkey, "event tap disabled by the system (\(reason)); re-enabling")
                self?.notifyForceReleaseOnMain()
            }
        case .fallback(let count, let canRetry):
            if let currentTap { CGEvent.tapEnable(tap: currentTap, enable: false) }
            DispatchQueue.main.async { [weak self] in
                self?.enterPassiveFallbackAfterTimeouts(recentTimeouts: count, canRetryAfterCooldown: canRetry)
            }
        }
        return pass
    }

    // MARK: NSEvent fallback

    private func startMonitors() {
        let masks: [NSEvent.EventTypeMask] = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]
        for mask in masks {
            if let token = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] in self?.handle($0) }) { monitors.append(token) }
            if let token = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] in self?.handle($0); return $0 }) { monitors.append(token) }
        }
    }

    private func stopMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }

    private func updateUserActivityMonitors() {
        stopUserActivityMonitors()
        guard onUserInputActivity != nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            self?.onUserInputActivity?()
        }) {
            userActivityMonitors.append(global)
        }
        // Ignore clicks on floating/status-level Corvanib overlays (e.g. clicking Stop on the Floating Pill),
        // while still bailing out if the user clicks inside a normal Corvanib window.
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            if event.window?.level == .normal {
                self?.onUserInputActivity?()
            }
            return event
        }) {
            userActivityMonitors.append(local)
        }
    }

    private func stopUserActivityMonitors() {
        for monitor in userActivityMonitors { NSEvent.removeMonitor(monitor) }
        userActivityMonitors.removeAll()
    }

    private func handle(_ event: NSEvent) {
        let flags = Self.modifiers(event.modifierFlags.rawValue)
        let eventType = event.type
        let isRepeat = (eventType == .keyDown) && event.isARepeat
        let keyCode = (eventType == .keyDown || eventType == .keyUp || eventType == .flagsChanged) ? Int(event.keyCode) : 0
        let buttonNumber = (eventType == .otherMouseDown || eventType == .otherMouseUp) ? event.buttonNumber : 0

        let result: (snapshot: ShortcutTracker, fireEscape: Bool, fireUserActivity: Bool)? = stateLock.withLock { state in
            // Without a tap nothing can be consumed, but a recording must still not trigger the shortcuts.
            guard !state.isCapturing else { return nil }
            var fireEscape = false
            var fireUserActivity = false
            switch eventType {
            case .keyDown:
                guard !isRepeat else { return nil }
                state.tracker.apply(.keyDown(keyCode, flags: flags))
                if keyCode == Self.escapeKeyCode { fireEscape = true }
                if keyCode != Self.escapeKeyCode && keyCode != Self.globeKeyCode && !Self.isSwallowedLocked(state, key: keyCode) && state.hasUserActivityHandler {
                    fireUserActivity = true
                }
            case .keyUp: state.tracker.apply(.keyUp(keyCode, flags: flags))
            case .flagsChanged: state.tracker.apply(.flagsChanged(keyCode, flags: flags))
            case .otherMouseDown: state.tracker.apply(.buttonDown(buttonNumber, flags: flags))
            case .otherMouseUp: state.tracker.apply(.buttonUp(buttonNumber, flags: flags))
            default: return nil
            }
            return (state.tracker, fireEscape, fireUserActivity)
        }

        guard let result else { return }
        handler(result.snapshot)
        if result.fireEscape { onEscape?() }
        if result.fireUserActivity { onUserInputActivity?() }
    }

    // MARK: Swallowing checks (caller must hold `stateLock`)

    /// The press that completes a shortcut is consumed; earlier presses of a chord already reached the app.
    private static func isSwallowedLocked(_ state: SharedState, key keyCode: Int) -> Bool {
        keyCode != Self.escapeKeyCode && state.swallowing.contains { $0.plainKeys.contains(keyCode) && state.tracker.matches($0) }
    }

    private static func isSwallowedLocked(_ state: SharedState, button: Int) -> Bool {
        state.swallowing.contains { $0.buttons.contains(button) && state.tracker.matches($0) }
    }
}

/// C callback for the tap; `userInfo` carries the monitor unretained, so `stopEventTap()` waits for the tap
/// run loop to exit before `deinit` finishes.
private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue().handleTap(type: type, event: event)
}
