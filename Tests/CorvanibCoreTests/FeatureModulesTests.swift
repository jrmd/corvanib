import CorvanibCore
import Foundation
import Testing

@Suite("CorvanibModule")
struct FeatureModulesTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.bonusobjective.murmur.tests.feature-modules.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("All optional modules default to disabled when unset")
    func defaultsToDisabled() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(CorvanibModule.allCases == [.conspiracy, .talon, .quill])
        for module in CorvanibModule.allCases {
            #expect(!CorvanibModule.isEnabled(module, defaults: defaults))
        }
    }

    @Test("Enabling and disabling each module persists independently")
    func independentPersistence() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        CorvanibModule.setEnabled(true, for: .conspiracy, defaults: defaults)
        #expect(CorvanibModule.isEnabled(.conspiracy, defaults: defaults))
        #expect(!CorvanibModule.isEnabled(.talon, defaults: defaults))
        #expect(!CorvanibModule.isEnabled(.quill, defaults: defaults))

        CorvanibModule.setEnabled(true, for: .talon, defaults: defaults)
        CorvanibModule.setEnabled(true, for: .quill, defaults: defaults)
        #expect(CorvanibModule.isEnabled(.talon, defaults: defaults))
        #expect(CorvanibModule.isEnabled(.quill, defaults: defaults))

        CorvanibModule.setEnabled(false, for: .talon, defaults: defaults)
        #expect(CorvanibModule.isEnabled(.conspiracy, defaults: defaults))
        #expect(!CorvanibModule.isEnabled(.talon, defaults: defaults))
        #expect(CorvanibModule.isEnabled(.quill, defaults: defaults))
    }

    @Test("Each module uses a distinct UserDefaults key")
    func distinctKeys() {
        let keys = Set(CorvanibModule.allCases.map(\.defaultsKey))
        #expect(keys.count == CorvanibModule.allCases.count)
    }

    @Test("Conspiracy and Talon are promoted to Modules while Quill remains in Labs")
    func experimentalTier() {
        #expect(!CorvanibModule.conspiracy.isExperimental)
        #expect(!CorvanibModule.talon.isExperimental)
        #expect(CorvanibModule.quill.isExperimental)
    }
}
