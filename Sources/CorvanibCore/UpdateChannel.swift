import CryptoKit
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

/// A parsed release entry from Sparkle's `appcast.xml`.
public struct AppcastRelease: Equatable, Sendable {
    public let version: String
    public let shortVersion: String
    public let channel: String?
    public let downloadURL: URL
    public let edSignature: String?
    public let contentLength: Int64?
    public let minimumSystemVersion: String?

    public init(
        version: String,
        shortVersion: String,
        channel: String?,
        downloadURL: URL,
        edSignature: String?,
        contentLength: Int64? = nil,
        minimumSystemVersion: String? = nil
    ) {
        self.version = version
        self.shortVersion = shortVersion
        self.channel = channel
        self.downloadURL = downloadURL
        self.edSignature = edSignature
        self.contentLength = contentLength
        self.minimumSystemVersion = minimumSystemVersion
    }

    public var isStable: Bool {
        guard let channel, !channel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        return false
    }
}

/// Decision when a user on `.stable` checks for updates (including while currently running an experimental build).
public enum StableRevertDecision: Equatable, Sendable {
    /// Normal Sparkle flow handles this (not on an experimental build, or a newer stable release is available).
    case useSparkle
    /// Running an experimental build whose build number is ahead of (or equal to) the latest stable release;
    /// Sparkle's installer refuses downgrades, so Corvanib offers a verified in-app revert instead.
    case revertAvailable(AppcastRelease)
    /// Appcast contained no stable release entries.
    case noStableRelease
}

public enum AppcastFeed {
    /// Parses `<item>` entries from a Sparkle appcast XML payload.
    public static func parse(_ data: Data) -> [AppcastRelease] {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.releases
    }

    /// Selects the highest-versioned stable release in `releases`.
    public static func latestStable(in releases: [AppcastRelease]) -> AppcastRelease? {
        let stable = releases.filter(\.isStable)
        return stable.max { compareVersions($0.version, $1.version) == .orderedAscending }
    }

    /// Decides whether checking for updates on `.stable` should use Sparkle directly or offer a verified stable revert.
    public static func stableRevertDecision(
        in releases: [AppcastRelease],
        currentBuild: String,
        currentShortVersion: String?
    ) -> StableRevertDecision {
        guard UpdateChannel.isExperimentalVersion(currentShortVersion) else { return .useSparkle }
        guard let stable = latestStable(in: releases) else { return .noStableRelease }
        if compareVersions(currentBuild, stable.version) == .orderedAscending {
            return .useSparkle
        }
        return .revertAvailable(stable)
    }

    /// Numeric/dot-separated version comparison matching Sparkle's standard build-number ordering.
    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs.compare(rhs, options: [.numeric])
    }

    /// Verifies a Sparkle `sparkle:edSignature` (raw Ed25519 over the archive bytes) against `SUPublicEDKey`.
    public static func verifyEd25519Signature(
        _ base64Signature: String,
        publicKeyBase64: String,
        data: Data
    ) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let sigData = Data(base64Encoded: base64Signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return publicKey.isValidSignature(sigData, for: data)
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var releases: [AppcastRelease] = []

        private var inItem = false
        private var currentElement = ""
        private var buffer = ""

        private var version: String?
        private var shortVersion: String?
        private var channel: String?
        private var minimumSystemVersion: String?
        private var downloadURL: URL?
        private var edSignature: String?
        private var contentLength: Int64?

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = localName(elementName)
            if name == "item" {
                inItem = true
                version = nil
                shortVersion = nil
                channel = nil
                minimumSystemVersion = nil
                downloadURL = nil
                edSignature = nil
                contentLength = nil
                return
            }
            guard inItem else { return }
            currentElement = name
            buffer = ""
            if name == "enclosure" {
                if let urlStr = attributeDict["url"], let url = URL(string: urlStr) {
                    downloadURL = url
                }
                if let sig = attribute(attributeDict, matching: "edSignature") {
                    edSignature = sig
                }
                if let v = attribute(attributeDict, matching: "version"), !v.isEmpty {
                    version = v
                }
                if let sv = attribute(attributeDict, matching: "shortVersionString"), !sv.isEmpty {
                    shortVersion = sv
                }
                if let lenStr = attributeDict["length"], let len = Int64(lenStr) {
                    contentLength = len
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inItem else { return }
            buffer.append(string)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(elementName)
            if name == "item" {
                if let version, let downloadURL {
                    releases.append(AppcastRelease(
                        version: version,
                        shortVersion: shortVersion ?? version,
                        channel: channel,
                        downloadURL: downloadURL,
                        edSignature: edSignature,
                        contentLength: contentLength,
                        minimumSystemVersion: minimumSystemVersion
                    ))
                }
                inItem = false
                currentElement = ""
                buffer = ""
                return
            }
            guard inItem else { return }
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                switch name {
                case "version": version = text
                case "shortVersionString": shortVersion = text
                case "channel": channel = text
                case "minimumSystemVersion": minimumSystemVersion = text
                default: break
                }
            }
            currentElement = ""
            buffer = ""
        }

        private func localName(_ raw: String) -> String {
            if let colon = raw.lastIndex(of: ":") {
                return String(raw[raw.index(after: colon)...])
            }
            return raw
        }

        private func attribute(_ dict: [String: String], matching local: String) -> String? {
            if let direct = dict[local] { return direct }
            if let prefixed = dict["sparkle:\(local)"] { return prefixed }
            return dict.first(where: { localName($0.key) == local })?.value
        }
    }
}
