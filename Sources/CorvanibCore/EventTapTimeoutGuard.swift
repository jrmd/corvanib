import Foundation

/// Circuit breaker for macOS `CGEventTap` `.tapDisabledByTimeout` events.
///
/// A single transient timeout (e.g. right after waking the Mac) is safe to recover from by re-enabling
/// the active tap. Repeated timeouts in a short window mean macOS is stalling system-wide keyboard
/// delivery on our tap; tripping the breaker keeps the active tap off and falls back to passive
/// `NSEvent` monitors so the user's keyboard can never freeze in a loop.
public struct EventTapTimeoutGuard: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        /// Transient timeout; safe to re-enable the active tap immediately.
        case reenable(recentTimeouts: Int)
        /// Repeated timeouts crossed the threshold; tear down the active tap and use passive monitors.
        case fallbackToPassive(recentTimeouts: Int, canRetryAfterCooldown: Bool)
    }

    public let maxTimeoutsInWindow: Int
    public let window: TimeInterval
    public let cooldown: TimeInterval
    public let maxTripsBeforePermanentFallback: Int

    private var recentTimeouts: [TimeInterval] = []
    private(set) var trippedAt: TimeInterval?
    public private(set) var tripCount: Int = 0

    public var isTripped: Bool { trippedAt != nil }
    public var isPermanentlyFallenBack: Bool { isTripped && tripCount >= maxTripsBeforePermanentFallback }

    public init(
        maxTimeoutsInWindow: Int = 3,
        window: TimeInterval = 15.0,
        cooldown: TimeInterval = 60.0,
        maxTripsBeforePermanentFallback: Int = 2
    ) {
        self.maxTimeoutsInWindow = max(1, maxTimeoutsInWindow)
        self.window = max(0.1, window)
        self.cooldown = max(1.0, cooldown)
        self.maxTripsBeforePermanentFallback = max(1, maxTripsBeforePermanentFallback)
    }

    /// Records a `.tapDisabledByTimeout` at monotonic uptime `now` and decides whether to re-enable
    /// the active tap or trip to passive monitors.
    public mutating func recordTimeout(at now: TimeInterval) -> Decision {
        if isTripped {
            return .fallbackToPassive(
                recentTimeouts: maxTimeoutsInWindow,
                canRetryAfterCooldown: tripCount < maxTripsBeforePermanentFallback
            )
        }
        recentTimeouts.removeAll { now - $0 > window }
        recentTimeouts.append(now)
        if recentTimeouts.count < maxTimeoutsInWindow {
            return .reenable(recentTimeouts: recentTimeouts.count)
        }
        let count = recentTimeouts.count
        recentTimeouts.removeAll()
        tripCount += 1
        trippedAt = now
        return .fallbackToPassive(
            recentTimeouts: count,
            canRetryAfterCooldown: tripCount < maxTripsBeforePermanentFallback
        )
    }

    /// True when the breaker is currently tripped, a retry is still allowed, and the cooldown has elapsed.
    public func shouldAttemptRecovery(at now: TimeInterval) -> Bool {
        guard let trippedAt, tripCount < maxTripsBeforePermanentFallback else { return false }
        return now - trippedAt >= cooldown
    }

    /// Clears the active tripped state after successfully re-installing the active event tap,
    /// while retaining `tripCount` so a second trip stays permanently on passive monitors.
    public mutating func markRecovered() {
        trippedAt = nil
        recentTimeouts.removeAll()
    }

    /// Full reset (e.g. on an explicit manual recovery).
    public mutating func reset() {
        recentTimeouts.removeAll()
        trippedAt = nil
        tripCount = 0
    }
}
