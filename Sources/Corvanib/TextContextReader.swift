import AppKit
import ApplicationServices
import CorvanibCore

/// Safely reads surrounding text around the caret or the active selection from the focused app via Accessibility.
/// Never reads password/secure fields and never logs text content.
@MainActor
enum TextContextReader {
    nonisolated private static let defaultBeforeLimit = 128
    nonisolated private static let defaultAfterLimit = 32
    /// Guard against apps whose `kAXValueAttribute` returns an unusually huge string.
    private static let maxValueUTF16Length = 2_000_000

    /// Reads characters immediately before and after the caret in the focused element, or nil when unavailable
    /// (missing permission, secure text field, Electron/web element that omits AX range/value).
    static func readContext(beforeLimit: Int = defaultBeforeLimit, afterLimit: Int = defaultAfterLimit) -> TextContext? {
        guard beforeLimit >= 0, afterLimit >= 0 else { return nil }
        guard AXIsProcessTrusted(), let element = focusedElement() else { return nil }
        guard !isSecureElement(element) else { return nil }
        guard let range = selectedRange(of: element) else { return nil }
        return readContext(for: element, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit)
    }

    /// Reads surrounding characters for an already-resolved non-secure AX element and selection range,
    /// avoiding redundant AX IPC roundtrips when the caller already probed focus and selection.
    static func readContext(
        for element: AXUIElement,
        range: CFRange,
        beforeLimit: Int = defaultBeforeLimit,
        afterLimit: Int = defaultAfterLimit
    ) -> TextContext? {
        guard beforeLimit >= 0, afterLimit >= 0 else { return nil }

        // Prefer parameterized range lookup so large documents do not copy their entire buffer over IPC.
        if let context = readContextParameterized(element: element, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit) {
            DiagnosticLog.log(.insert, "context read via AX range · before \(context.before.count) chars · after \(context.after.count) chars")
            return context
        }

        // Fall back to full value slicing for controls that omit kAXStringForRangeParameterizedAttribute.
        if let context = readContextFromValue(element: element, range: range, beforeLimit: beforeLimit, afterLimit: afterLimit) {
            DiagnosticLog.log(.insert, "context read via AX value · before \(context.before.count) chars · after \(context.after.count) chars")
            return context
        }

        return nil
    }

    /// Reads the currently selected text from the focused app, using Accessibility first and falling back to a
    /// non-destructive synthetic ⌘C only when AX cannot report the selection at all (e.g. Electron/web views).
    static func readSelectedText() async -> String? {
        guard AXIsProcessTrusted() else { return nil }

        if let element = focusedElement() {
            guard !isSecureElement(element) else { return nil }

            if let selected = copyStringAttribute(element, kAXSelectedTextAttribute as CFString), !selected.isEmpty {
                DiagnosticLog.log(.insert, "selected text read via AX (\(selected.count) chars)")
                return selected
            }

            if let range = selectedRange(of: element) {
                // AX explicitly reported an empty selection; do not send ⌘C (which could beep or copy a line).
                guard range.length > 0 else { return nil }
                if let text = stringForRange(element, location: range.location, length: range.length), !text.isEmpty {
                    DiagnosticLog.log(.insert, "selected text read via AX range (\(text.count) chars)")
                    return text
                }
                if let value = copyStringAttribute(element, kAXValueAttribute as CFString) {
                    let ns = value as NSString
                    if range.location >= 0, range.location <= ns.length, range.length <= ns.length - range.location {
                        let text = ns.substring(with: NSRange(location: range.location, length: range.length))
                        if !text.isEmpty {
                            DiagnosticLog.log(.insert, "selected text read via AX value (\(text.count) chars)")
                            return text
                        }
                    }
                }
            }
        }

        return await readSelectedTextViaClipboardFallback()
    }

    // MARK: Accessibility helpers

    private static let axMessagingTimeoutSeconds: Float = 0.25

