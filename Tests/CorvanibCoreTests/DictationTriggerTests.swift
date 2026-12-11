import XCTest
@testable import CorvanibCore

final class DictationTriggerTests: XCTestCase {
    private let cmdL = 55, cmdR = 54, optL = 58, fnKey = 63, space = 49, f5 = 96
    private let middleButton = 2

    // MARK: - DictationMode persistence & serialization

    func testDictationModeRawValuesAndCaseIterable() {
        XCTAssertEqual(DictationMode.hold.rawValue, "Hold")
        XCTAssertEqual(DictationMode.toggle.rawValue, "Toggle")
        XCTAssertEqual(DictationMode.hybrid.rawValue, "Hybrid")
        XCTAssertEqual(DictationMode.allCases, [.hold, .toggle, .hybrid])
    }

    func testDictationModeCodableRoundTrip() throws {
        for mode in DictationMode.allCases {
            let data = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(DictationMode.self, from: data)
            XCTAssertEqual(decoded, mode)
        }
    }

    func testDictationModePersistenceAndBackwardCompatibility() {
        let suiteName = "DictationTriggerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Missing value defaults to .hold.
        XCTAssertEqual(DictationMode.load(from: defaults), .hold)

        // Legacy persisted raw values decode unchanged.
        defaults.set("Hold", forKey: DictationMode.defaultsKey)
        XCTAssertEqual(DictationMode.load(from: defaults), .hold)

        defaults.set("Toggle", forKey: DictationMode.defaultsKey)
        XCTAssertEqual(DictationMode.load(from: defaults), .toggle)

        // New hybrid mode saves and loads cleanly.
        DictationMode.hybrid.save(to: defaults)
        XCTAssertEqual(defaults.string(forKey: DictationMode.defaultsKey), "Hybrid")
        XCTAssertEqual(DictationMode.load(from: defaults), .hybrid)

        // Unrecognized/corrupt value safely falls back to .hold.
        defaults.set("UnknownFutureMode", forKey: DictationMode.defaultsKey)
        XCTAssertEqual(DictationMode.load(from: defaults), .hold)
    }

    // MARK: - Hybrid mode state machine

