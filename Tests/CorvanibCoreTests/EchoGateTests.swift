import Foundation
import Testing
@testable import CorvanibCore

@Suite struct EchoGateTests {
    /// Deterministic pseudo-random speech-like broadband signal so lag correlation has a sharp peak.
    private static func syntheticSignal(count: Int, seed: UInt64, amplitude: Float = 0.25) -> [Float] {
        var state = seed == 0 ? 1 : seed
        var out = [Float](repeating: 0, count: count)
        var prev: Float = 0
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let raw = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            // Gentle one-pole low-pass + voice-band modulation so it behaves like real speech.
            let shaped = 0.65 * raw + 0.35 * prev
            prev = shaped
            let env: Float = 0.7 + 0.3 * sin(Float(i) * 0.013)
            out[i] = shaped * amplitude * env
        }
        return out
    }

    @Test func suppressesDelayedAcousticBleedAcrossLagRange() {
        let remote = Self.syntheticSignal(count: 4_000, seed: 42, amplitude: 0.30)
        let frameSize = 320

        for lagMs in [0, 35, 75, 115] {
            let lagSamples = lagMs * 16
            let start = remote.count - frameSize - lagSamples
            let micBleed = remote[start..<(start + frameSize)].map { $0 * 0.40 }

            var gate = EchoGate()
            let analysis = gate.analyzeFrame(mic: micBleed, remoteHistory: remote)
            #expect(analysis.isBleed)
            #expect(analysis.bestLagSamples == lagSamples)
            #expect(analysis.correlation > 0.95)
            #expect(analysis.gain == gate.config.bleedAttenuation)

            let gated = gate.processMicFrame(mic: micBleed, remoteHistory: remote)
            let inputRMS = WhisperGainNormalizer.rms(of: micBleed)
            let outputRMS = WhisperGainNormalizer.rms(of: gated)
            #expect(outputRMS < inputRMS * 0.1)
        }
    }

    @Test func suppressesPhaseInvertedAcousticBleed() {
        let remote = Self.syntheticSignal(count: 3_200, seed: 77, amplitude: 0.28)
        let frameSize = 320
        let lagSamples = 640 // 40 ms
        let start = remote.count - frameSize - lagSamples
        let invertedBleed = remote[start..<(start + frameSize)].map { -$0 * 0.35 }

        var gate = EchoGate()
        let gated = gate.processMicFrame(mic: invertedBleed, remoteHistory: remote)
        #expect(gate.lastAnalysis.isBleed)
        #expect(gate.lastAnalysis.bestLagSamples == lagSamples)
        #expect(WhisperGainNormalizer.rms(of: gated) < WhisperGainNormalizer.rms(of: invertedBleed) * 0.1)
    }

    @Test func passesUncorrelatedHeadphoneAudioUntouched() {
        let remote = Self.syntheticSignal(count: 3_200, seed: 101, amplitude: 0.30)
        let localVoice = Self.syntheticSignal(count: 320, seed: 9999, amplitude: 0.18)

        var gate = EchoGate()
        let analysis = gate.analyzeFrame(mic: localVoice, remoteHistory: remote)
        #expect(!analysis.isBleed)
        #expect(analysis.gain == 1.0)

        let output = gate.processMicFrame(mic: localVoice, remoteHistory: remote)
        #expect(output == localVoice)

        // DC offset on a cheap USB mic must not cause false bleed correlation.
        let dcBiasedRemote = remote.map { $0 + 0.1 }
        let dcBiasedMic = localVoice.map { $0 + 0.08 }
        let dcOutput = gate.processMicFrame(mic: dcBiasedMic, remoteHistory: dcBiasedRemote)
        #expect(!gate.lastAnalysis.isBleed)
        #expect(dcOutput == dcBiasedMic)
    }

    @Test func passesMicUntouchedWhenRemoteIsQuiet() {
        let quietRemote = [Float](repeating: 0.0005, count: 3_200)
        let mic = Self.syntheticSignal(count: 320, seed: 55, amplitude: 0.12)

        var gate = EchoGate()
        let output = gate.processMicFrame(mic: mic, remoteHistory: quietRemote)
        #expect(!gate.lastAnalysis.isBleed)
        #expect(output == mic)
    }

    @Test func preservesLocalVoiceDuringDoubleTalk() {
        let remote = Self.syntheticSignal(count: 3_200, seed: 303, amplitude: 0.30)
        let localVoice = Self.syntheticSignal(count: 320, seed: 8080, amplitude: 0.22)
        let lagSamples = 480 // 30 ms
        let start = remote.count - 320 - lagSamples
        let mixed = zip(localVoice, remote[start..<(start + 320)]).map { local, echo in
            local + echo * 0.30
        }

        var gate = EchoGate()
        let analysis = gate.analyzeFrame(mic: mixed, remoteHistory: remote)
        #expect(!analysis.isBleed)
        #expect(analysis.gain == 1.0)

        let output = gate.processMicFrame(mic: mixed, remoteHistory: remote)
        #expect(output == mixed)
    }

    @Test func processMicSamplesHandlesMultiFrameBuffers() {
        let remote = Self.syntheticSignal(count: 4_800, seed: 19, amplitude: 0.30)
        let chunkLength = 1_024
        let lagSamples = 512 // 32 ms
        let start = remote.count - chunkLength - lagSamples
        let bleedChunk = remote[start..<(start + chunkLength)].map { $0 * 0.35 }

        var gate = EchoGate()
        let output = gate.processMicSamples(bleedChunk, remoteHistory: remote)
        #expect(output.count == bleedChunk.count)
        #expect(WhisperGainNormalizer.rms(of: output) < WhisperGainNormalizer.rms(of: bleedChunk) * 0.1)
    }

    @Test func detectsEchoedTranscriptUtteranceWhenTimeOverlapTokensAndRemoteDominanceMatch() {
        let remote = [
            EchoCandidate(
                text: "Alright, let's walk through the launch timeline first.",
                startSeconds: 10.0,
                endSeconds: 14.2,
                rms: 0.14
            )
        ]

        let echoed = EchoGate.isEchoedUtterance(
            micText: "Alright lets walk through the launch timeline first",
            micStart: 10.4,
            micEnd: 14.5,
            micRMS: 0.05,
            remoteUtterances: remote
        )
        #expect(echoed)

        // Slight offset within ±1.5 s still matches.
        let slightlyDelayed = EchoGate.isEchoedUtterance(
            micText: "let's walk through the launch timeline first",
            micStart: 15.1,
            micEnd: 17.0,
            micRMS: 0.04,
            remoteUtterances: remote
        )
        #expect(slightlyDelayed)
    }

    @Test func doesNotDropUtteranceWhenTimeWindowOrOverlapOrRMSDominanceFails() {
        let remote = [
            EchoCandidate(
                text: "Alright, let's walk through the launch timeline first.",
                startSeconds: 10.0,
                endSeconds: 14.0,
                rms: 0.10
            )
        ]

        // Outside ±1.5 s window -> keep.
        #expect(!EchoGate.isEchoedUtterance(
            micText: "Alright, let's walk through the launch timeline first.",
            micStart: 16.0,
            micEnd: 19.0,
            micRMS: 0.04,
            remoteUtterances: remote
        ))

        // Mic RMS louder than remote -> local speaker spoke, keep.
        #expect(!EchoGate.isEchoedUtterance(
            micText: "Alright, let's walk through the launch timeline first.",
            micStart: 10.2,
            micEnd: 14.1,
            micRMS: 0.15,
            remoteUtterances: remote
        ))

        // Different content (Jaccard <= 0.75) -> keep.
        #expect(!EchoGate.isEchoedUtterance(
            micText: "Sounds good, I will review the backend latency numbers next.",
            micStart: 10.2,
            micEnd: 14.1,
            micRMS: 0.04,
            remoteUtterances: remote
        ))

        // Empty text -> keep.
        #expect(!EchoGate.isEchoedUtterance(
            micText: "   ",
            micStart: 10.2,
            micEnd: 14.1,
            micRMS: 0.01,
            remoteUtterances: remote
        ))
    }

    // MARK: - Layer 1: Multi-Tap Room Impulse, High Mic Gain, Double-Talk, Hangover, Ring Buffer

    /// Generates speech-like bursty broadband audio (syllables separated by brief pauses) for realistic AEC testing.
    private static func speechBurstSignal(
        count: Int,
        seed: UInt64,
        amplitude: Float = 0.28,
        syllableHz: Float = 4.2,
        phraseHz: Float = 1.7,
        phaseOffset: Float = 0
    ) -> [Float] {
        var state = seed == 0 ? 1 : seed
        var out = [Float](repeating: 0, count: count)
        var prev: Float = 0
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let raw = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            let shaped = 0.60 * raw + 0.40 * prev
            prev = shaped
            let t = Float(i) / 16_000.0
            let env = max(
                0.05,
                0.55 + 0.45 * sin(2 * .pi * syllableHz * t + phaseOffset) * cos(2 * .pi * phraseHz * t + phaseOffset * 0.7)
            )
            out[i] = shaped * amplitude * env
        }
        return out
    }

    /// Convolves a far-end signal with a multi-tap room impulse response (bulk delay + phase-scrambled reflections).
    private static func convolveRoom(_ remote: [Float], taps: [(lagSamples: Int, gain: Float)]) -> [Float] {
        var out = [Float](repeating: 0, count: remote.count)
        for i in 0..<remote.count {
            var sum: Float = 0
            for tap in taps {
                let src = i - tap.lagSamples
                if src >= 0 {
                    sum += remote[src] * tap.gain
                }
            }
            out[i] = sum
        }
        return out
    }

    @Test func suppressesPhaseDistortedMultiTapRoomBleedEvenWhenMicExceedsRemoteRMS() {
        let totalSamples = 20_800 // 1.3 s at 16 kHz
        let remote = Self.speechBurstSignal(count: totalSamples, seed: 4242, amplitude: 0.22)

        // Multi-tap room impulse response with alternating-sign reflections starting at 30 ms (480 samples)
        // and overall coupling gain > 1.0 (simulating high macOS mic AGC / low speaker volume).
        let roomTaps: [(Int, Float)] = [
            (480, 0.55),
            (515, -0.62),
            (563, 0.58),
            (619, -0.52),
            (684, 0.46),
            (741, -0.40),
            (812, 0.34),
            (890, -0.26),
        ]
        let roomBleed = Self.convolveRoom(remote, taps: roomTaps)

        var gate = EchoGate()
        let frameSize = gate.config.frameSize
        let lead = gate.requiredRemoteLeadSamples
        let startFrameIndex = 2_400

        // Verify raw single-lag waveform correlation is genuinely degraded (< 0.55) AND micRMS >= remoteRMS.
        let probeFrame = Array(roomBleed[(startFrameIndex + 1_600)..<(startFrameIndex + 1_600 + frameSize)])
        let probeHistory = Array(remote[max(0, startFrameIndex + 1_600 - lead)..<(startFrameIndex + 1_600 + frameSize)])
        let rawAnalysis = gate.analyzeFrame(mic: probeFrame, remoteHistory: probeHistory)
        #expect(rawAnalysis.correlation < 0.55)
        #expect(rawAnalysis.micRMS >= rawAnalysis.remoteRMS)

        var steadyInputSq: Double = 0
        var steadyOutputSq: Double = 0
        var steadyBleedFrames = 0
        var steadyTotalFrames = 0

        var pos = startFrameIndex
        while pos + frameSize <= totalSamples {
            let micFrame = Array(roomBleed[pos..<(pos + frameSize)])
            let histStart = max(0, pos - lead)
            let hist = Array(remote[histStart..<(pos + frameSize)])
            let out = gate.processMicFrame(mic: micFrame, remoteHistory: hist)

            // Measure after ~300 ms convergence warmup.
            if pos >= startFrameIndex + 4_800 {
                steadyTotalFrames += 1
                if gate.lastAnalysis.isBleed { steadyBleedFrames += 1 }
                for s in micFrame { steadyInputSq += Double(s * s) }
                for s in out { steadyOutputSq += Double(s * s) }
            }
            pos += frameSize
        }

        let inRMS = sqrt(steadyInputSq / Double(steadyTotalFrames * frameSize))
        let outRMS = sqrt(steadyOutputSq / Double(steadyTotalFrames * frameSize))
        #expect(steadyBleedFrames >= Int(Double(steadyTotalFrames) * 0.85))
        #expect(outRMS < inRMS * 0.12)
        #expect(gate.estimatedCouplingGain > 1.0)
    }

    @Test func suppressesNonlinearPhaseScrambledBleedViaEnvelopeCoherenceAlone() {
        let totalSamples = 20_800 // 1.3 s
        let remote = Self.speechBurstSignal(count: totalSamples, seed: 1337, amplitude: 0.28)
        // Simulate heavily clipped laptop speakers + diffuse phase-scrambled room reverb
        // (hard nonlinear saturation + 12 alternating-sign reflections).
        let clipped = remote.map { Float(tanh(Double($0) * 6.0)) * 0.18 }
        let diffuseTaps: [(Int, Float)] = [
            (640, 0.32), (669, -0.35), (703, 0.31), (748, -0.29),
            (791, 0.27), (845, -0.25), (902, 0.23), (960, -0.20),
            (1_024, 0.18), (1_091, -0.15), (1_160, 0.12), (1_230, -0.10),
        ]
        let nonlinearBleed = Self.convolveRoom(clipped, taps: diffuseTaps)

        // Disable NLMS so ONLY the phase-invariant envelope coherence gate is exercised.
        var gate = EchoGate(config: EchoGate.Config(enableNLMS: false))
        let frameSize = gate.config.frameSize
        let lead = gate.requiredRemoteLeadSamples
        var steadyBleed = 0
        var steadyTotal = 0

        var pos = 2_400
        while pos + frameSize <= totalSamples {
            let micFrame = Array(nonlinearBleed[pos..<(pos + frameSize)])
            let hist = Array(remote[max(0, pos - lead)..<(pos + frameSize)])
            _ = gate.processMicFrame(mic: micFrame, remoteHistory: hist)
            if pos >= 2_400 + 6_400 {
                steadyTotal += 1
                if gate.lastAnalysis.isBleed { steadyBleed += 1 }
            }
            pos += frameSize
        }
        #expect(steadyBleed >= Int(Double(steadyTotal) * 0.80))
    }

    @Test func multiFrameHeadphoneSpeechPassesUntouchedAndConvergedDoubleTalkIsPreserved() {
        let totalSamples = 20_800 // 1.3 s
        let remote = Self.speechBurstSignal(count: totalSamples, seed: 505, amplitude: 0.26, syllableHz: 4.2, phraseHz: 1.7, phaseOffset: 0.0)
        // Independent speaker with distinct syllabic cadence and phase.
        let localVoice = Self.speechBurstSignal(count: totalSamples, seed: 9191, amplitude: 0.24, syllableHz: 2.9, phraseHz: 1.1, phaseOffset: 2.1)

        // 1. Headphone user: remote active, local voice completely uncorrelated -> untouched, coupling stays 0.
        var headphoneGate = EchoGate()
        let frameSize = headphoneGate.config.frameSize
        let lead = headphoneGate.requiredRemoteLeadSamples
        var pos = 2_400
        while pos + frameSize <= totalSamples {
            let micFrame = Array(localVoice[pos..<(pos + frameSize)])
            let hist = Array(remote[max(0, pos - lead)..<(pos + frameSize)])
            let out = headphoneGate.processMicFrame(mic: micFrame, remoteHistory: hist)
            #expect(!headphoneGate.lastAnalysis.isBleed)
            #expect(out == micFrame)
            pos += frameSize
        }
        #expect(headphoneGate.estimatedCouplingGain == 0)

        // 2. Open-speaker user: converge NLMS on multi-tap bleed first, then user speaks (double-talk).
        let roomTaps: [(Int, Float)] = [(400, 0.35), (455, -0.25), (530, 0.18)]
        let bleed = Self.convolveRoom(remote, taps: roomTaps)
        var openGate = EchoGate()

        // Warm up on 500 ms of remote-only bleed.
        pos = 2_400
        while pos < 10_400 {
            let micFrame = Array(bleed[pos..<(pos + frameSize)])
            let hist = Array(remote[max(0, pos - lead)..<(pos + frameSize)])
            _ = openGate.processMicFrame(mic: micFrame, remoteHistory: hist)
            pos += frameSize
        }
        #expect(openGate.estimatedCouplingGain > 0.2)

        // User starts speaking over remote audio -> active local speech frames must NOT be attenuated!
        var preservedFrames = 0
        var activeLocalFrames = 0
        while pos + frameSize <= totalSamples {
            let localSlice = Array(localVoice[pos..<(pos + frameSize)])
            let localRMS = WhisperGainNormalizer.rms(of: localSlice)
            let mixed = (0..<frameSize).map { i in localSlice[i] + bleed[pos + i] }
            let hist = Array(remote[max(0, pos - lead)..<(pos + frameSize)])
            let out = openGate.processMicFrame(mic: mixed, remoteHistory: hist)
            if localRMS > 0.05 {
                activeLocalFrames += 1
                if !openGate.lastAnalysis.isBleed && WhisperGainNormalizer.rms(of: out) > localRMS * 0.5 {
                    preservedFrames += 1
                }
            }
            pos += frameSize
        }
        #expect(activeLocalFrames >= 8)
        #expect(preservedFrames >= Int(Double(activeLocalFrames) * 0.85))
    }

    @Test func hangoverSuppressesReverbTailButReleasesImmediatelyOnUserSpeech() {
        let remote = Self.speechBurstSignal(count: 6_400, seed: 313, amplitude: 0.28)
        let lagSamples = 480
        var gate = EchoGate()
        let frameSize = gate.config.frameSize

        // Trigger bleed on an active remote frame.
        let activeStart = remote.count - frameSize - lagSamples
        let bleedFrame = remote[activeStart..<(activeStart + frameSize)].map { $0 * 0.45 }
        _ = gate.processMicFrame(mic: bleedFrame, remoteHistory: remote)
        #expect(gate.lastAnalysis.isBleed)

        // Remote stops -> quiet decaying reverb tail is still suppressed during hangover.
        let silentRemote = [Float](repeating: 0, count: 3_200)
        let reverbTail = Self.syntheticSignal(count: frameSize, seed: 77, amplitude: 0.015)
        let gatedTail = gate.processMicFrame(mic: reverbTail, remoteHistory: silentRemote)
        #expect(gate.lastAnalysis.isBleed)
        #expect(WhisperGainNormalizer.rms(of: gatedTail) < WhisperGainNormalizer.rms(of: reverbTail) * 0.1)

        // User jumps in loudly -> hangover cancels immediately and speech passes untouched.
        let userSpeech = Self.syntheticSignal(count: frameSize, seed: 88, amplitude: 0.20)
        let passedUser = gate.processMicFrame(mic: userSpeech, remoteHistory: silentRemote)
        #expect(!gate.lastAnalysis.isBleed)
        #expect(passedUser == userSpeech)
    }

    @Test func timestampedRemoteAudioBufferAlignsClockWindowsAcrossSegments() {
        var buffer = TimestampedRemoteAudioBuffer(sampleRate: 16_000, maxRetentionSeconds: 1.5)
        // Push 3 remote chunks: [0.0, 0.25), [0.25, 0.50), [0.50, 0.75) with distinctive constant values.
        buffer.append(samples: [Float](repeating: 1.0, count: 4_000), startSeconds: 0.0)
        buffer.append(samples: [Float](repeating: 2.0, count: 4_000), startSeconds: 0.25)
        buffer.append(samples: [Float](repeating: 3.0, count: 4_000), startSeconds: 0.50)

        // Slice [0.20, 0.55) = 5600 samples: 800 of 1.0, 4000 of 2.0, 800 of 3.0.
        let slice = buffer.slice(endingAt: 0.55, sampleCount: 5_600)
        #expect(slice.count == 5_600)
        #expect(slice[0] == 1.0)
        #expect(slice[799] == 1.0)
        #expect(slice[800] == 2.0)
        #expect(slice[4_799] == 2.0)
        #expect(slice[4_800] == 3.0)
        #expect(slice[5_599] == 3.0)

        // Advance past 1.5 s retention -> oldest segment pruned cleanly, unrecorded pre-window zero-padded.
        buffer.append(samples: [Float](repeating: 4.0, count: 8_000), startSeconds: 2.0)
        let lateSlice = buffer.slice(endingAt: 2.5, sampleCount: 12_000) // [1.75, 2.5)
        #expect(lateSlice[0] == 0.0)
        #expect(lateSlice[4_000] == 4.0)
        #expect(lateSlice[11_999] == 4.0)
    }

    @Test func passesIndependentHarmonicVoicedHeadphoneSpeechUntouched() {
        /// Generates a realistic glottal harmonic vowel train with pitch fundamental `f0` and slow vibrato.
        func harmonicVoice(count: Int, f0: Double, amplitude: Float, syllableHz: Double, phase: Double) -> [Float] {
            let sr = 16_000.0
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let t = Double(i) / sr
                let env = max(0.15, 0.58 + 0.42 * sin(2.0 * .pi * syllableHz * t + phase))
                var sample = 0.0
                for h in 1...10 {
                    let freq = f0 * Double(h)
                    let weight = 1.0 / Double(h)
                    sample += weight * sin(2.0 * .pi * freq * t + Double(h) * 0.37)
                }
                out[i] = Float(sample * env) * amplitude * 0.45
            }
            return out
        }

        let totalSamples = 32_000 // 2.0 s (~92 frames after lead)
        let remote = harmonicVoice(count: totalSamples, f0: 135.0, amplitude: 0.30, syllableHz: 3.7, phase: 0.0)
        let local = harmonicVoice(count: totalSamples, f0: 168.0, amplitude: 0.22, syllableHz: 2.3, phase: 1.9)

        var gate = EchoGate()
        let frameSize = gate.config.frameSize
        let lead = gate.requiredRemoteLeadSamples
        var falseBleedFrames = 0
        var totalFrames = 0

        var pos = 2_560
        while pos + frameSize <= totalSamples {
            let micFrame = Array(local[pos..<(pos + frameSize)])
            let hist = Array(remote[max(0, pos - lead)..<(pos + frameSize)])
            let out = gate.processMicFrame(mic: micFrame, remoteHistory: hist)
            totalFrames += 1
            if gate.lastAnalysis.isBleed {
                falseBleedFrames += 1
            }
            #expect(out == micFrame)
            pos += frameSize
        }

        #expect(totalFrames >= 90)
        #expect(falseBleedFrames == 0)
        #expect(gate.estimatedCouplingGain == 0)
    }

    @Test func processMicSamplesHandlesNon320Aligned341SampleHeadphoneChunksWithoutStubFalseBleed() {
        let totalSamples = 33_000 // > 86 chunks of 341 samples after lead
        let remote = Self.speechBurstSignal(count: totalSamples, seed: 505, amplitude: 0.26, syllableHz: 4.2, phraseHz: 1.7, phaseOffset: 0.0)
        let local = Self.speechBurstSignal(count: totalSamples, seed: 9191, amplitude: 0.24, syllableHz: 2.9, phraseHz: 1.1, phaseOffset: 2.1)

        var gate = EchoGate()
        let chunkSize = 341 // 1024 @ 48 kHz resampled to 16 kHz -> 320 + 21-sample stub
        let lead = gate.requiredRemoteLeadSamples
        var falseBleedChunks = 0
        var totalChunks = 0

        var pos = 2_560
        while pos + chunkSize <= totalSamples {
            let micChunk = Array(local[pos..<(pos + chunkSize)])
            let hist = Array(remote[max(0, pos - lead)..<(pos + chunkSize)])
            let out = gate.processMicSamples(micChunk, remoteHistory: hist)
            totalChunks += 1
            if gate.lastAnalysis.isBleed {
                falseBleedChunks += 1
            }
            #expect(out == micChunk)
            pos += chunkSize
        }

        #expect(totalChunks >= 85)
        #expect(falseBleedChunks == 0)
        #expect(gate.estimatedCouplingGain == 0)
    }

    @Test func micEchoAlignmentBufferReframesAndHolds100msChunksUntilRemoteArrivesOrWaitExpires() {
        var queue = MicEchoAlignmentBuffer(
            frameSize: 320,
            sampleRate: 16_000,
            maxHoldSeconds: 0.045,
            remoteFutureMarginSeconds: 0.020
        )

        // 1. 341-sample chunks reframe cleanly into exact 320-sample frames with zero 21-sample stubs.
        queue.append(samples: [Float](repeating: 0.1, count: 341), startSeconds: 0.0, arrivalSeconds: 0.021)
        #expect(queue.pendingFrameCount == 1)
        #expect(queue.remainderSampleCount == 21)

        // With remote only at 0.020 (< 0.020 + 0.020 margin) and wait = 0 ms, frame holds.
        #expect(queue.drainReady(nowSeconds: 0.021, latestRemoteEnd: 0.020).isEmpty)

        // As soon as remote advances to 0.040, the exact 320-sample frame drains immediately.
        let drained1 = queue.drainReady(nowSeconds: 0.030, latestRemoteEnd: 0.040)
        #expect(drained1.count == 1)
        #expect(drained1[0].samples.count == 320)
        #expect(abs(drained1[0].startSeconds - 0.0) < 1e-6)

        // 2. A 100 ms (1600-sample) AVAudioEngine chunk splits into five 20 ms frames; trailing frame
        //    MUST NOT fire immediately on arrival just because chunk duration (100 ms) >= 45 ms!
        queue.reset()
        queue.append(samples: [Float](repeating: 0.2, count: 1_600), startSeconds: 1.0, arrivalSeconds: 1.100)
        #expect(queue.pendingFrameCount == 5)
        #expect(queue.remainderSampleCount == 0)

        // Remote covers up to 1.100 -> first 4 frames ([1.00..1.08], needing <= 1.100) drain;
        // 5th frame ([1.08..1.10], needing 1.120) waits because actual wait time is 0 ms (< 45 ms).
        let drainedBatch = queue.drainReady(nowSeconds: 1.100, latestRemoteEnd: 1.100)
        #expect(drainedBatch.count == 4)
        #expect(queue.pendingFrameCount == 1)

        // Remote advances to 1.120 -> 5th frame drains immediately with full remote coverage (no 20 ms zero hole).
        let drainedFifth = queue.drainReady(nowSeconds: 1.115, latestRemoteEnd: 1.120)
        #expect(drainedFifth.count == 1)
        #expect(abs(drainedFifth[0].startSeconds - 1.08) < 1e-6)

        // 3. When remote is absent, frame releases after 45 ms of actual wait time; flushAll drains remainder on stop.
        queue.append(samples: [Float](repeating: 0.3, count: 380), startSeconds: 2.0, arrivalSeconds: 2.024)
        #expect(queue.drainReady(nowSeconds: 2.050, latestRemoteEnd: nil).isEmpty)
        let timedOut = queue.drainReady(nowSeconds: 2.070, latestRemoteEnd: nil)
        #expect(timedOut.count == 1)
        #expect(timedOut[0].samples.count == 320)

        let flushed = queue.flushAll(nowSeconds: 2.070)
        #expect(flushed.count == 1)
        #expect(flushed[0].samples.count == 60)
    }

    // MARK: - Layer 2: Word-Level Transcript Span Echo Stripping

    @Test func stripsEchoedTailFromMixedUtterancePreservingLocalWordsAndPunctuation() {
        // Case 1: "Okay, let's ship the API on Friday" (even when micRMS >= remoteRMS!)
        let res1 = EchoGate.stripEchoedSpans(
            micText: "Okay, let's ship the API on Friday",
            micStart: 10.0,
            micEnd: 14.0,
            micRMS: 0.24,
            remoteUtterances: [
                EchoCandidate(
                    text: "Let's ship the API on Friday",
                    startSeconds: 10.5,
                    endSeconds: 13.8,
                    rms: 0.14
                ),
            ]
        )
        #expect(res1.wasModified)
        #expect(!res1.droppedEntirely)
        #expect(res1.text == "Okay")

        // Case 2: Preserves multi-word local lead-in with original casing & sentence punctuation.
        let res2 = EchoGate.stripEchoedSpans(
            micText: "Okay, yeah. So I think we should ship the API on Friday.",
            micStart: 20.0,
            micEnd: 25.0,
            micRMS: 0.22,
            remoteUtterances: [
                EchoCandidate(
                    text: "So I think we should ship the API on Friday",
                    startSeconds: 20.8,
                    endSeconds: 24.8,
                    rms: 0.12
                ),
            ]
        )
        #expect(res2.wasModified)
        #expect(!res2.droppedEntirely)
        #expect(res2.text == "Okay, yeah.")
    }

    @Test func stripsCrossChunkRemoteBleedAcrossTwoConsecutiveRemoteChunks() {
        let remote = [
            EchoCandidate(text: "So I think we should", startSeconds: 10.0, endSeconds: 12.4, rms: 0.12),
            EchoCandidate(text: "ship the API on Friday morning.", startSeconds: 12.5, endSeconds: 15.2, rms: 0.11),
        ]

        let mixed = EchoGate.stripEchoedSpans(
            micText: "Yeah, so I think we should ship the API on Friday morning.",
            micStart: 9.8,
            micEnd: 15.4,
            micRMS: 0.19,
            remoteUtterances: remote
        )
        #expect(mixed.wasModified)
        #expect(!mixed.droppedEntirely)
        #expect(mixed.text == "Yeah")

        let pureEcho = EchoGate.stripEchoedSpans(
            micText: "So I think we should ship the API on Friday morning.",
            micStart: 10.1,
            micEnd: 15.3,
            micRMS: 0.18,
            remoteUtterances: remote
        )
        #expect(pureEcho.wasModified)
        #expect(pureEcho.droppedEntirely)
        #expect(pureEcho.text.isEmpty)
    }

    @Test func stripsEchoedSentenceContainingMinorASRTypoOrHomophoneSlip() {
        let remote = [
            EchoCandidate(
                text: "We should definitely ship their API on Friday morning.",
                startSeconds: 5.0,
                endSeconds: 9.0,
                rms: 0.15
            ),
        ]

        // 1-word substitution ("app" vs "API") + homophone ("there" vs "their") inside echoed sentence.
        let res = EchoGate.stripEchoedSpans(
            micText: "Okay. We should definitely ship there app on Friday morning.",
            micStart: 4.8,
            micEnd: 9.2,
            micRMS: 0.20,
            remoteUtterances: remote
        )
        #expect(res.wasModified)
        #expect(!res.droppedEntirely)
        #expect(res.text == "Okay.")

        // Pure echo with 1-word ASR typo and a stray hesitation prefix -> dropped entirely.
        let strayRes = EchoGate.stripEchoedSpans(
            micText: "Uh, we should definitely ship there app on Friday morning.",
            micStart: 4.8,
            micEnd: 9.2,
            micRMS: 0.20,
            remoteUtterances: remote
        )
        #expect(strayRes.wasModified)
        #expect(strayRes.droppedEntirely)
        #expect(strayRes.text.isEmpty)
    }

    @Test func preservesGenuineShortUserWordWhenRemoteSpeaksRightAfter() {
        // Remote says a completely different sentence right after user says "Okay".
        let diffRemote = [
            EchoCandidate(
                text: "Let's walk through the launch checklist before noon.",
                startSeconds: 5.4,
                endSeconds: 8.8,
                rms: 0.25
            ),
        ]
        let kept1 = EchoGate.stripEchoedSpans(
            micText: "Okay",
            micStart: 5.0,
            micEnd: 5.4,
            micRMS: 0.16,
            remoteUtterances: diffRemote
        )
        #expect(!kept1.wasModified)
        #expect(!kept1.droppedEntirely)
        #expect(kept1.text == "Okay")

        // Even if remote ALSO happens to start a longer sentence with "Okay", do not eat user's backchannel.
        let sameStarterRemote = [
            EchoCandidate(
                text: "Okay, let's walk through the launch checklist.",
                startSeconds: 5.2,
                endSeconds: 8.5,
                rms: 0.24
            ),
        ]
        let kept2 = EchoGate.stripEchoedSpans(
            micText: "Okay",
            micStart: 5.0,
            micEnd: 5.4,
            micRMS: 0.16,
            remoteUtterances: sameStarterRemote
        )
        #expect(!kept2.wasModified)
        #expect(!kept2.droppedEntirely)
        #expect(kept2.text == "Okay")
    }
}
