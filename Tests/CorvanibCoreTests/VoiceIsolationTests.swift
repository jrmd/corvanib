import XCTest
@testable import CorvanibCore

final class VoiceIsolationTests: XCTestCase {
    // MARK: - VoiceIsolationPolicy

    func testPolicyDisablesHardwareWhenSettingIsOff() {
        let input = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 1, sampleRate: 48_000)
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: false, input: input), .fallback(.disabled))
    }

    func testPolicyEnablesHardwareForBuiltInMonoAndStereo() {
        let mono = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 1, sampleRate: 48_000)
        let stereo = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 2, sampleRate: 48_000)
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: mono), .enable)
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: stereo), .enable)
    }

    func testPolicyEnablesHardwareForMonoExternalInputs() {
        for transport in ["usb", "thunderbolt", "display", "unknown"] {
            let input = VoiceIsolationPolicy.InputCharacteristics(transport: transport, channelCount: 1, sampleRate: 48_000)
            XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: input), .enable, transport)
        }
    }

    func testPolicyFallsBackOnUnsupportedTransports() {
        for transport in ["bluetooth", "Bluetooth", "airplay", "virtual", "aggregate"] {
            let input = VoiceIsolationPolicy.InputCharacteristics(transport: transport, channelCount: 1, sampleRate: 16_000)
            XCTAssertEqual(
                VoiceIsolationPolicy.decide(enabled: true, input: input),
                .fallback(.unsupportedTransport),
                "Expected fallback on \(transport)"
            )
            XCTAssertFalse(VoiceIsolationPolicy.supportsHardwareVoiceProcessing(transport: transport))
        }
    }

    func testPolicyFallsBackOnMultiChannelExternalAndOversizedBuiltIn() {
        let usbStereo = VoiceIsolationPolicy.InputCharacteristics(transport: "usb", channelCount: 2, sampleRate: 48_000)
        let thunderboltQuad = VoiceIsolationPolicy.InputCharacteristics(transport: "thunderbolt", channelCount: 4, sampleRate: 48_000)
        let builtInQuad = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 4, sampleRate: 48_000)

        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: usbStereo), .fallback(.multiChannelInput))
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: thunderboltQuad), .fallback(.multiChannelInput))
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: builtInQuad), .fallback(.multiChannelInput))
    }

    func testPolicyFallsBackOnInvalidHardwareFormat() {
        let zeroRate = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 1, sampleRate: 0)
        let zeroChannels = VoiceIsolationPolicy.InputCharacteristics(transport: "built-in", channelCount: 0, sampleRate: 48_000)
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: zeroRate), .fallback(.invalidFormat))
        XCTAssertEqual(VoiceIsolationPolicy.decide(enabled: true, input: zeroChannels), .fallback(.invalidFormat))
    }

    func testVoiceIsolationStatusFlags() {
        XCTAssertFalse(VoiceIsolationStatus.disabled.usesSoftGain)
        XCTAssertFalse(VoiceIsolationStatus.disabled.isHardwareActive)

        XCTAssertTrue(VoiceIsolationStatus.hardwareAndSoftGain.usesSoftGain)
        XCTAssertTrue(VoiceIsolationStatus.hardwareAndSoftGain.isHardwareActive)

        let fallback = VoiceIsolationStatus.softGainFallback(.unsupportedTransport)
        XCTAssertTrue(fallback.usesSoftGain)
        XCTAssertFalse(fallback.isHardwareActive)
    }

    func testFallbackReasonDistinguishesUnsupportedTransportMultiChannelAndEngineRejected() {
        XCTAssertEqual(
            MicrophoneInput.resolveFallbackReason(attemptedHardwareVPIO: false, bridgeFallbackCode: 0),
            .unsupportedTransport
        )
        XCTAssertEqual(
            MicrophoneInput.resolveFallbackReason(attemptedHardwareVPIO: true, bridgeFallbackCode: 1),
            .multiChannelInput
        )
        XCTAssertEqual(
            MicrophoneInput.resolveFallbackReason(attemptedHardwareVPIO: true, bridgeFallbackCode: 2),
            .engineRejected
        )
        XCTAssertEqual(
            MicrophoneInput.resolveFallbackReason(attemptedHardwareVPIO: true, bridgeFallbackCode: 0),
            .engineRejected
        )
    }

    func testNormalizerCarriesAndClampsGainAcrossRouteChangeConfigSwitch() {
        // Switching from software fallback (gain 5.0) to hardware AGC (max 2.5) clamps smoothly to 2.5.
        let hardware = WhisperGainNormalizer(config: .withHardwareAGC, initialGain: 5.0)
        XCTAssertEqual(hardware.currentGain, WhisperGainNormalizer.Config.withHardwareAGC.maxGain, accuracy: 0.0001)

        // Switching from hardware AGC (gain 2.2) to software fallback preserves gain and allows climbing to 6.0.
        var software = WhisperGainNormalizer(config: .standard, initialGain: 2.2)
        XCTAssertEqual(software.currentGain, 2.2, accuracy: 0.0001)
        for _ in 0..<20 {
            var whisper = sineWave(count: 1600, amplitude: 0.015)
            software.process(&whisper)
        }
        XCTAssertGreaterThan(software.currentGain, 4.0)
    }

    // MARK: - WhisperGainNormalizer

    func testNormalizerDoesNotAmplifySilenceBelowNoiseFloor() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        var quietHiss = sineWave(count: 1600, amplitude: 0.0008) // RMS ~ 0.00056 < noiseFloorRMS (0.002)
        let original = quietHiss
        let outRMS = normalizer.process(&quietHiss)

        XCTAssertEqual(normalizer.currentGain, 1.0, accuracy: 0.0001)
        XCTAssertEqual(quietHiss, original)
        XCTAssertLessThan(outRMS, 0.001)
    }

    func testNormalizerBoostsQuietWhisperedSpeechTowardTargetRMS() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        var lastRMS: Float = 0
        // Feed 15 consecutive buffers of quiet whispered speech (amplitude 0.02 -> RMS ~0.0141).
        for _ in 0..<15 {
            var buffer = sineWave(count: 1600, amplitude: 0.02)
            lastRMS = normalizer.process(&buffer)
        }
        XCTAssertGreaterThan(normalizer.currentGain, 4.0)
        XCTAssertLessThanOrEqual(normalizer.currentGain, WhisperGainNormalizer.Config.standard.maxGain)
        XCTAssertEqual(lastRMS, WhisperGainNormalizer.Config.standard.targetRMS, accuracy: 0.01)
    }

    func testNormalizerRespectsHardwareAGCCap() {
        var normalizer = WhisperGainNormalizer(config: .withHardwareAGC)
        // Very quiet speech just above noise floor (amplitude 0.006 -> RMS ~0.0042)
        for _ in 0..<25 {
            var buffer = sineWave(count: 1600, amplitude: 0.006)
            normalizer.process(&buffer)
        }
        XCTAssertEqual(normalizer.currentGain, WhisperGainNormalizer.Config.withHardwareAGC.maxGain, accuracy: 0.05)
    }

    func testNormalizerLeavesNormalSpeechUnmodified() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        var normalSpeech = sineWave(count: 1600, amplitude: 0.25) // RMS ~0.177 >= targetRMS 0.08
        let original = normalSpeech
        normalizer.process(&normalSpeech)

        XCTAssertEqual(normalizer.currentGain, 1.0, accuracy: 0.0001)
        XCTAssertEqual(normalSpeech, original)
    }

    func testNormalizerSmoothlyReleasesGainWhenSilenceReturns() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        for _ in 0..<12 {
            var whisper = sineWave(count: 1600, amplitude: 0.02)
            normalizer.process(&whisper)
        }
        let boostedGain = normalizer.currentGain
        XCTAssertGreaterThan(boostedGain, 4.0)

        // Feed silence; gain should decay smoothly back toward 1.0 without jumping abruptly in 1 buffer.
        var silence = [Float](repeating: 0, count: 1600)
        normalizer.process(&silence)
        XCTAssertLessThan(normalizer.currentGain, boostedGain)
        XCTAssertGreaterThan(normalizer.currentGain, 1.5)

        for _ in 0..<40 {
            var s = [Float](repeating: 0, count: 1600)
            normalizer.process(&s)
        }
        XCTAssertLessThan(normalizer.currentGain, 1.05)
    }

    func testSoftLimiterPassesLinearBelowKneeAndCompressesPeaksSmoothly() {
        // Linear passthrough below knee
        XCTAssertEqual(WhisperGainNormalizer.softLimit(0.5, knee: 0.85), 0.5, accuracy: 0.00001)
        XCTAssertEqual(WhisperGainNormalizer.softLimit(-0.85, knee: 0.85), -0.85, accuracy: 0.00001)

        // Smooth bounded saturation above knee
        let mild = WhisperGainNormalizer.softLimit(1.0, knee: 0.85)
        let loud = WhisperGainNormalizer.softLimit(5.0, knee: 0.85)
        let negLoud = WhisperGainNormalizer.softLimit(-5.0, knee: 0.85)

        XCTAssertGreaterThan(mild, 0.85)
        XCTAssertLessThan(mild, 0.98)
        XCTAssertGreaterThan(loud, mild)
        XCTAssertLessThanOrEqual(loud, 0.98)
        XCTAssertEqual(negLoud, -loud, accuracy: 0.00001)

        // Non-finite values sanitize to 0
        XCTAssertEqual(WhisperGainNormalizer.softLimit(.nan), 0)
        XCTAssertEqual(WhisperGainNormalizer.softLimit(.infinity), 0)
    }

    func testNormalizerPreventsClippingOnSuddenTransientAfterWhisper() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        // Ramp gain up on quiet speech
        for _ in 0..<15 {
            var whisper = sineWave(count: 1600, amplitude: 0.02)
            normalizer.process(&whisper)
        }
        // Sudden loud transient spike while gain is still elevated
        var loudSpike = sineWave(count: 1600, amplitude: 0.7)
        normalizer.process(&loudSpike)
        let maxAbs = loudSpike.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(maxAbs, 0.98)
    }

    func testNormalizerResetRestoresUnityGain() {
        var normalizer = WhisperGainNormalizer(config: .standard)
        for _ in 0..<10 {
            var whisper = sineWave(count: 1600, amplitude: 0.02)
            normalizer.process(&whisper)
        }
        XCTAssertGreaterThan(normalizer.currentGain, 2.0)
        normalizer.reset()
        XCTAssertEqual(normalizer.currentGain, 1.0)
    }

    // MARK: - Helpers

    private func sineWave(count: Int, frequency: Float = 440, sampleRate: Float = 16_000, amplitude: Float) -> [Float] {
        (0..<count).map { i in
            amplitude * sin(2 * Float.pi * frequency * Float(i) / sampleRate)
        }
    }
}
