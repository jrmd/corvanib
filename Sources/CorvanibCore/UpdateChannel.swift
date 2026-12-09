import Foundation

/// Controls which Sparkle update channel the app subscribes to.
/// Regular releases publish to Sparkle's default channel (no `<sparkle:channel>` tag);
/// experimental builds publish to `<sparkle:channel>experimental</sparkle:channel>` and
/// are invisible to users on `.stable`.
public enum UpdateChannel: String, CaseIterable, Identifiable, Sendable {
    case stable
    case experimental

    public var id: String { rawValue }

    public static let userDefaultsKey = "updateChannel"
    public static let experimentalSparkleChannel = "experimental"

    /// Channel names passed to `SPUUpdaterDelegate.allowedChannels(for:)`.
    /// Sparkle always includes the default (stable) channel implicitly.
    public var allowedSparkleChannels: Set<String> {
        switch self {
        case .stable: []
        case .experimental: [Self.experimentalSparkleChannel]
        }
    }

    /// True for pre-release experimental version strings such as `0.13.0-exp.1`.
    public static func isExperimentalVersion(_ shortVersion: String?) -> Bool {
        guard let shortVersion else { return false }
        let parts = shortVersion.split(separator: "-", maxSplits: 1)
        guard parts.count == 2 else { return false }
        let tag = parts[1].lowercased()
        return tag == "exp" || tag.hasPrefix("exp.") || tag == "experimental" || tag.hasPrefix("experimental.")
    }

    /// Loads the saved channel, falling back to `.experimental` on a fresh install of an
    /// experimental build so manual test installs keep receiving experimental updates.
    public static func load(from defaults: UserDefaults = .standard, bundleShortVersion: String? = nil) -> UpdateChannel {
        if let raw = defaults.string(forKey: userDefaultsKey), let channel = UpdateChannel(rawValue: raw) {
            return channel
        }
        return isExperimentalVersion(bundleShortVersion) ? .experimental : .stable
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}
