import Foundation

/// How the dictation shortcut starts and stops a recording.
public enum DictationMode: String, CaseIterable, Codable, Sendable {
    /// Hold the shortcut while speaking; releasing it stops and delivers the transcript.
    case hold = "Hold"
    /// Press once to start recording; press again to stop.
    case toggle = "Toggle"
    /// Tap quickly to start continuous hands-free recording (tap again to stop), or hold to push-to-talk.
    case hybrid = "Hybrid"

    public static let defaultsKey = "dictationMode"

    /// Reads the persisted mode from `defaults`, falling back to `.hold` when absent or unrecognized.
    public static func load(from defaults: UserDefaults = .standard, key: String = defaultsKey) -> DictationMode {
        guard let raw = defaults.string(forKey: key), let mode = DictationMode(rawValue: raw) else {
            return .hold
        }
        return mode
    }

    /// Persists the mode to `defaults`.
    public func save(to defaults: UserDefaults = .standard, key: String = defaultsKey) {
        defaults.set(rawValue, forKey: key)
    }
}

/// Pure state machine translating shortcut press/release edges into recording start/stop actions
/// across `hold`, `toggle`, and `hybrid` dictation modes.
///
/// In `.hybrid` mode:
/// - Pressing from `.idle` immediately returns `.start` (zero start latency) and records `startedAt`.
/// - Releasing before `holdThreshold` (a tap) transitions to `.latched` and returns `.none`, keeping
///   continuous hands-free recording active until the next press.
/// - Releasing at or after `holdThreshold` (a hold) transitions to `.idle` and returns `.stop`.
/// - Pressing again while `.latched` immediately transitions to `.idle` and returns `.stop`; the
///   following release (whether quick or held) is ignored in `.idle`.
public struct DictationTriggerMachine: Equatable, Sendable {
    /// Default hold duration (in seconds) separating a tap (latches continuous recording) from a hold (push-to-talk).
    public static let defaultHoldThreshold: TimeInterval = 0.30

    public enum Phase: Equatable, Sendable {
        /// No active shortcut-driven recording session.
        case idle
        /// Hold mode: shortcut is physically held; releasing stops recording.
        case holding
        /// Hybrid mode: shortcut is physically held since `startedAt` (monotonic seconds).
        case pressing(startedAt: TimeInterval)
        /// Hands-free recording (Toggle, Hybrid after a tap, or started externally via overlay).
        case latched
    }

    public enum Action: Equatable, Sendable {
        case none
        case start
        case stop
    }

    public let holdThreshold: TimeInterval
    public private(set) var phase: Phase = .idle

    public init(holdThreshold: TimeInterval = defaultHoldThreshold) {
        self.holdThreshold = max(0, holdThreshold)
    }

    /// True whenever a recording session should remain active (holding, deciding tap-vs-hold, or latched).
    public var isSessionActive: Bool {
        phase != .idle
    }

    /// True while recording is latched hands-free and waiting for another press to stop.
    public var isLatched: Bool {
        phase == .latched
    }

    /// True while a physical shortcut hold/press is actively in progress.
    public var isHolding: Bool {
        switch phase {
        case .holding, .pressing: true
        case .idle, .latched: false
        }
    }

    /// Processes a shortcut press or release edge under `mode` at monotonic timestamp `now`.
    ///
    /// - Parameters:
    ///   - edge: `.pressed` or `.released` emitted by `ShortcutTrigger`.
    ///   - mode: Current `DictationMode`.
    ///   - now: Monotonic timestamp in seconds (for example, `ProcessInfo.processInfo.systemUptime`).
    ///   - canStart: Whether the app can start a new recording from `.idle`. Pass `false` while busy
    ///     transcribing/tidying/rewriting/preparing so stray presses cannot start an accidental session.
    public mutating func handle(
        _ edge: ShortcutTrigger.Edge,
        mode: DictationMode,
        at now: TimeInterval,
        canStart: Bool = true
    ) -> Action {
        switch (mode, phase, edge) {
        // MARK: Starting from idle
        case (.hold, .idle, .pressed):
            guard canStart else { return .none }
            phase = .holding
            return .start

        case (.toggle, .idle, .pressed):
            guard canStart else { return .none }
            phase = .latched
            return .start

        case (.hybrid, .idle, .pressed):
            guard canStart else { return .none }
            phase = .pressing(startedAt: now)
            return .start

        case (_, .idle, .released):
            return .none

        // MARK: Latched hands-free recording (any mode, including mode switches or overlay starts)
        case (_, .latched, .pressed):
            phase = .idle
            return .stop

        case (_, .latched, .released):
            return .none

        // MARK: Hybrid active press (tap vs hold decision on release)
        case (.hybrid, .pressing(let startedAt), .released):
            if now < startedAt + holdThreshold {
                phase = .latched
                return .none
            }
            phase = .idle
            return .stop

        case (.hybrid, .pressing, .pressed):
            // Defensive: duplicate press / auto-repeat while already pressing must not reset startedAt or stop.
            return .none

        // MARK: Hold mode active press
        case (.hold, .holding, .released):
            phase = .idle
            return .stop

        case (.hold, .holding, .pressed):
            return .none

        // MARK: Mid-press mode switches
        case (.hold, .pressing, .released):
            phase = .idle
            return .stop

        case (.hold, .pressing, .pressed):
            phase = .holding
            return .none

        case (.toggle, .holding, .released), (.toggle, .pressing, .released):
            phase = .latched
            return .none

        case (.toggle, .holding, .pressed), (.toggle, .pressing, .pressed):
            phase = .idle
            return .stop

        case (.hybrid, .holding, .released):
            phase = .idle
            return .stop

        case (.hybrid, .holding, .pressed):
            return .none
        }
    }

    /// Ends an in-progress physical hold/press without ever latching into hands-free mode, for when
    /// events were missed (e.g. macOS disabled the event tap or shortcut capture began).
    /// An `.idle` or already-`.latched` session is left unchanged.
    public mutating func forceRelease() -> Action {
        switch phase {
        case .holding, .pressing:
            phase = .idle
            return .stop
        case .idle, .latched:
            return .none
        }
    }

    /// Marks an externally started recording (e.g., clicking the Floating Pill) as latched so pressing
    /// the shortcut stops it cleanly instead of attempting a second start.
    public mutating func beginExternalSession() {
        phase = .latched
    }

    /// Resets the state machine back to `.idle` when a recording ends, is cancelled (Esc / manual stop),
    /// or fails to start.
    public mutating func reset() {
        phase = .idle
    }
}
