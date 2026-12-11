import AppKit
import ApplicationServices
import CorvanibCore

/// Watches the keyboard and the extra mouse buttons for the dictation shortcuts.
///
/// The primary path is a session event tap, which can swallow the event that completes a shortcut so the focused
/// app never sees it (the Globe key would otherwise open the emoji picker, a letter shortcut would type its
/// character and a middle click would open a link). Without Accessibility permission the tap cannot be created,
/// so we fall back to NSEvent monitors, which observe but cannot consume.
///
/// Every event updates a `ShortcutTracker` and then calls `handler` with it; deciding what a shortcut means is the
/// caller's job. Main thread only: the tap callback runs on the main run loop, so `swallowing` and `onEscape`
/// are read and written there without locking.
final class HotkeyMonitor {
    private static let escapeKeyCode = 53
    /// Quick taps of the Fn/Globe key also emit a plain keyDown/keyUp with this code; ignore it for user-activity bailout.
    private static let globeKeyCode = 179
    /// Marker placed on Corvanib's own synthetic key events (such as ⌘C for reading selections) so the tap
    /// passes them through without altering held-modifier tracking.
    static let syntheticEventTag: Int64 = 0x4352564E

    private let handler: (_ tracker: ShortcutTracker) -> Void
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var monitors: [Any] = []
    private var userActivityMonitors: [Any] = []
    private var tracker = ShortcutTracker()
    /// Keys and buttons whose press was consumed, so their repeats, drags and release are consumed too and the app
    /// never sees half a click.
    private var swallowedKeys: Set<Int> = []
    private var swallowedButtons: Set<Int> = []
    /// Set while a shortcut is being recorded: the tap hands it every event and consumes them all, so nothing the
    /// user presses reaches the system (fn would open the emoji picker) and no existing shortcut fires.
    private var capture: ((ShortcutTracker.Input) -> Void)?
    private var isCapturing = false
    /// Distinguishes overlapping recorders so a retiring recorder cannot cancel a newly started one.
    private var captureToken = 0

    /// Shortcuts whose completing key or button press is swallowed. Modifier-only shortcuts are never swallowed:
    /// consuming a flagsChanged would leave the system's modifier state wrong. Main thread only.
    var swallowing: [Shortcut] = []
    var onEscape: (() -> Void)?
    /// Called instead of `handler` when held state is dropped synthetically (e.g. event tap disabled or
    /// shortcut capture started), so callers can stop active holds without treating it as a quick tap.
    var onForceRelease: (() -> Void)?
    /// Optional callback invoked when the user clicks or presses a non-shortcut key while live in-field streaming is active.
    /// Setting this to non-nil temporarily monitors mouse clicks; clearing it to nil removes all overhead.
    var onUserInputActivity: (() -> Void)? {
        didSet { updateUserActivityMonitors() }
    }

    var isUsingEventTap: Bool { tap != nil }

    init(handler: @escaping (_ tracker: ShortcutTracker) -> Void) {
        self.handler = handler
        // One path at a time, so no event is reported twice.
        if startEventTap() { DiagnosticLog.log(.hotkey, "event tap installed") }
        else { DiagnosticLog.log(.hotkey, "event tap unavailable (accessibility?); falling back to passive monitors"); startMonitors() }
    }

    deinit {
        stopEventTap()
        stopMonitors()
        stopUserActivityMonitors()
    }

    /// Upgrades from passive NSEvent monitors to an active event tap once Accessibility permission is granted.
    @discardableResult
    func upgradeToEventTap() -> Bool {
        guard !isUsingEventTap, !isCapturing else { return isUsingEventTap }
        guard startEventTap() else { return false }
        stopMonitors()
        DiagnosticLog.log(.hotkey, "upgraded from passive monitors to event tap")
        return true
    }

    /// Starts handing every key and mouse event to `input` and consuming it. Returns `tapped: false` when there is no
    /// event tap to consume with; the events then still arrive through normal delivery and the shortcuts stay paused.
    func beginCapture(_ input: @escaping (ShortcutTracker.Input) -> Void) -> (token: Int, tapped: Bool) {
        captureToken &+= 1
        isCapturing = true
        releaseEverything()
        capture = isUsingEventTap ? input : nil
        return (captureToken, isUsingEventTap)
    }

    func endCapture(token: Int) {
        guard token == captureToken else { return }
        isCapturing = false
        capture = nil
        releaseEverything()
    }

    /// Forgets any held keys or buttons without emitting a release edge, for when dictation is stopped manually.
    func reset() {
        tracker.reset()
        swallowedKeys.removeAll()
        swallowedButtons.removeAll()
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            DiagnosticLog.log(.hotkey, "re-enabling event tap on manual reset")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    /// Forgets what was held, since events were missed, and lets any active shortcut end.
    private func releaseEverything() {
        tracker.reset()
        swallowedKeys.removeAll()
        swallowedButtons.removeAll()
        if let onForceRelease { onForceRelease() } else { handler(tracker) }
    }

    private static func modifiers(_ raw: UInt) -> ShortcutModifiers {
        ShortcutModifiers(rawValue: Int(raw)).intersection(.all)
    }

    // MARK: Event tap

    private func startEventTap() -> Bool {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << CGEventMask($1.rawValue) }
        // An active tap (not .listenOnly) is what allows returning nil to consume the event.
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: hotkeyTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func stopEventTap() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        runLoopSource = nil
    }

