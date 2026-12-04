import XCTest
@testable import CorvanibCore

final class ShortcutTests: XCTestCase {
    private let cmdL = 55, cmdR = 54, optL = 58, shiftL = 56, fnKey = 63, space = 49, v = 9, a = 0, s = 1
    private let middle = 2

    private func press(_ tracker: inout ShortcutTracker, modifier code: Int, flags: ShortcutModifiers) {
        tracker.apply(.flagsChanged(code, flags: flags))
    }

    // MARK: Recording

    func testLoneModifierKeepsItsSide() {
        XCTAssertEqual(Shortcut.recorded(keys: [cmdR], buttons: []), Shortcut(keys: [cmdR]))
        XCTAssertEqual(Shortcut.recorded(keys: [fnKey], buttons: []), .fn)
    }

    func testSeveralModifiersBecomeASideAgnosticChord() {
        XCTAssertEqual(Shortcut.recorded(keys: [cmdL, optL], buttons: []), Shortcut(modifiers: [.command, .option]))
        // Both sides of one modifier are still just that modifier.
        XCTAssertEqual(Shortcut.recorded(keys: [cmdL, cmdR, optL], buttons: []), Shortcut(modifiers: [.command, .option]))
    }

    func testKeysButtonsAndModifiersCombine() {
        XCTAssertEqual(Shortcut.recorded(keys: [cmdL, v], buttons: []), Shortcut(keys: [v], modifiers: .command))
        XCTAssertEqual(Shortcut.recorded(keys: [a, s], buttons: []), Shortcut(keys: [a, s]))
        XCTAssertEqual(Shortcut.recorded(keys: [fnKey], buttons: [middle]), Shortcut(buttons: [middle], modifiers: .function))
        XCTAssertEqual(Shortcut.recorded(keys: [], buttons: [middle]), Shortcut(buttons: [middle]))
    }

    func testLeftAndRightClickAreNotAssignable() {
        XCTAssertNil(Shortcut.recorded(keys: [], buttons: [0]))
        XCTAssertNil(Shortcut.recorded(keys: [], buttons: [0, 1]))
        XCTAssertEqual(Shortcut.recorded(keys: [v], buttons: [1]), Shortcut(keys: [v]))
        XCTAssertNil(Shortcut.recorded(keys: [], buttons: []))
    }

    func testLoneModifierSideCanBeChosen() {
        let right = Shortcut(keys: [cmdR])
        XCTAssertEqual(right.loneModifier?.side, .right)
        XCTAssertEqual(right.loneModifier?.modifier, .command)
        XCTAssertEqual(right.with(side: .left), Shortcut(keys: [cmdL]))
        XCTAssertEqual(right.with(side: .either), Shortcut(modifiers: .command))
        XCTAssertEqual(Shortcut(modifiers: .option).loneModifier?.side, .either)
        XCTAssertEqual(Shortcut(modifiers: .option).with(side: .right), Shortcut(keys: [61]))
        // Only a lone modifier has a side to choose.
        for other in [Shortcut.fn, Shortcut(keys: [v], modifiers: .command), Shortcut(modifiers: [.command, .option]), Shortcut(buttons: [middle])] {
            XCTAssertNil(other.loneModifier)
            XCTAssertEqual(other.with(side: .left), other)
        }
    }

    func testEitherSideMatchesBothKeys() {
        let either = Shortcut(modifiers: .command)
        for code in [cmdL, cmdR] {
            var tracker = ShortcutTracker()
            press(&tracker, modifier: code, flags: .command)
            XCTAssertTrue(tracker.matches(either))
        }
        var tracker = ShortcutTracker()
        press(&tracker, modifier: optL, flags: .option)
        XCTAssertFalse(tracker.matches(either))
    }

