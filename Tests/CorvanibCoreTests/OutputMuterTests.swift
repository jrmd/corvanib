import XCTest
@testable import CorvanibCore

private final class FakeOutput: OutputAudioBackend {
    var device: UInt32? = 1
    var muted: Bool?
    var level: Float?
    var muteWorks = true
    var calls = 0

    init(muted: Bool? = false, level: Float? = 0.6) { self.muted = muted; self.level = level }

    func defaultOutputDevice() -> UInt32? { device }
    func isMuted(_ device: UInt32) -> Bool? { device == 1 ? muted : nil }
    func setMuted(_ device: UInt32, _ value: Bool) -> Bool { calls += 1; guard muteWorks, muted != nil else { return false }; muted = value; return true }
    func volume(_ device: UInt32) -> Float? { device == 1 ? level : nil }
    func setVolume(_ device: UInt32, _ value: Float) -> Bool { calls += 1; guard level != nil else { return false }; level = value; return true }
}

final class OutputMuterTests: XCTestCase {
    func testMutesThenRestores() {
        let output = FakeOutput(); let muter = OutputMuter(backend: output)
        muter.mute()
        XCTAssertEqual(output.muted, true)
        XCTAssertEqual(output.level, 0.6, "mute must not also touch the volume")
        muter.restore()
        XCTAssertEqual(output.muted, false)
        XCTAssertFalse(muter.isMuting)
    }

    func testAlreadyMutedStaysMuted() {
        let output = FakeOutput(muted: true); let muter = OutputMuter(backend: output)
        muter.mute()
        XCTAssertFalse(muter.isMuting)
        muter.restore()
        XCTAssertEqual(output.muted, true)
        XCTAssertEqual(output.calls, 0)
    }

    func testFallsBackToVolumeWhenThereIsNoMute() {
        let output = FakeOutput(muted: nil); let muter = OutputMuter(backend: output)
        muter.mute()
        XCTAssertEqual(output.level, 0)
        muter.restore()
        XCTAssertEqual(output.level, 0.6)
    }

    func testFallsBackToVolumeWhenMuteFails() {
        let output = FakeOutput(); output.muteWorks = false
        let muter = OutputMuter(backend: output)
        muter.mute()
        XCTAssertEqual(output.level, 0)
        muter.restore()
        XCTAssertEqual(output.level, 0.6)
    }

    func testAlreadySilentVolumeIsLeftAlone() {
        let output = FakeOutput(muted: nil, level: 0); let muter = OutputMuter(backend: output)
        muter.mute(); muter.restore()
        XCTAssertEqual(output.level, 0)
        XCTAssertEqual(output.calls, 0)
    }

    func testRestoreIsIdempotent() {
        let output = FakeOutput(); let muter = OutputMuter(backend: output)
        muter.restore()
        XCTAssertEqual(output.calls, 0, "restoring without muting must do nothing")
        muter.mute(); muter.restore()
        output.muted = true // the user mutes after we are done
        muter.restore()
        XCTAssertEqual(output.muted, true)
    }

    func testMuteTwiceHoldsTheOriginalState() {
        let output = FakeOutput(muted: nil); let muter = OutputMuter(backend: output)
        muter.mute(); muter.mute()
        muter.restore()
        XCTAssertEqual(output.level, 0.6, "the second mute must not record our own silence as the original volume")
    }

    func testUserUnmutingDuringListeningIsRespected() {
        let output = FakeOutput(); let muter = OutputMuter(backend: output)
        muter.mute()
        output.muted = false
        let before = output.calls
        muter.restore()
        XCTAssertEqual(output.muted, false)
        XCTAssertEqual(output.calls, before)
    }

    func testUserChangingVolumeDuringListeningIsRespected() {
        let output = FakeOutput(muted: nil); let muter = OutputMuter(backend: output)
        muter.mute()
        output.level = 0.2
        muter.restore()
        XCTAssertEqual(output.level, 0.2)
    }

    func testRestoresTheDeviceItMutedEvenIfTheDefaultMovedOn() {
        let output = FakeOutput(); let muter = OutputMuter(backend: output)
        muter.mute()
        output.device = 2
        muter.restore()
        XCTAssertEqual(output.muted, false)
    }

    func testNoOutputDeviceIsANoOp() {
        let output = FakeOutput(); output.device = nil
        let muter = OutputMuter(backend: output)
        muter.mute(); muter.restore()
        XCTAssertEqual(output.calls, 0)
        XCTAssertFalse(muter.isMuting)
    }

    func testDeviceWithNoControlsIsLeftAlone() {
        let output = FakeOutput(muted: nil, level: nil); let muter = OutputMuter(backend: output)
        muter.mute()
        XCTAssertFalse(muter.isMuting)
    }
}