    static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, axMessagingTimeoutSeconds)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let element = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }

    static func isSecureElement(_ element: AXUIElement) -> Bool {
        if let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString),
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        if let role = copyStringAttribute(element, kAXRoleAttribute as CFString),
           role == "AXSecureTextField" {
            return true
        }
        return false
    }

    static func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success else { return nil }
        return ref as? String
    }

    static func copyIntAttribute(_ element: AXUIElement, _ attribute: CFString) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let number = ref as? NSNumber else { return nil }
        return number.intValue
    }

    static func selectedRange(of element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axValue = ref as! AXValue
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        // Guard against buggy AX implementations returning kCFNotFound / NSNotFound or overflowing ranges.
        guard range.location >= 0, range.length >= 0,
              range.location != kCFNotFound, range.length != kCFNotFound,
              !range.location.addingReportingOverflow(range.length).overflow else { return nil }
        return range
    }

    static func stringForRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length >= 0 else { return nil }
        if length == 0 { return "" }
        var cfRange = CFRange(location: location, length: length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func readContextParameterized(
        element: AXUIElement,
        range: CFRange,
        beforeLimit: Int,
        afterLimit: Int
    ) -> TextContext? {
        let (afterStart, overflow) = range.location.addingReportingOverflow(range.length)
        guard !overflow else { return nil }
        let beforeStart = max(0, range.location - beforeLimit)
        let beforeLength = range.location - beforeStart
        guard let before = stringForRange(element, location: beforeStart, length: beforeLength) else { return nil }

        let after: String
        if let totalChars = copyIntAttribute(element, kAXNumberOfCharactersAttribute as CFString), totalChars >= 0 {
            let clamped = min(afterLimit, max(0, totalChars - afterStart))
            after = stringForRange(element, location: afterStart, length: clamped) ?? ""
        } else {
            after = stringForRange(element, location: afterStart, length: afterLimit) ?? ""
        }
        return TextContext(before: before, after: after)
    }

    private static func readContextFromValue(
        element: AXUIElement,
        range: CFRange,
        beforeLimit: Int,
        afterLimit: Int
    ) -> TextContext? {
        let (afterStart, overflow) = range.location.addingReportingOverflow(range.length)
        guard !overflow else { return nil }
        guard let value = copyStringAttribute(element, kAXValueAttribute as CFString) else { return nil }
        let ns = value as NSString
        let total = ns.length
        guard total <= maxValueUTF16Length,
              range.location <= total,
              range.length <= total - range.location else { return nil }

        var beforeStart = max(0, range.location - beforeLimit)
        if beforeStart > 0, beforeStart < total {
            let composed = ns.rangeOfComposedCharacterSequence(at: beforeStart)
            if composed.location < beforeStart {
                beforeStart = min(range.location, composed.location + composed.length)
            }
        }
        let before = ns.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart))

        let maxAfter = afterStart.addingReportingOverflow(afterLimit).overflow ? total : min(total, afterStart + afterLimit)
        var afterEnd = maxAfter
        if afterEnd > afterStart, afterEnd < total {
            let composed = ns.rangeOfComposedCharacterSequence(at: afterEnd - 1)
            if composed.location + composed.length > afterEnd {
                afterEnd = max(afterStart, composed.location)
            }
        }
        let after = ns.substring(with: NSRange(location: afterStart, length: afterEnd - afterStart))
        return TextContext(before: before, after: after)
    }

    // MARK: Non-destructive clipboard fallback

    private static func readSelectedTextViaClipboardFallback() async -> String? {
        // Restore any pending post-paste dictation snapshot first so we snapshot the user's real clipboard.
        TextInserter.restorePendingNow()
        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard)
        guard snapshot.canRestore else {
            DiagnosticLog.log(.insert, "selected text clipboard fallback skipped: \(snapshot.summary)")
            return nil
        }
        let beforeCount = pasteboard.changeCount
        guard postCopy() else { return nil }

        var copied: String?
        var cancelled = false
        for _ in 0..<8 {
            do {
                try await Task.sleep(for: .milliseconds(15))
            } catch {
                cancelled = true
                break
            }
            if pasteboard.changeCount != beforeCount {
                copied = pasteboard.string(forType: .string)
                break
            }
        }

        if pasteboard.changeCount != beforeCount {
            snapshot.restore(to: pasteboard)
        } else if cancelled {
            // If cancelled before the target app processed ⌘C, restore once if that copy lands shortly after.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated {
                    if pasteboard.changeCount == beforeCount + 1 {
                        snapshot.restore(to: pasteboard)
                    }
                }
            }
            return nil
        }

        guard let copied, !copied.isEmpty else { return nil }
        DiagnosticLog.log(.insert, "selected text read via clipboard fallback (\(copied.count) chars)")
        return copied
    }

    private static func postCopy() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let key = PasteKeyCode.copy()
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
}
