import Foundation

/// Modifier keys as a bit set. The raw values match `NSEvent.ModifierFlags`, so the app layer converts by raw value
/// and the stored legacy `hotkeyModifiers` integers decode unchanged.
public struct ShortcutModifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let shift = ShortcutModifiers(rawValue: 1 << 17)
    public static let control = ShortcutModifiers(rawValue: 1 << 18)
    public static let option = ShortcutModifiers(rawValue: 1 << 19)
    public static let command = ShortcutModifiers(rawValue: 1 << 20)
    public static let function = ShortcutModifiers(rawValue: 1 << 23)

    /// Caps lock and the numeric pad are deliberately absent: they must never change whether a shortcut matches.
    public static let all: ShortcutModifiers = [.shift, .control, .option, .command, .function]

    /// The modifier a key code stands for (either side), or nil for ordinary keys and caps lock.
    public static func forKey(_ keyCode: Int) -> ShortcutModifiers? {
        switch keyCode {
        case 63: .function
        case 54, 55: .command
        case 58, 61: .option
        case 59, 62: .control
        case 56, 60: .shift
        default: nil
        }
    }
}

/// A dictation or paste shortcut: keys, mouse buttons and modifiers held at the same time.
///
/// A single modifier key on its own (right ⌘, fn) is stored as that key code so the side matters. In any other
/// combination modifiers are stored as flags and either side counts, so ⌘V works with both ⌘ keys.
public struct Shortcut: Hashable, Codable, Sendable {
    /// Key codes that must be down: ordinary keys, or the one modifier key of a modifier-only shortcut.
    public var keys: [Int]
    /// Mouse buttons that must be down, numbered like `NSEvent.buttonNumber`: 2 is middle, 3 and up are side buttons.
    public var buttons: [Int]
    /// Modifiers that must be down, on either side.
    public var modifiers: ShortcutModifiers

    public init(keys: [Int] = [], buttons: [Int] = [], modifiers: ShortcutModifiers = []) {
        self.keys = Array(Set(keys)).sorted()
        self.buttons = Array(Set(buttons)).sorted()
        self.modifiers = modifiers
    }

    public static let fn = Shortcut(keys: [63])

    /// Left and right click stay with the system; every other button can be a shortcut.
    public static func isAssignableButton(_ button: Int) -> Bool { button >= 2 }

    /// Every modifier the shortcut needs, whether stored as a flag or as the key of a modifier-only shortcut.
    public var requiredModifiers: ShortcutModifiers {
        keys.reduce(modifiers) { $0.union(ShortcutModifiers.forKey($1) ?? []) }
    }

    /// The keys that are not modifiers: the ones whose events a shortcut can consume.
    public var plainKeys: [Int] { keys.filter { ShortcutModifiers.forKey($0) == nil } }

    /// True for a shortcut with no ordinary key and no button: only modifier keys.
    public var isModifierOnly: Bool { plainKeys.isEmpty && buttons.isEmpty }

    /// Builds a shortcut from everything pressed while recording: modifier key codes, ordinary key codes and buttons.
    /// Returns nil when nothing assignable was pressed.
    public static func recorded(keys pressed: Set<Int>, buttons: Set<Int>) -> Shortcut? {
        let buttons = buttons.filter(isAssignableButton)
        let modifierKeys = pressed.filter { ShortcutModifiers.forKey($0) != nil }
        let plain = pressed.subtracting(modifierKeys)
        if plain.isEmpty, buttons.isEmpty {
            guard !modifierKeys.isEmpty else { return nil }
            // One modifier keeps its side; several become a side-agnostic chord.
            if modifierKeys.count == 1 { return Shortcut(keys: Array(modifierKeys)) }
            // Left and right of the same modifier is one modifier, not two.
            return Shortcut(modifiers: modifierKeys.reduce([]) { $0.union(ShortcutModifiers.forKey($1) ?? []) })
        }
        return Shortcut(keys: Array(plain), buttons: Array(buttons),
                        modifiers: modifierKeys.reduce([]) { $0.union(ShortcutModifiers.forKey($1) ?? []) })
    }

    /// Reads the integer pair older versions stored: one key code and the modifier flags held with it.
    public init(legacyKeyCode: Int, modifiers raw: Int) {
        if ShortcutModifiers.forKey(legacyKeyCode) != nil { self.init(keys: [legacyKeyCode]) }
        else { self.init(keys: [legacyKeyCode], modifiers: ShortcutModifiers(rawValue: raw).intersection(.all).subtracting(.function)) }
    }
}

/// What is physically held right now, built from the stream of key and mouse events.
public struct ShortcutTracker: Sendable {
    public private(set) var heldKeys: Set<Int> = []
    public private(set) var heldButtons: Set<Int> = []

    public init() {}

    public enum Input: Sendable {
        case keyDown(Int, flags: ShortcutModifiers)
        case keyUp(Int, flags: ShortcutModifiers)
        /// A modifier key changed; `flags` is the flag state after the change.
        case flagsChanged(Int, flags: ShortcutModifiers)
        case buttonDown(Int, flags: ShortcutModifiers)
        case buttonUp(Int, flags: ShortcutModifiers)
    }