    func testHybridTapStartsLatchesAndSecondTapStops() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Tap 1: press starts immediately.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 10.00), .start)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 10.00))
        XCTAssertTrue(machine.isSessionActive)
        XCTAssertTrue(machine.isHolding)
        XCTAssertFalse(machine.isLatched)

        // Quick release (< 0.30s): latches into continuous recording without stopping.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 10.12), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertTrue(machine.isSessionActive)
        XCTAssertFalse(machine.isHolding)
        XCTAssertTrue(machine.isLatched)

        // Tap 2: press stops immediately.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 25.00), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertFalse(machine.isSessionActive)
        XCTAssertFalse(machine.isLatched)

        // Release after tap 2 is a no-op.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 25.10), .none)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHybridSecondPressHeldStillStopsCleanlyWithoutRestarting() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Tap to latch.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.08), .none)
        XCTAssertEqual(machine.phase, .latched)

        // User holds the second press for 1.5s to stop.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 5.00), .stop)
        XCTAssertEqual(machine.phase, .idle)

        // Releasing that held second press must neither stop again nor restart recording.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 6.50), .none)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertFalse(machine.isSessionActive)
    }

    func testHybridHoldStartsOnPressAndStopsOnRelease() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 100.00), .start)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 100.00))

        // Released after 1.2s (>= threshold) -> push-to-talk stop.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 101.20), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertFalse(machine.isSessionActive)
    }

    func testHybridExactThresholdBoundary() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Just under threshold -> tap (latches).
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.000), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.299), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 2.000), .stop)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 2.050), .none)

        // Exactly at threshold -> hold (stops on release).
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 3.000), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 3.300), .stop)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHybridZeroDurationAndNegativeClockSkewLatchSafely() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Same timestamp -> 0s elapsed -> tap.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 5.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 5.0), .none)
        XCTAssertEqual(machine.phase, .latched)
        machine.reset()

        // Defensive: backward timestamp clamps to 0 -> tap rather than underflow.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 5.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 4.5), .none)
        XCTAssertEqual(machine.phase, .latched)
    }

    func testHybridAlternatingHoldAndTapSessions() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Session 1: hold
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 0.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 0.8), .stop)
        XCTAssertEqual(machine.phase, .idle)

        // Session 2: tap -> latch -> tap
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 2.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 2.1), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 10.0), .stop)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 10.1), .none)
        XCTAssertEqual(machine.phase, .idle)

        // Session 3: hold again
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 12.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 12.5), .stop)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHybridDuplicatePressWhilePressingDoesNotStopOrResetStartTime() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00), .start)
        // Stray duplicate press at 1.25s must not stop and must preserve original startedAt (1.00).
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.25), .none)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 1.00))

        // Releasing at 1.35s is 0.35s after original press (1.00), so it stops as a hold.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.35), .stop)
        XCTAssertEqual(machine.phase, .idle)
    }

    // MARK: - Cancel, External Sessions, Busy Guards, and Mode Switching

    func testResetDuringHybridPressIgnoresSubsequentRelease() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00), .start)
        // User hits Esc while still holding the key.
        machine.reset()
        XCTAssertEqual(machine.phase, .idle)

        // Releasing the key (whether quick or long) must do nothing.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.10), .none)
        XCTAssertEqual(machine.phase, .idle)

        // Next press starts a fresh recording.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 2.00), .start)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 2.00))
    }

    func testResetWhileLatchedAllowsCleanRestart() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.10), .none)
        XCTAssertEqual(machine.phase, .latched)

        // Esc / max duration / error ends the latched recording externally.
        machine.reset()
        XCTAssertEqual(machine.phase, .idle)

        // Next press starts recording instead of trying to stop.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 5.00), .start)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 5.00))
    }

    func testForceReleaseStopsActivePressWithoutLatchingAndPreservesLatchedOrIdle() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // Idle -> no-op.
        XCTAssertEqual(machine.forceRelease(), .none)
        XCTAssertEqual(machine.phase, .idle)

        // Hybrid pressing (even immediately after press, well under holdThreshold) -> stops instead of latching!
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00), .start)
        XCTAssertEqual(machine.phase, .pressing(startedAt: 1.00))
        XCTAssertEqual(machine.forceRelease(), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertFalse(machine.isSessionActive)
        // A late physical release after tap re-enable is ignored.
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.05), .none)
        XCTAssertEqual(machine.phase, .idle)

        // Hold mode holding -> stops cleanly.
        XCTAssertEqual(machine.handle(.pressed, mode: .hold, at: 2.00), .start)
        XCTAssertEqual(machine.phase, .holding)
        XCTAssertEqual(machine.forceRelease(), .stop)
        XCTAssertEqual(machine.phase, .idle)

        // Already latched (Toggle, Hybrid after tap, or overlay) -> left untouched.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 3.00), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 3.08), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.forceRelease(), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertTrue(machine.isSessionActive)
    }

    func testExternalOverlaySessionCanBeStoppedByShortcutInAnyMode() {
        for mode in DictationMode.allCases {
            var machine = DictationTriggerMachine(holdThreshold: 0.30)
            machine.beginExternalSession()
            XCTAssertTrue(machine.isLatched)
            XCTAssertTrue(machine.isSessionActive)

            XCTAssertEqual(machine.handle(.pressed, mode: mode, at: 1.0), .stop)
            XCTAssertEqual(machine.phase, .idle)
            XCTAssertEqual(machine.handle(.released, mode: mode, at: 1.5), .none)
            XCTAssertEqual(machine.phase, .idle)
        }
    }

    func testBusyGuardBlocksNewStartButAllowsFinishingActiveSession() {
        var machine = DictationTriggerMachine(holdThreshold: 0.30)

        // App is busy (e.g. transcribing) while idle -> press ignored, release ignored.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.00, canStart: false), .none)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.10, canStart: false), .none)
        XCTAssertEqual(machine.phase, .idle)

        // Start succeeds when idle, then app enters cold-reload (canStart becomes false while active).
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 2.00, canStart: true), .start)
        // Quick release during cold reload still latches!
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 2.10, canStart: false), .none)
        XCTAssertEqual(machine.phase, .latched)
        // Second press during cold reload still stops/cancels the latched session!
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 2.50, canStart: false), .stop)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testSwitchingModesMidSessionNeverGetsStuck() {
        // 1. Latched in hybrid, user switches to hold -> next press cleanly stops.
        var machine = DictationTriggerMachine(holdThreshold: 0.30)
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 1.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 1.1), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.handle(.pressed, mode: .hold, at: 4.0), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.handle(.released, mode: .hold, at: 4.2), .none)

        // 2. Pressing in hybrid, user switches to hold before release -> release stops even if < threshold.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 5.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hold, at: 5.1), .stop)
        XCTAssertEqual(machine.phase, .idle)

        // 3. Pressing in hybrid, user switches to toggle before release -> release latches even if >= threshold.
        XCTAssertEqual(machine.handle(.pressed, mode: .hybrid, at: 6.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .toggle, at: 7.0), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.handle(.pressed, mode: .toggle, at: 8.0), .stop)
        XCTAssertEqual(machine.phase, .idle)

        // 4. Holding in hold mode, user switches to hybrid before release -> release stops cleanly.
        XCTAssertEqual(machine.handle(.pressed, mode: .hold, at: 9.0), .start)
        XCTAssertEqual(machine.handle(.released, mode: .hybrid, at: 9.1), .stop)
        XCTAssertEqual(machine.phase, .idle)
    }

    // MARK: - Hold and Toggle Mode Regression Tests

    func testHoldModeTransitions() {
        var machine = DictationTriggerMachine()
        XCTAssertEqual(machine.handle(.pressed, mode: .hold, at: 0.0), .start)
        XCTAssertEqual(machine.phase, .holding)
        XCTAssertEqual(machine.handle(.pressed, mode: .hold, at: 0.1), .none)
        XCTAssertEqual(machine.handle(.released, mode: .hold, at: 0.15), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.handle(.released, mode: .hold, at: 0.2), .none)
    }

    func testToggleModeTransitions() {
        var machine = DictationTriggerMachine()
        XCTAssertEqual(machine.handle(.pressed, mode: .toggle, at: 0.0), .start)
        XCTAssertEqual(machine.phase, .latched)
        // Even a long hold before releasing does not stop toggle mode.
        XCTAssertEqual(machine.handle(.released, mode: .toggle, at: 2.0), .none)
        XCTAssertEqual(machine.phase, .latched)
        XCTAssertEqual(machine.handle(.pressed, mode: .toggle, at: 5.0), .stop)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.handle(.released, mode: .toggle, at: 6.0), .none)
        XCTAssertEqual(machine.phase, .idle)
    }

    // MARK: - End-to-End ShortcutTracker + ShortcutTrigger + DictationTriggerMachine

    private func drive(
        _ shortcut: Shortcut,
        events: [(ShortcutTracker.Input, TimeInterval)],
        mode: DictationMode = .hybrid,
        threshold: TimeInterval = 0.30
    ) -> (actions: [DictationTriggerMachine.Action], finalPhase: DictationTriggerMachine.Phase) {
        var tracker = ShortcutTracker()
        var trigger = ShortcutTrigger()
        var machine = DictationTriggerMachine(holdThreshold: threshold)
        var actions: [DictationTriggerMachine.Action] = []
        for (input, time) in events {
            tracker.apply(input)
            if let edge = trigger.update(shortcut, with: tracker) {
                let action = machine.handle(edge, mode: mode, at: time)
                if action != .none { actions.append(action) }
            }
        }
        return (actions, machine.phase)
    }

    func testHybridFnGlobeQuickTapAndHold() {
        // Quick Globe tap (includes macOS synthetic keyCode 179 down/up) -> latches, then second tap stops.
        let tapEvents: [(ShortcutTracker.Input, TimeInterval)] = [
            (.flagsChanged(fnKey, flags: .function), 1.00),
            (.keyDown(179, flags: .function), 1.02),
            (.keyUp(179, flags: .function), 1.04),
            (.flagsChanged(fnKey, flags: []), 1.10),
        ]
        let tapResult = drive(.fn, events: tapEvents)
        XCTAssertEqual(tapResult.actions, [.start])
        XCTAssertEqual(tapResult.finalPhase, .latched)

        // Hold Fn for 0.8s -> starts and stops on release.
        let holdEvents: [(ShortcutTracker.Input, TimeInterval)] = [
            (.flagsChanged(fnKey, flags: .function), 1.00),
            (.flagsChanged(fnKey, flags: []), 1.80),
        ]
        let holdResult = drive(.fn, events: holdEvents)
        XCTAssertEqual(holdResult.actions, [.start, .stop])
        XCTAssertEqual(holdResult.finalPhase, .idle)
    }

    func testHybridRightCommandModifierOnly() {
        let rightCmd = Shortcut(keys: [cmdR])
        let events: [(ShortcutTracker.Input, TimeInterval)] = [
            // Left command does nothing.
            (.flagsChanged(cmdL, flags: .command), 0.10),
            (.flagsChanged(cmdL, flags: []), 0.20),
            // Quick tap of Right command -> starts and latches.
            (.flagsChanged(cmdR, flags: .command), 1.00),
            (.flagsChanged(cmdR, flags: []), 1.15),
            // Second tap of Right command -> stops.
            (.flagsChanged(cmdR, flags: .command), 6.00),
            (.flagsChanged(cmdR, flags: []), 6.12),
        ]
        let result = drive(rightCmd, events: events)
        XCTAssertEqual(result.actions, [.start, .stop])
        XCTAssertEqual(result.finalPhase, .idle)
    }

    func testHybridKeyPlusModifierWithAutoRepeatsWhileHolding() {
        let optSpace = Shortcut(keys: [space], modifiers: .option)
        let events: [(ShortcutTracker.Input, TimeInterval)] = [
            (.flagsChanged(optL, flags: .option), 1.00),
            (.keyDown(space, flags: .option), 1.05),
            // Simulated macOS key auto-repeats while holding Option+Space.
            (.keyDown(space, flags: .option), 1.35),
            (.keyDown(space, flags: .option), 1.43),
            (.keyDown(space, flags: .option), 1.51),
            (.keyDown(space, flags: .option), 1.59),
            // Release Space after 0.70s hold -> stops once.
            (.keyUp(space, flags: .option), 1.75),
            (.flagsChanged(optL, flags: []), 1.80),
        ]
        let result = drive(optSpace, events: events)
        XCTAssertEqual(result.actions, [.start, .stop])
        XCTAssertEqual(result.finalPhase, .idle)
    }

    func testHybridKeyOnlyWithAutoRepeatsAndQuickTap() {
        let f5Shortcut = Shortcut(keys: [f5])

        // Hold with auto-repeats -> start + stop.
        let holdResult = drive(f5Shortcut, events: [
            (.keyDown(f5, flags: []), 0.00),
            (.keyDown(f5, flags: []), 0.30),
            (.keyDown(f5, flags: []), 0.38),
            (.keyUp(f5, flags: []), 0.60),
        ])
        XCTAssertEqual(holdResult.actions, [.start, .stop])
        XCTAssertEqual(holdResult.finalPhase, .idle)

        // Quick tap -> latches.
        let tapResult = drive(f5Shortcut, events: [
            (.keyDown(f5, flags: []), 0.00),
            (.keyUp(f5, flags: []), 0.09),
        ])
        XCTAssertEqual(tapResult.actions, [.start])
        XCTAssertEqual(tapResult.finalPhase, .latched)
    }

    func testHybridMouseButtonTapAndHold() {
        let middle = Shortcut(buttons: [middleButton])

        let tapResult = drive(middle, events: [
            (.buttonDown(middleButton, flags: []), 1.00),
            (.buttonUp(middleButton, flags: []), 1.10),
            (.buttonDown(middleButton, flags: []), 4.00),
            (.buttonUp(middleButton, flags: []), 4.80),
        ])
        XCTAssertEqual(tapResult.actions, [.start, .stop])
        XCTAssertEqual(tapResult.finalPhase, .idle)

        let holdResult = drive(middle, events: [
            (.buttonDown(middleButton, flags: []), 1.00),
            (.buttonUp(middleButton, flags: []), 1.50),
        ])
        XCTAssertEqual(holdResult.actions, [.start, .stop])
        XCTAssertEqual(holdResult.finalPhase, .idle)
    }
}