    func testLegacyPairs() {
        XCTAssertEqual(Shortcut(legacyKeyCode: 63, modifiers: Int(ShortcutModifiers.function.rawValue)), .fn)
        XCTAssertEqual(Shortcut(legacyKeyCode: cmdR, modifiers: Int(ShortcutModifiers.command.rawValue)), Shortcut(keys: [cmdR]))
        // fn was stripped from combos when recording, so a stored fn flag on a key is dropped too.
        XCTAssertEqual(Shortcut(legacyKeyCode: v, modifiers: ShortcutModifiers([.option, .shift, .function]).rawValue),
                       Shortcut(keys: [v], modifiers: [.option, .shift]))
    }

    func testCodableRoundTrip() throws {
        let shortcut = Shortcut(keys: [v, a], buttons: [middle], modifiers: [.command, .shift])
        XCTAssertEqual(try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(shortcut)), shortcut)
    }

    // MARK: Tracking

    func testAQuickGlobeTapIsStillJustFn() {
        var tracker = ShortcutTracker()
        // A quick tap sends the key event as well as the modifier event.
        press(&tracker, modifier: fnKey, flags: .function)
        tracker.apply(.keyDown(179, flags: .function))
        tracker.apply(.keyUp(179, flags: .function))
        press(&tracker, modifier: fnKey, flags: [])
        XCTAssertEqual(Shortcut.recorded(keys: tracker.heldKeys.union([fnKey]), buttons: []), .fn)
        XCTAssertFalse(tracker.heldKeys.contains(179))
    }

    func testModifierSidesAreTrackedSeparately() {
        var tracker = ShortcutTracker()
        press(&tracker, modifier: cmdL, flags: .command)
        press(&tracker, modifier: cmdR, flags: .command)
        XCTAssertEqual(tracker.heldKeys, [cmdL, cmdR])
        // Releasing the right ⌘ leaves the shared flag set because the left one is still down.
        press(&tracker, modifier: cmdR, flags: .command)
        XCTAssertEqual(tracker.heldKeys, [cmdL])
        press(&tracker, modifier: cmdL, flags: [])
        XCTAssertTrue(tracker.heldKeys.isEmpty)
    }

    func testAMissedReleaseHealsFromEventFlags() {
        var tracker = ShortcutTracker()
        press(&tracker, modifier: shiftL, flags: .shift)
        tracker.apply(.keyDown(v, flags: []))
        XCTAssertEqual(tracker.heldKeys, [v])
    }

    func testArrowKeysDoNotInventAnFnKey() {
        var tracker = ShortcutTracker()
        tracker.apply(.keyDown(123, flags: .function))
        XCTAssertEqual(tracker.heldModifiers, [])
        XCTAssertTrue(tracker.matches(Shortcut(keys: [123])))
    }

    // MARK: Matching

    func testModifierChordNeedsEveryModifier() {
        let chord = Shortcut(modifiers: [.command, .option])
        var tracker = ShortcutTracker()
        press(&tracker, modifier: cmdL, flags: .command)
        XCTAssertFalse(tracker.matches(chord))
        press(&tracker, modifier: optL, flags: [.command, .option])
        XCTAssertTrue(tracker.matches(chord))
    }

    func testExtraModifiersBlockAPressButNotAHold() {
        let shortcut = Shortcut(keys: [space], modifiers: .option)
        var tracker = ShortcutTracker()
        press(&tracker, modifier: optL, flags: .option)
        press(&tracker, modifier: shiftL, flags: [.option, .shift])
        tracker.apply(.keyDown(space, flags: [.option, .shift]))
        XCTAssertFalse(tracker.matches(shortcut), "⌥⇧Space is a different shortcut")
        XCTAssertTrue(tracker.isHeld(shortcut))

        var trigger = ShortcutTrigger()
        XCTAssertNil(trigger.update(shortcut, with: tracker))
    }

    func testLoneModifierMatchesOnlyItsSide() {
        let right = Shortcut(keys: [cmdR])
        var tracker = ShortcutTracker()
        press(&tracker, modifier: cmdL, flags: .command)
        XCTAssertFalse(tracker.matches(right))
        press(&tracker, modifier: cmdL, flags: [])
        press(&tracker, modifier: cmdR, flags: .command)
        XCTAssertTrue(tracker.matches(right))
    }

    func testTypingWhileAModifierShortcutIsHeldStillMatches() {
        var tracker = ShortcutTracker()
        press(&tracker, modifier: fnKey, flags: .function)
        tracker.apply(.keyDown(a, flags: .function))
        XCTAssertTrue(tracker.matches(.fn))
    }

    func testMultipleOrdinaryKeys() {
        let shortcut = Shortcut(keys: [a, s], modifiers: .control)
        var tracker = ShortcutTracker()
        press(&tracker, modifier: 59, flags: .control)
        tracker.apply(.keyDown(a, flags: .control))
        XCTAssertFalse(tracker.matches(shortcut))
        tracker.apply(.keyDown(s, flags: .control))
        XCTAssertTrue(tracker.matches(shortcut))
    }

    func testMouseButtonShortcuts() {
        let alone = Shortcut(buttons: [middle])
        var tracker = ShortcutTracker()
        tracker.apply(.buttonDown(middle, flags: []))
        XCTAssertTrue(tracker.matches(alone))
        tracker.apply(.buttonUp(middle, flags: []))
        XCTAssertFalse(tracker.isHeld(alone))

        let withModifier = Shortcut(buttons: [middle], modifiers: .command)
        tracker.apply(.buttonDown(middle, flags: []))
        XCTAssertFalse(tracker.matches(withModifier))
        press(&tracker, modifier: cmdL, flags: .command)
        XCTAssertTrue(tracker.matches(withModifier))
    }

    func testAnEmptyShortcutNeverMatches() {
        XCTAssertFalse(ShortcutTracker().matches(Shortcut()))
        XCTAssertFalse(ShortcutTracker().isHeld(Shortcut()))
    }

    // MARK: Edges

    func testTriggerFiresOncePerHold() {
        let shortcut = Shortcut(keys: [v], modifiers: [.option, .shift])
        var tracker = ShortcutTracker()
        var trigger = ShortcutTrigger()
        var edges: [ShortcutTrigger.Edge] = []
        func step(_ input: ShortcutTracker.Input) {
            tracker.apply(input)
            if let edge = trigger.update(shortcut, with: tracker) { edges.append(edge) }
        }
        step(.flagsChanged(optL, flags: .option))
        step(.flagsChanged(shiftL, flags: [.option, .shift]))
        step(.keyDown(v, flags: [.option, .shift]))
        step(.keyDown(v, flags: [.option, .shift])) // auto-repeat
        step(.keyUp(v, flags: [.option, .shift]))
        step(.flagsChanged(shiftL, flags: .option))
        XCTAssertEqual(edges, [.pressed, .released])
    }

    func testHoldSurvivesAnExtraModifierAndEndsWhenAKeyIsLetGo() {
        let shortcut = Shortcut(keys: [a, s])
        var tracker = ShortcutTracker()
        var trigger = ShortcutTrigger()
        tracker.apply(.keyDown(a, flags: []))
        tracker.apply(.keyDown(s, flags: []))
        XCTAssertEqual(trigger.update(shortcut, with: tracker), .pressed)
        press(&tracker, modifier: shiftL, flags: .shift)
        XCTAssertNil(trigger.update(shortcut, with: tracker))
        tracker.apply(.keyUp(a, flags: .shift))
        XCTAssertEqual(trigger.update(shortcut, with: tracker), .released)
        // Pressing it again re-arms.
        tracker.apply(.keyDown(a, flags: .shift))
        XCTAssertNil(trigger.update(shortcut, with: tracker), "shift is still down, so this is a different chord")
    }

    func testMiddleClickTogglesAsAPressAndRelease() {
        let shortcut = Shortcut(buttons: [middle])
        var tracker = ShortcutTracker()
        var trigger = ShortcutTrigger()
        tracker.apply(.buttonDown(middle, flags: []))
        XCTAssertEqual(trigger.update(shortcut, with: tracker), .pressed)
        tracker.apply(.buttonUp(middle, flags: []))
        XCTAssertEqual(trigger.update(shortcut, with: tracker), .released)
    }
}
