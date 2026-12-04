import AppKit
import CorvanibCore
import SwiftUI

enum ShortcutLabel {
    struct Part { let label: String; let symbol: String? }

    /// The paste shortcut needs a real key or button plus ⌘, ⌥ or ⌃, so a stray keypress can never paste over your work.
    static func isValidPasteShortcut(_ shortcut: Shortcut) -> Bool {
        if shortcut == .fn { return true }
        return !shortcut.isModifierOnly && !shortcut.requiredModifiers.isDisjoint(with: [.command, .option, .control])
    }

    /// One keycap per modifier, key and button, in the order macOS writes them.
    static func parts(for shortcut: Shortcut) -> [Part] {
        // A lone modifier on one side says which side, since that is a choice the user can make.
        if let lone = shortcut.loneModifier, lone.side != .either {
            let symbol = parts(for: Shortcut(modifiers: lone.modifier))[0].label
            return [Part(label: lone.side == .left ? String(localized: "Left \(symbol)", comment: "Keycap for the left-hand modifier key; the placeholder is the key's symbol, such as ⌘.")
                                                   : String(localized: "Right \(symbol)", comment: "Keycap for the right-hand modifier key; the placeholder is the key's symbol, such as ⌘."), symbol: nil)]
        }
        var parts: [Part] = []
        let modifiers = shortcut.requiredModifiers
        if modifiers.contains(.function) { parts.append(Part(label: "fn", symbol: "globe")) }
        for (flag, label) in [(ShortcutModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")] where modifiers.contains(flag) {
            parts.append(Part(label: label, symbol: nil))
        }
        parts += shortcut.plainKeys.map { Part(label: keyName($0), symbol: nil) }
        parts += shortcut.buttons.map { Part(label: buttonName($0), symbol: "computermouse") }
        return parts
    }

    static func name(of shortcut: Shortcut, separator: String = "") -> String { parts(for: shortcut).map(\.label).joined(separator: separator) }

    /// macOS numbers buttons from 0 (left), so 2 is the middle button and 3 the first side button, "button 4".
    private static func buttonName(_ button: Int) -> String {
        button == 2 ? String(localized: "Middle Click", comment: "Name of the middle mouse button shown on a shortcut keycap.")
            : String(localized: "Mouse Button \(button + 1)", comment: "Name of an extra mouse button shown on a shortcut keycap; the number is the button's position, 4 for the first side button.")
    }

    /// Keys whose label is not the character they type: control keys, arrows and function keys.
    private static let specialKeyNames: [Int: String] = [
        49: "Space", 36: "Return", 48: "Tab", 53: "Esc", 51: "Delete", 76: "Enter", 123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// QWERTY labels for printable keys, used when the active layout cannot be read.
    private static let fallbackKeyNames: [Int: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\", 50: "`",
    ]

    /// The keycap label for a key code: the character it types on the active keyboard layout, so a shortcut
    /// recorded on AZERTY shows the AZERTY letter, falling back to the names above.
    private static func keyName(_ code: Int) -> String {
        if let name = specialKeyNames[code] { return name }
        if let character = PasteKeyCode.character(for: CGKeyCode(code)), !character.isWhitespace,
           character.isLetter || character.isNumber || character.isPunctuation || character.isSymbol {
            let upper = String(character).uppercased()
            return upper.count == 1 ? upper : String(character)
        }
        return fallbackKeyNames[code] ?? "Key \(code)"
    }
}

/// Records a shortcut from whatever is pressed next: keys, modifiers and the extra mouse buttons.
///
/// The shortcut is everything pressed during the recording, taken once all of it has been released, so ⌘V, ⌥⌘ or
/// fn plus a middle click are all one gesture. Esc cancels. A local monitor sees the events anywhere in the app's
/// windows and consumes them, so the middle click is not also delivered to whatever is under the pointer.
///
/// With the event tap running, the tap itself feeds the recorder and consumes everything, which is the only way to
/// keep fn from opening the emoji picker. Without it the recorder falls back to a local monitor.
struct KeyRecorder: NSViewRepresentable {
    let controller: AppController
    @Binding var capturing: Bool
    @Binding var shortcut: Shortcut
    /// Rejects a capture without changing the shortcut, so the user can try again.
    var validate: ((Shortcut) -> Bool)?
    var onRejected: (() -> Void)?
    /// What is held so far, for a live preview; nil once nothing is held.
    var onProgress: ((Shortcut?) -> Void)?

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.controller = controller
        view.onCapture = { shortcut = $0; capturing = false }
        view.onCancel = { capturing = false }
        return view
    }
    func updateNSView(_ view: RecorderView, context: Context) {
        view.onCapture = { shortcut = $0; capturing = false }
        view.onCancel = { capturing = false }
        view.validate = validate
        view.onRejected = onRejected
        view.onProgress = onProgress
        view.capturing = capturing
    }

    final class RecorderView: NSView {
        weak var controller: AppController?
        var validate: ((Shortcut) -> Bool)?
        var onRejected: (() -> Void)?
        var onProgress: ((Shortcut?) -> Void)?
        var onCapture: ((Shortcut) -> Void)?
        var onCancel: (() -> Void)?
        var capturing = false { didSet { if capturing != oldValue { capturing ? start() : stop() } } }

        private var captureToken: Int?
        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var tracker = ShortcutTracker()
        private var pressedKeys: Set<Int> = []
        private var pressedButtons: Set<Int> = []

        deinit { stop() }

        private func start() {
            tracker.reset()
            pressedKeys = []
            pressedButtons = []
            let capture = controller?.beginShortcutCapture { [weak self] in self?.handle($0) }
            captureToken = capture?.token
            if capture?.tapped != true {
                let types: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]
                monitor = NSEvent.addLocalMonitorForEvents(matching: types) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
            // A key let go in another app would never reach us, so leaving the window ends the recording.
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, note.object as? NSWindow === self.window else { return }
                self.onCancel?()
            }
        }

        private func stop() {
            if let token = captureToken { controller?.endShortcutCapture(token: token); captureToken = nil }
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            resignObserver = nil
            onProgress?(nil)
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            let flags = ShortcutModifiers(rawValue: Int(event.modifierFlags.rawValue)).intersection(.all)
            switch event.type {
            case .keyDown:
                // Esc cancels even as a repeat; any other repeat changes nothing.
                guard !event.isARepeat || event.keyCode == 53 else { return nil }
                handle(.keyDown(Int(event.keyCode), flags: flags))
            case .keyUp: handle(.keyUp(Int(event.keyCode), flags: flags))
            case .flagsChanged: handle(.flagsChanged(Int(event.keyCode), flags: flags))
            case .otherMouseDown: handle(.buttonDown(event.buttonNumber, flags: flags))
            case .otherMouseUp: handle(.buttonUp(event.buttonNumber, flags: flags))
            default: return event
            }
            return nil
        }

        private func handle(_ input: ShortcutTracker.Input) {
            // Esc leaves the shortcut as it was.
            if case let .keyDown(code, _) = input, code == 53 { onCancel?(); return }
            tracker.apply(input)
            pressedKeys.formUnion(tracker.heldKeys)
            pressedButtons.formUnion(tracker.heldButtons)
            let recorded = Shortcut.recorded(keys: pressedKeys, buttons: pressedButtons)
            if tracker.heldKeys.isEmpty, tracker.heldButtons.isEmpty {
                finish(recorded)
            } else {
                onProgress?(recorded)
            }
        }

        /// Everything has been released: take what was pressed, or keep listening if it cannot be a shortcut.
        private func finish(_ recorded: Shortcut?) {
            pressedKeys = []
            pressedButtons = []
            onProgress?(nil)
            guard let recorded else { return }
            guard validate?(recorded) ?? true else { onRejected?(); return }
            onCapture?(recorded)
        }
    }
}
