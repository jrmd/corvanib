import Foundation

/// Optional built-in modules in Corvanib that users can individually enable or disable in Settings.
public enum CorvanibModule: String, CaseIterable, Identifiable, Sendable {
    case conspiracy
    case talon
    case quill

    public var id: String { rawValue }

    /// UserDefaults key storing whether this module is enabled (defaults to `false` when unset).
    public var defaultsKey: String {
        switch self {
        case .conspiracy: "moduleConspiracyEnabled"
        case .talon: "moduleTalonEnabled"
        case .quill: "moduleQuillEnabled"
        }
    }

    /// Whether this module is still experimental and lives in Settings › Labs
    /// (promoted modules such as Conspiracy and Talon live in Settings › Modules).
    public var isExperimental: Bool {
        switch self {
        case .conspiracy, .talon: false
        case .quill: true
        }
    }

    public static func isEnabled(_ module: CorvanibModule, defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: module.defaultsKey) as? Bool ?? false
    }

    public static func setEnabled(_ enabled: Bool, for module: CorvanibModule, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: module.defaultsKey)
    }
}
