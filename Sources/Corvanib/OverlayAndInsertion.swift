import AppKit
import ApplicationServices
import CorvanibCore

@MainActor
enum TextInserter {
    /// How long the dictation stays on the clipboard before the old contents come back. Long enough for slow apps
    /// to read the paste, short enough that the clipboard is not noticeably hijacked.
    private static let restoreDelay: TimeInterval = 1.0
    /// Unicode key events carry at most this many UTF-16 units.
    private static let maxUnitsPerEvent = 20

    private struct PendingRestore {
        let snapshot: PasteboardSnapshot
        let changeCount: Int
        let workItem: DispatchWorkItem
    }
    private static var pendingRestore: PendingRestore?

    /// Puts the text on the clipboard without pasting. The user asked for it, so it carries no transient markers.
    static func copyOnly(_ text: String) {
        pendingRestore?.workItem.cancel()
        pendingRestore = nil
        NSPasteboard.general.writeDictation(text, concealed: false)
    }

    /// Flushes any pending post-paste clipboard restore immediately so a subsequent clipboard snapshot
    /// captures the user's real clipboard rather than a transient dictation.
    static func restorePendingNow() {
        guard let pending = pendingRestore else { return }
        pending.workItem.cancel()
        pendingRestore = nil
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount == pending.changeCount {
            pending.snapshot.restore(to: pasteboard)
        }
    }

    /// Pastes the text into the frontmost app. Returns false only when no route managed to post anything.
    @discardableResult
    static func insert(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        let snapshot: PasteboardSnapshot
        if let pending = pendingRestore, pasteboard.changeCount == pending.changeCount {
            // A back-to-back paste before the timer fired: keep the original pre-dictation clipboard.
            pending.workItem.cancel()
            pendingRestore = nil
            snapshot = pending.snapshot
        } else {
            pendingRestore?.workItem.cancel()
            pendingRestore = nil
            snapshot = PasteboardSnapshot(pasteboard)
        }
        if !snapshot.canRestore {
            // The clipboard holds a promised or >10 MB item we cannot safely restore, so insert without touching it.
            DiagnosticLog.log(.insert, "inserting \(text.count) characters · clipboard \(snapshot.summary); bypassing pasteboard · accessibility \(AXIsProcessTrusted())")
            if insertViaAccessibility(text) { DiagnosticLog.log(.insert, "inserted through accessibility"); return true }
            DiagnosticLog.log(.insert, "accessibility insert failed; typing the text instead")
            return typeUnicode(text)
        }
        let changeCount = pasteboard.writeDictation(text, concealed: true)
        DiagnosticLog.log(.insert, "inserting \(text.count) characters · clipboard saved: \(snapshot.summary) · accessibility \(AXIsProcessTrusted())")
        if postPaste() {
            DiagnosticLog.log(.insert, "pasted with ⌘V")
            // Restore only if the clipboard still holds the dictation, so anything the user copied meanwhile survives.
            let work = DispatchWorkItem {
                MainActor.assumeIsolated {
                    guard pendingRestore?.changeCount == changeCount else { return }
                    pendingRestore = nil
                    guard pasteboard.changeCount == changeCount else { return }
                    snapshot.restore(to: pasteboard)
                }
            }
            pendingRestore = PendingRestore(snapshot: snapshot, changeCount: changeCount, workItem: work)
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: work)
            return true
        }
        DiagnosticLog.log(.insert, "⌘V could not be posted; trying accessibility")
        snapshot.restore(to: pasteboard)
        if insertViaAccessibility(text) { DiagnosticLog.log(.insert, "inserted through accessibility"); return true }
        DiagnosticLog.log(.insert, "accessibility insert failed; typing the text instead")
        return typeUnicode(text)
    }

    /// Posts ⌘V with the key code the current layout uses for "v". Uses a private event source so physically held
    /// modifiers (such as ⌥⇧ from Paste Last Dictation) do not bleed into the synthetic paste.
    private static func postPaste() -> Bool {
        // Without Accessibility permission macOS silently drops synthetic events; failing early lets the caller keep the text on the clipboard.
        guard AXIsProcessTrusted() else { return false }
        let key = PasteKeyCode.current()
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Posts `count` synthetic Backspace (`kVK_Delete`) keystrokes, tagged as synthetic so `HotkeyMonitor` ignores them.
    @discardableResult
    static func postBackspaces(_ count: Int) -> Bool {
        guard count > 0, AXIsProcessTrusted() else { return count == 0 }
        let source = CGEventSource(stateID: .privateState)
        let deleteKeyCode: CGKeyCode = 51
        let paceMicroseconds: useconds_t = count > 8 ? 600 : 0
        for index in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: deleteKeyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: deleteKeyCode, keyDown: false) else {
                return false
            }
            down.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            if paceMicroseconds > 0, index + 1 < count {
                usleep(paceMicroseconds)
            }
        }
        return true
    }

    /// Types `text` as synthetic unicode key events, tagged so `HotkeyMonitor` never treats them as user typing.
    @discardableResult
    static func typeUnicodeText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        return typeUnicode(text)
    }

    /// Fallback for apps that ignore synthetic ⌘V: hand the text to the focused element as its selection.
    private static func insertViaAccessibility(_ text: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }

    /// Types the text as unicode key events, chunked so no surrogate pair or grapheme cluster is split.
    private static func typeUnicode(_ text: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var chunk: [UniChar] = []
        var posted = false
        func flush() {
            guard !chunk.isEmpty else { return }
            posted = postUnicode(chunk) || posted
            chunk = []
        }
        for character in text {
            let units = Array(String(character).utf16)
            // A single grapheme can be longer than one event; fall back to its scalars so no pair is split.
            let pieces = units.count > maxUnitsPerEvent ? character.unicodeScalars.map { Array(String(Character($0)).utf16) } : [units]
            for piece in pieces {
                if chunk.count + piece.count > maxUnitsPerEvent { flush() }
                chunk.append(contentsOf: piece)
            }
        }
        flush()
        return posted
    }

    private static func postUnicode(_ units: [UniChar]) -> Bool {
        var values = units
        let source = CGEventSource(stateID: .privateState)
        let down = values.withUnsafeMutableBufferPointer { buffer -> CGEvent? in
            guard let base = buffer.baseAddress, let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) else { return nil }
            event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
            return event
        }
        guard let down else { return false }
        down.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
        down.post(tap: .cghidEventTap)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            up.post(tap: .cghidEventTap)
        }
        return true
    }
}
