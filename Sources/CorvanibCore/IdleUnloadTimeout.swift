import Foundation

/// How long Corvanib may sit idle before it frees the speech and clean-up models; the next dictation reloads them.
public enum IdleUnloadTimeout: Int, CaseIterable, Identifiable, Sendable {
    /// The raw value is the number of idle minutes.
    case never = 0, fifteenMinutes = 15, thirtyMinutes = 30, oneHour = 60
    public var id: Int { rawValue }
    public static let `default` = IdleUnloadTimeout.never
    /// How long to wait, or nil when the models stay loaded.
    public var interval: Duration? { self == .never ? nil : .seconds(rawValue * 60) }
}
