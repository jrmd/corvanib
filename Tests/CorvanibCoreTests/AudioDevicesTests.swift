import Testing
@testable import CorvanibCore

@Suite struct AudioDevicesTests {
    @Test func noPreferenceFollowsTheSystemDefault() {
        #expect(InputDeviceChoice.resolve(preferredUID: nil, availableUIDs: ["a", "b"]) == .systemDefault)
        #expect(InputDeviceChoice.resolve(preferredUID: nil, availableUIDs: [String]()) == .systemDefault)
    }

    @Test func aConnectedPreferenceIsUsed() {
        #expect(InputDeviceChoice.resolve(preferredUID: "b", availableUIDs: ["a", "b"]) == .preferred(uid: "b"))
    }

    @Test func aDisconnectedPreferenceFallsBack() {
        #expect(InputDeviceChoice.resolve(preferredUID: "gone", availableUIDs: ["a", "b"]) == .unavailable)
        #expect(InputDeviceChoice.resolve(preferredUID: "gone", availableUIDs: [String]()) == .unavailable)
    }

    @Test func enumerationIsConsistent() {
        let devices = AudioDevices.inputDevices()
        #expect(Set(devices.map(\.uid)).count == devices.count)
        #expect(devices.filter(\.isDefault).count <= 1)
        for device in devices {
            #expect(!device.uid.isEmpty)
            #expect(!device.name.isEmpty)
            #expect(AudioDevices.inputDeviceID(forUID: device.uid) != nil)
        }
    }

    @Test func anUnknownUIDDoesNotResolve() {
        #expect(AudioDevices.inputDeviceID(forUID: "corvanib-no-such-device") == nil)
        #expect(AudioDevices.inputDeviceID(forUID: "") == nil)
    }

    @Test func summaryNeverNamesADevice() {
        let summary = AudioDevices.summary()
        for device in AudioDevices.inputDevices() where device.name.count > 3 { #expect(!summary.contains(device.name)) }
    }

    @Test func observingDeviceChangesCanBeStartedAndStopped() {
        var observer: AudioDeviceObserver? = AudioDevices.observeChanges {}
        #expect(observer != nil)
        observer = nil
    }
}
