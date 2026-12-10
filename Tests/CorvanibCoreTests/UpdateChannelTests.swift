import CorvanibCore
import CryptoKit
import Foundation
import Testing

@Suite("UpdateChannel")
struct UpdateChannelTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "com.bonusobjective.murmur.tests.update-channel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("Allowed Sparkle channels")
    func allowedSparkleChannels() {
        #expect(UpdateChannel.stable.allowedSparkleChannels.isEmpty)
        #expect(UpdateChannel.experimental.allowedSparkleChannels == ["experimental"])
    }

    @Test("Recognises experimental version strings")
    func experimentalVersionDetection() {
        #expect(UpdateChannel.isExperimentalVersion("0.13.0-exp.1"))
        #expect(UpdateChannel.isExperimentalVersion("0.13.0-exp.42"))
        #expect(UpdateChannel.isExperimentalVersion("1.0.0-exp"))
        #expect(UpdateChannel.isExperimentalVersion("0.13.0-EXP.2"))
        #expect(UpdateChannel.isExperimentalVersion("0.13.0-experimental.1"))

        #expect(!UpdateChannel.isExperimentalVersion(nil))
        #expect(!UpdateChannel.isExperimentalVersion(""))
        #expect(!UpdateChannel.isExperimentalVersion("0.12.4"))
        #expect(!UpdateChannel.isExperimentalVersion("0.13.0-beta.1"))
        #expect(!UpdateChannel.isExperimentalVersion("0.13.0-experiment"))
    }

    @Test("Defaults to stable unless running an experimental build with no saved preference")
    func loadDefaults() {
        let defaults = makeDefaults()
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.12.4") == .stable)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: nil) == .stable)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.13.0-exp.1") == .experimental)
    }

    @Test("Explicit saved preference overrides running build version")
    func explicitPreferenceWins() {
        let defaults = makeDefaults()
        UpdateChannel.stable.save(to: defaults)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.13.0-exp.1") == .stable)

        UpdateChannel.experimental.save(to: defaults)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.12.4") == .experimental)
    }

    @Test("Invalid stored value falls back cleanly")
    func invalidStoredValueFallsBack() {
        let defaults = makeDefaults()
        defaults.set("nightly", forKey: UpdateChannel.userDefaultsKey)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.12.4") == .stable)
        #expect(UpdateChannel.load(from: defaults, bundleShortVersion: "0.13.0-exp.1") == .experimental)
    }

    @Test("Parses Sparkle appcast items across channels and picks highest stable build")
    func appcastParsingAndLatestStable() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>0.13.0-exp.1</title>
              <sparkle:version>23</sparkle:version>
              <sparkle:shortVersionString>0.13.0-exp.1</sparkle:shortVersionString>
              <sparkle:channel>experimental</sparkle:channel>
              <enclosure url="https://updates.corvanib.com/Corvanib-0.13.0-exp.1-23.zip" sparkle:edSignature="SIG23" length="1000" type="application/octet-stream"/>
            </item>
            <item>
              <title>0.12.5</title>
              <sparkle:version>22</sparkle:version>
              <sparkle:shortVersionString>0.12.5</sparkle:shortVersionString>
              <enclosure url="https://updates.corvanib.com/Corvanib-0.12.5-22.zip" sparkle:edSignature="SIG22" length="950" type="application/octet-stream"/>
            </item>
            <item>
              <title>0.12.4</title>
              <enclosure url="https://updates.corvanib.com/Corvanib-0.12.4-21.zip" sparkle:version="21" sparkle:shortVersionString="0.12.4" sparkle:edSignature="SIG21" length="900" type="application/octet-stream"/>
            </item>
          </channel>
        </rss>
        """
        let releases = AppcastFeed.parse(Data(xml.utf8))
        #expect(releases.count == 3)
        #expect(releases[0].channel == "experimental")
        #expect(!releases[0].isStable)
        #expect(releases[1].isStable)
        #expect(releases[2].version == "21")
        #expect(releases[2].shortVersion == "0.12.4")

        let latestStable = AppcastFeed.latestStable(in: releases)
        #expect(latestStable?.version == "22")
        #expect(latestStable?.shortVersion == "0.12.5")
        #expect(latestStable?.edSignature == "SIG22")
    }

    @Test("Decides when reverting from experimental to stable is needed vs normal Sparkle update")
    func stableRevertDecision() {
        let stable22 = AppcastRelease(
            version: "22",
            shortVersion: "0.12.5",
            channel: nil,
            downloadURL: URL(string: "https://updates.corvanib.com/Corvanib-0.12.5-22.zip")!,
            edSignature: "SIG22"
        )
        let exp23 = AppcastRelease(
            version: "23",
            shortVersion: "0.13.0-exp.1",
            channel: "experimental",
            downloadURL: URL(string: "https://updates.corvanib.com/Corvanib-0.13.0-exp.1-23.zip")!,
            edSignature: "SIG23"
        )
        let stable24 = AppcastRelease(
            version: "24",
            shortVersion: "0.13.0",
            channel: nil,
            downloadURL: URL(string: "https://updates.corvanib.com/Corvanib-0.13.0-24.zip")!,
            edSignature: "SIG24"
        )

        // Running experimental 23 when latest stable is 22 -> offer verified revert.
        #expect(AppcastFeed.stableRevertDecision(in: [exp23, stable22], currentBuild: "23", currentShortVersion: "0.13.0-exp.1") == .revertAvailable(stable22))

        // Running experimental 23 when a newer stable 24 exists -> normal Sparkle upgrade handles it.
        #expect(AppcastFeed.stableRevertDecision(in: [stable24, exp23, stable22], currentBuild: "23", currentShortVersion: "0.13.0-exp.1") == .useSparkle)

        // Already running stable -> normal Sparkle check.
        #expect(AppcastFeed.stableRevertDecision(in: [exp23, stable22], currentBuild: "22", currentShortVersion: "0.12.5") == .useSparkle)

        // Feed with only experimental items -> no stable release to revert to.
        #expect(AppcastFeed.stableRevertDecision(in: [exp23], currentBuild: "23", currentShortVersion: "0.13.0-exp.1") == .noStableRelease)
    }

    @Test("Verifies Sparkle Ed25519 signatures over raw archive bytes")
    func ed25519Verification() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("corvanib-release-archive-bytes".utf8)
        let signatureBase64 = try privateKey.signature(for: payload).base64EncodedString()

        #expect(AppcastFeed.verifyEd25519Signature(signatureBase64, publicKeyBase64: publicKeyBase64, data: payload))
        #expect(!AppcastFeed.verifyEd25519Signature(signatureBase64, publicKeyBase64: publicKeyBase64, data: Data("tampered".utf8)))

        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(!AppcastFeed.verifyEd25519Signature(signatureBase64, publicKeyBase64: otherKey, data: payload))
        #expect(!AppcastFeed.verifyEd25519Signature("not-base64!!!", publicKeyBase64: publicKeyBase64, data: payload))
    }
}
