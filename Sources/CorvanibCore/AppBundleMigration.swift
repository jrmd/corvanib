import Foundation

/// Renames a legacy `Murmur.app` bundle in-place to `Corvanib.app` and hands off to the renamed bundle.
///
/// Sparkle updates preserve the installed `.app` filename on disk, so users who upgraded from Murmur
/// stay on `/Applications/Murmur.app` and still see "Murmur" in Finder and Spotlight. Renaming the
/// bundle once at launch fixes Finder, Spotlight, and Launch Services while keeping the same bundle
/// identifier, permissions, preferences, and login-item state.
public final class AppBundleMigration: @unchecked Sendable {
    public static let legacyBundleName = "Murmur.app"
    public static let currentBundleName = "Corvanib.app"

    public static let skipRenameArgument = "--skip-bundle-rename"
    public static let migratedFromArgument = "--migrated-from-bundle"
    public static let refreshLoginItemArgument = "--refresh-login-item"

    public enum SkipReason: Equatable, Sendable {
        case translocated
        case readOnlyVolume
        case symbolicLink
        case destinationExists(URL)

        public var summary: String {
            switch self {
            case .translocated: "app is translocated"
            case .readOnlyVolume: "volume is read-only"
            case .symbolicLink: "bundle is a symbolic link"
            case .destinationExists(let url): "\(url.lastPathComponent) already exists"
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case notNeeded
        case skipped(SkipReason)
        case migratedAndRelaunched(from: URL, to: URL)
        case failed(String)
    }

    public struct PostMigrationContext: Equatable, Sendable {
        public let previousBundleURL: URL
        public let shouldRefreshLoginItem: Bool
    }

    private let fileManager: FileManager
    private let isVolumeReadOnly: (URL) -> Bool
    private let isSymbolicLink: (URL) -> Bool
    private let mover: (URL, URL) throws -> Void
    private let relauncher: (URL, URL) throws -> Void

    public init(
        fileManager: FileManager = .default,
        isVolumeReadOnly: ((URL) -> Bool)? = nil,
        isSymbolicLink: ((URL) -> Bool)? = nil,
        mover: ((URL, URL) throws -> Void)? = nil,
        relauncher: @escaping (URL, URL) throws -> Void
    ) {
        self.fileManager = fileManager
        self.isVolumeReadOnly = isVolumeReadOnly ?? { url in
            (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
        }
        self.isSymbolicLink = isSymbolicLink ?? { url in
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
        }
        self.mover = mover ?? { src, dst in try fileManager.moveItem(at: src, to: dst) }
        self.relauncher = relauncher
    }

    /// Renames `bundleURL` from `Murmur.app` to `Corvanib.app` in its parent directory and relaunches it.
    /// If relaunching fails after the rename, the bundle is moved back so the current process stays intact.
    public func migrateIfNeeded(
        bundleURL: URL,
        isDev: Bool,
        arguments: [String]
    ) -> Outcome {
        guard !isDev else { return .notNeeded }
        guard !arguments.contains(Self.skipRenameArgument) else { return .notNeeded }

        let sourceURL = Self.normalizedBundleURL(bundleURL)
        guard sourceURL.lastPathComponent.caseInsensitiveCompare(Self.legacyBundleName) == .orderedSame else {
            return .notNeeded
        }
        if sourceURL.path.contains("/AppTranslocation/") {
            return .skipped(.translocated)
        }
        if isSymbolicLink(sourceURL) {
            return .skipped(.symbolicLink)
        }
        if isVolumeReadOnly(sourceURL) {
            return .skipped(.readOnlyVolume)
        }

        let destinationURL = Self.normalizedBundleURL(
            sourceURL
                .deletingLastPathComponent()
                .appendingPathComponent(Self.currentBundleName, isDirectory: true)
        )

        if fileManager.fileExists(atPath: destinationURL.path) {
            return .skipped(.destinationExists(destinationURL))
        }

        do {
            try mover(sourceURL, destinationURL)
        } catch {
            return .failed(error.localizedDescription)
        }

        do {
            try relauncher(destinationURL, sourceURL)
        } catch {
            // Roll back the rename so Bundle.main remains valid for the running process.
            try? mover(destinationURL, sourceURL)
            return .failed("renamed bundle but could not relaunch: \(error.localizedDescription)")
        }

        return .migratedAndRelaunched(from: sourceURL, to: destinationURL)
    }

    /// Builds the `/usr/bin/open` argument list used to launch the renamed bundle.
    public static func relaunchArguments(
        destinationURL: URL,
        previousBundleURL: URL,
        refreshLoginItem: Bool
    ) -> [String] {
        var args = [
            "-n",
            destinationURL.path,
            "--args",
            skipRenameArgument,
            migratedFromArgument,
            previousBundleURL.path,
        ]
        if refreshLoginItem {
            args.append(refreshLoginItemArgument)
        }
        return args
    }

    /// Extracts post-rename metadata passed to the newly launched `Corvanib.app` instance.
    public static func postMigrationContext(from arguments: [String]) -> PostMigrationContext? {
        guard let index = arguments.firstIndex(of: migratedFromArgument),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        let previousURL = Self.normalizedBundleURL(URL(fileURLWithPath: arguments[index + 1]))
        guard previousURL.lastPathComponent.caseInsensitiveCompare(legacyBundleName) == .orderedSame else {
            return nil
        }
        return PostMigrationContext(
            previousBundleURL: previousURL,
            shouldRefreshLoginItem: arguments.contains(refreshLoginItemArgument)
        )
    }

    private static func normalizedBundleURL(_ url: URL) -> URL {
        URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    }
}
