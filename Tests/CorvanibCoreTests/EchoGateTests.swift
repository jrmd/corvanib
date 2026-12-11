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
}