    fileprivate func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag { return pass }
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        let flags = Self.modifiers(UInt(event.flags.rawValue))
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system disables a tap whose callback was slow or interrupted; without this the shortcut dies.
            DiagnosticLog.log(.hotkey, "event tap disabled by the system (\(type == .tapDisabledByTimeout ? "callback too slow" : "user input")); re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // Events were missed while it was off: let go of everything so no hold can stay stuck.
            releaseEverything()
            return pass
        default:
            break
        }
        if let capture { return captureEvent(type, keyCode: keyCode, button: button, flags: flags, event: event, into: capture) }
        switch type {
        case .flagsChanged:
            update(.flagsChanged(keyCode, flags: flags))
            return pass
        case .keyDown:
            // A repeat of a consumed key stays consumed; any other repeat changes nothing.
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return swallowedKeys.contains(keyCode) ? nil : pass }
            keyDown(keyCode, flags: flags)
            if isSwallowed(key: keyCode) { swallowedKeys.insert(keyCode); return nil }
            if keyCode != Self.escapeKeyCode && keyCode != Self.globeKeyCode {
                onUserInputActivity?()
            }
            return pass
        case .keyUp:
            update(.keyUp(keyCode, flags: flags))
            return swallowedKeys.remove(keyCode) == nil ? pass : nil
        case .otherMouseDown:
            update(.buttonDown(button, flags: flags))
            if isSwallowed(button: button) { swallowedButtons.insert(button); return nil }
            return pass
        case .otherMouseUp:
            update(.buttonUp(button, flags: flags))
            return swallowedButtons.remove(button) == nil ? pass : nil
        case .otherMouseDragged:
            return swallowedButtons.contains(button) ? nil : pass
        default:
            return pass
        }
    }

    /// While recording, every event goes to the recorder and none reaches the system or any app.
    private func captureEvent(_ type: CGEventType, keyCode: Int, button: Int, flags: ShortcutModifiers, event: CGEvent,
                              into capture: (ShortcutTracker.Input) -> Void) -> Unmanaged<CGEvent>? {
        switch type {
        case .flagsChanged: capture(.flagsChanged(keyCode, flags: flags))
        case .keyDown: if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { capture(.keyDown(keyCode, flags: flags)) }
        case .keyUp: capture(.keyUp(keyCode, flags: flags))
        case .otherMouseDown: capture(.buttonDown(button, flags: flags))
        case .otherMouseUp: capture(.buttonUp(button, flags: flags))
        default: break
        }
        return nil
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
        // Without a tap nothing can be consumed, but a recording must still not trigger the shortcuts.
        guard !isCapturing else { return }
        let flags = Self.modifiers(event.modifierFlags.rawValue)
        switch event.type {
        case .keyDown:
            guard !event.isARepeat else { return }
            let code = Int(event.keyCode)
            keyDown(code, flags: flags)
            if code != Self.escapeKeyCode && code != Self.globeKeyCode && !isSwallowed(key: code) {
                onUserInputActivity?()
            }
        case .keyUp: update(.keyUp(Int(event.keyCode), flags: flags))
        case .flagsChanged: update(.flagsChanged(Int(event.keyCode), flags: flags))
        case .otherMouseDown: update(.buttonDown(event.buttonNumber, flags: flags))
        case .otherMouseUp: update(.buttonUp(event.buttonNumber, flags: flags))
        default: break
        }
    }

    // MARK: Reporting

    private func keyDown(_ keyCode: Int, flags: ShortcutModifiers) {
        update(.keyDown(keyCode, flags: flags))
        // Esc cancels whatever is running; it is never swallowed and needs no Corvanib key held.
        if keyCode == Self.escapeKeyCode { onEscape?() }
    }

    private func update(_ input: ShortcutTracker.Input) {
        tracker.apply(input)
        handler(tracker)
    }

    /// The press that completes a shortcut is consumed; earlier presses of a chord already reached the app.
    private func isSwallowed(key keyCode: Int) -> Bool {
        keyCode != Self.escapeKeyCode && swallowing.contains { $0.plainKeys.contains(keyCode) && tracker.matches($0) }
    }

    private func isSwallowed(button: Int) -> Bool {
        swallowing.contains { $0.buttons.contains(button) && tracker.matches($0) }
    }
}

/// C callback for the tap; `userInfo` carries the monitor unretained, so the tap must be invalidated before it dies.
private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue().handleTap(type: type, event: event)
}
