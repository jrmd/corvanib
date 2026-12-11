import XCTest
@testable import CorvanibCore

final class EventTapTimeoutGuardTests: XCTestCase {
    func testSingleAndDoubleTransientTimeoutsReenable() {
        var guardState = EventTapTimeoutGuard(maxTimeoutsInWindow: 3, window: 15, cooldown: 60, maxTripsBeforePermanentFallback: 2)

        XCTAssertEqual(guardState.recordTimeout(at: 100.0), .reenable(recentTimeouts: 1))
        XCTAssertFalse(guardState.isTripped)

        XCTAssertEqual(guardState.recordTimeout(at: 105.0), .reenable(recentTimeouts: 2))
        XCTAssertFalse(guardState.isTripped)
    }

    func testThirdTimeoutWithinWindowTripsFallbackWithCooldown() {
        var guardState = EventTapTimeoutGuard(maxTimeoutsInWindow: 3, window: 15, cooldown: 60, maxTripsBeforePermanentFallback: 2)

        XCTAssertEqual(guardState.recordTimeout(at: 100.0), .reenable(recentTimeouts: 1))
        XCTAssertEqual(guardState.recordTimeout(at: 101.2), .reenable(recentTimeouts: 2))
        XCTAssertEqual(
            guardState.recordTimeout(at: 111.5),
            .fallbackToPassive(recentTimeouts: 3, canRetryAfterCooldown: true)
        )
        XCTAssertTrue(guardState.isTripped)
        XCTAssertFalse(guardState.isPermanentlyFallenBack)
        XCTAssertEqual(guardState.tripCount, 1)

        // While tripped, further timeouts never re-enable the tap.
        XCTAssertEqual(
            guardState.recordTimeout(at: 112.0),
            .fallbackToPassive(recentTimeouts: 3, canRetryAfterCooldown: true)
        )
    }

    func testOldTimeoutsExpireOutsideRollingWindow() {
        var guardState = EventTapTimeoutGuard(maxTimeoutsInWindow: 3, window: 15, cooldown: 60, maxTripsBeforePermanentFallback: 2)

        XCTAssertEqual(guardState.recordTimeout(at: 100.0), .reenable(recentTimeouts: 1))
        XCTAssertEqual(guardState.recordTimeout(at: 105.0), .reenable(recentTimeouts: 2))
        // 116.0 is > 15s after 100.0, so 100.0 expires and only [105.0, 116.0] remain.
        XCTAssertEqual(guardState.recordTimeout(at: 116.0), .reenable(recentTimeouts: 2))
        XCTAssertFalse(guardState.isTripped)
    }

    func testCooldownRecoveryAndPermanentFallbackOnSecondTrip() {
        var guardState = EventTapTimeoutGuard(maxTimeoutsInWindow: 3, window: 15, cooldown: 60, maxTripsBeforePermanentFallback: 2)

        _ = guardState.recordTimeout(at: 10.0)
        _ = guardState.recordTimeout(at: 11.0)
        XCTAssertEqual(
            guardState.recordTimeout(at: 12.0),
            .fallbackToPassive(recentTimeouts: 3, canRetryAfterCooldown: true)
        )

        XCTAssertFalse(guardState.shouldAttemptRecovery(at: 71.9))
        XCTAssertTrue(guardState.shouldAttemptRecovery(at: 72.0))

        guardState.markRecovered()
        XCTAssertFalse(guardState.isTripped)
        XCTAssertEqual(guardState.tripCount, 1)

        // Second trip becomes permanent fallback for the session so we never oscillate.
        _ = guardState.recordTimeout(at: 80.0)
        _ = guardState.recordTimeout(at: 81.0)
        XCTAssertEqual(
            guardState.recordTimeout(at: 82.0),
            .fallbackToPassive(recentTimeouts: 3, canRetryAfterCooldown: false)
        )
        XCTAssertTrue(guardState.isTripped)
        XCTAssertTrue(guardState.isPermanentlyFallenBack)
        XCTAssertFalse(guardState.shouldAttemptRecovery(at: 10_000.0))
    }

    func testManualResetClearsPermanentFallback() {
        var guardState = EventTapTimeoutGuard(maxTimeoutsInWindow: 2, window: 10, cooldown: 30, maxTripsBeforePermanentFallback: 1)

        _ = guardState.recordTimeout(at: 1.0)
        XCTAssertEqual(
            guardState.recordTimeout(at: 2.0),
            .fallbackToPassive(recentTimeouts: 2, canRetryAfterCooldown: false)
        )
        XCTAssertTrue(guardState.isPermanentlyFallenBack)

        guardState.reset()
        XCTAssertFalse(guardState.isTripped)
        XCTAssertFalse(guardState.isPermanentlyFallenBack)
        XCTAssertEqual(guardState.tripCount, 0)
        XCTAssertEqual(guardState.recordTimeout(at: 3.0), .reenable(recentTimeouts: 1))
    }
}