    /// The modifiers currently down, decided per key rather than from event flags: arrow and function keys carry a
    /// fn flag even when fn is up.
    public var heldModifiers: ShortcutModifiers {
        heldKeys.reduce([]) { $0.union(ShortcutModifiers.forKey($1) ?? []) }
    }

    /// A quick tap of the Globe key also sends an ordinary key press with this code, on top of the fn modifier event
    /// every press sends. It is the same key, so only the modifier event counts.
    static let globeKeyCode = 179

    public mutating func apply(_ input: Input) {
        switch input {
        case let .keyDown(code, _) where code == Self.globeKeyCode, let .keyUp(code, _) where code == Self.globeKeyCode: return
        case let .keyDown(code, flags): heldKeys.insert(code); reconcile(flags)
        case let .keyUp(code, flags): heldKeys.remove(code); reconcile(flags)
        case let .buttonDown(button, flags): heldButtons.insert(button); reconcile(flags)
        case let .buttonUp(button, flags): heldButtons.remove(button); reconcile(flags)
        case let .flagsChanged(code, flags):
            if let flag = ShortcutModifiers.forKey(code) {
                // Left and right share a flag: a set flag on a key that was already down means the other side
                // went down or this one was released while the other is held; either way this key is not newly down.
                if flags.contains(flag), !heldKeys.contains(code) { heldKeys.insert(code) } else { heldKeys.remove(code) }
            }
            reconcile(flags)
        }
    }

    /// Forgets modifier keys whose flag is gone, so an event missed while a tap was disabled cannot leave a key stuck.
    private mutating func reconcile(_ flags: ShortcutModifiers) {
        heldKeys = heldKeys.filter { code in ShortcutModifiers.forKey(code).map(flags.contains) ?? true }
    }

    /// Forgets everything, for when events were missed.
    public mutating func reset() { heldKeys.removeAll(); heldButtons.removeAll() }

    /// Everything the shortcut needs is down. Extra ordinary keys and buttons do not matter, and neither do
    /// modifiers added after it started, so a hold survives a stray ⇧.
    public func isHeld(_ shortcut: Shortcut) -> Bool {
        !shortcut.isEmpty
            && shortcut.keys.allSatisfy(heldKeys.contains)
            && shortcut.buttons.allSatisfy(heldButtons.contains)
            && heldModifiers.isSuperset(of: shortcut.modifiers)
    }

    /// The shortcut is down with exactly its own modifiers, so ⌥Space does not fire on ⌥⇧Space.
    public func matches(_ shortcut: Shortcut) -> Bool {
        isHeld(shortcut) && heldModifiers == shortcut.requiredModifiers
    }
}

/// Which physical key of a left/right pair a modifier-only shortcut listens to.
public enum ModifierSide: Hashable, Sendable, CaseIterable { case either, left, right }

extension Shortcut {
    public var isEmpty: Bool { keys.isEmpty && buttons.isEmpty && modifiers.isEmpty }

    /// Left and right key codes of each modifier that has two sides; fn has only one.
    private static let sideKeys: [(modifier: ShortcutModifiers, left: Int, right: Int)] = [
        (.command, 55, 54), (.option, 58, 61), (.control, 59, 62), (.shift, 56, 60),
    ]

    /// The modifier and side when the shortcut is just one ⌘, ⌥, ⌃ or ⇧ key, so the side can be offered as a choice.
    public var loneModifier: (modifier: ShortcutModifiers, side: ModifierSide)? {
        guard buttons.isEmpty else { return nil }
        if keys.count == 1, modifiers.isEmpty, let entry = Self.sideKeys.first(where: { $0.left == keys[0] || $0.right == keys[0] }) {
            return (entry.modifier, entry.left == keys[0] ? .left : .right)
        }
        if keys.isEmpty, let entry = Self.sideKeys.first(where: { $0.modifier == modifiers }) { return (entry.modifier, .either) }
        return nil
    }

    /// The same lone modifier on another side; any other shortcut is returned unchanged.
    public func with(side: ModifierSide) -> Shortcut {
        guard let lone = loneModifier, let entry = Self.sideKeys.first(where: { $0.modifier == lone.modifier }) else { return self }
        switch side {
        case .either: return Shortcut(modifiers: lone.modifier)
        case .left: return Shortcut(keys: [entry.left])
        case .right: return Shortcut(keys: [entry.right])
        }
    }
}

/// Turns a stream of tracker states into press and release edges for one shortcut.
///
/// A press needs an exact match; once pressed the shortcut stays active until something it needs is let go.
public struct ShortcutTrigger: Sendable {
    public enum Edge: Sendable { case pressed, released }
    public private(set) var isActive = false

    public init() {}

    public mutating func update(_ shortcut: Shortcut, with tracker: ShortcutTracker) -> Edge? {
        if isActive {
            guard !tracker.isHeld(shortcut) else { return nil }
            isActive = false
            return .released
        }
        guard tracker.matches(shortcut) else { return nil }
        isActive = true
        return .pressed
    }

    /// Drops the active state without an edge, for when the shortcut itself changed.
    public mutating func reset() { isActive = false }
}
