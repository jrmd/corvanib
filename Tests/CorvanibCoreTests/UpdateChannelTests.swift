import CorvanibCore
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
}
