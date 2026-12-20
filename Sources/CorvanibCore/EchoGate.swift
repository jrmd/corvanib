import Accelerate
import Foundation

/// Lightweight remote utterance summary for transcript-level echo deduplication without coupling to meeting models.
public struct EchoCandidate: Sendable, Equatable {
    public let text: String
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval
    public let rms: Float

    public init(text: String, startSeconds: TimeInterval, endSeconds: TimeInterval, rms: Float) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.rms = rms
    }
}

/// Outcome of word-level echo span stripping against overlapping remote utterances.
public struct EchoStripResult: Sendable, Equatable {
    public let text: String
    public let wasModified: Bool
    public let droppedEntirely: Bool
    public let matchedTokenCount: Int
    public let totalTokenCount: Int

    public init(
        text: String,
        wasModified: Bool,
        droppedEntirely: Bool,
        matchedTokenCount: Int,
        totalTokenCount: Int
    ) {
        self.text = text
        self.wasModified = wasModified
        self.droppedEntirely = droppedEntirely
        self.matchedTokenCount = matchedTokenCount
        self.totalTokenCount = totalTokenCount
    }
}

/// Acoustic echo canceller, phase-invariant bleed suppressor, and transcript span echo filter for open-speaker calls.
///
/// Layer 1 combines:
/// - Normalized cross-correlation across `0...maxLagSamples` (instant single-frame lock for clean direct bleed)
/// - A causal NLMS adaptive filter (`vDSP_dotpr` / `vDSP_vsma`) with double-talk freeze to learn multi-tap room
///   impulse responses and cancel linear echo directly
/// - A phase-invariant 5 ms subband envelope coherence detector with self-calibrating coupling gain (`G_bleed`)
///   and short reverberation hangover so `StreamingChunker` closes mic chunks promptly after local speech ends
///
/// Layer 2 (`stripEchoedSpans`) stitches all temporally overlapping remote utterances and strips echoed word spans
/// while preserving any preceding or trailing speech the local user actually spoke.
public struct EchoGate: Sendable {
    public struct Config: Sendable, Equatable {
        public let sampleRate: Int
        public let frameSize: Int
        public let maxLagSamples: Int
        public let remoteActiveRMS: Float
        public let correlationThreshold: Float
        public let maxBleedEnergyRatio: Float
        public let doubleTalkResidualRatio: Float
        public let doubleTalkResidualFloor: Float
        public let bleedAttenuation: Float
        public let nlmsFilterLength: Int
        public let nlmsStepSize: Float
        public let nlmsRegularization: Float
        public let envelopeCorrelationThreshold: Float
        public let hangoverFrames: Int
        public let enableNLMS: Bool

        public init(
            sampleRate: Int = 16_000,
            frameSize: Int = 320,
            maxLagSamples: Int = 1_920,
            remoteActiveRMS: Float = 0.008,
            correlationThreshold: Float = 0.55,
            maxBleedEnergyRatio: Float = 3.0,
            doubleTalkResidualRatio: Float = 0.35,
            doubleTalkResidualFloor: Float = 0.035,
            bleedAttenuation: Float = 0.01,
            nlmsFilterLength: Int = 512,
            nlmsStepSize: Float = 0.45,
            nlmsRegularization: Float = 1e-4,
            envelopeCorrelationThreshold: Float = 0.78,
            hangoverFrames: Int = 7,
            enableNLMS: Bool = true
        ) {
            self.sampleRate = max(1, sampleRate)
            self.frameSize = max(16, frameSize)
            self.maxLagSamples = max(0, maxLagSamples)
            self.remoteActiveRMS = max(0.0001, remoteActiveRMS)
            self.correlationThreshold = min(0.99, max(0.1, correlationThreshold))
            self.maxBleedEnergyRatio = max(0.1, maxBleedEnergyRatio)
            self.doubleTalkResidualRatio = min(1.0, max(0.05, doubleTalkResidualRatio))
            self.doubleTalkResidualFloor = max(0.001, doubleTalkResidualFloor)
            self.bleedAttenuation = min(1.0, max(0.0, bleedAttenuation))
            self.nlmsFilterLength = max(32, nlmsFilterLength)
            self.nlmsStepSize = min(1.0, max(0.01, nlmsStepSize))
            self.nlmsRegularization = max(1e-7, nlmsRegularization)
            self.envelopeCorrelationThreshold = min(0.99, max(0.2, envelopeCorrelationThreshold))
            self.hangoverFrames = max(0, hangoverFrames)
            self.enableNLMS = enableNLMS
        }

        public static let `default` = Config()
    }

    public struct FrameAnalysis: Sendable, Equatable {
        public let isBleed: Bool
        public let correlation: Float
        public let bestLagSamples: Int
        public let micRMS: Float
        public let remoteRMS: Float
        public let micToRemoteRatio: Float
        public let residualRMS: Float
        public let gain: Float
        public let envelopeCorrelation: Float
        public let nlmsERLE: Float
        public let estimatedCouplingGain: Float

        public init(
            isBleed: Bool,
            correlation: Float,
            bestLagSamples: Int,
            micRMS: Float,
            remoteRMS: Float,
            micToRemoteRatio: Float,
            residualRMS: Float,
            gain: Float,
            envelopeCorrelation: Float = 0,
            nlmsERLE: Float = 0,
            estimatedCouplingGain: Float = 0
        ) {
            self.isBleed = isBleed
            self.correlation = correlation
            self.bestLagSamples = bestLagSamples
            self.micRMS = micRMS
            self.remoteRMS = remoteRMS
            self.micToRemoteRatio = micToRemoteRatio
            self.residualRMS = residualRMS
            self.gain = gain
            self.envelopeCorrelation = envelopeCorrelation
            self.nlmsERLE = nlmsERLE
            self.estimatedCouplingGain = estimatedCouplingGain
        }

        public static func passthrough(
            micRMS: Float = 0,
            remoteRMS: Float = 0,
            estimatedCouplingGain: Float = 0
        ) -> FrameAnalysis {
            FrameAnalysis(
                isBleed: false,
                correlation: 0,
                bestLagSamples: 0,
                micRMS: micRMS,
                remoteRMS: remoteRMS,
                micToRemoteRatio: remoteRMS > 0 ? micRMS / remoteRMS : 0,
                residualRMS: micRMS,
                gain: 1.0,
                envelopeCorrelation: 0,
                nlmsERLE: 0,
                estimatedCouplingGain: estimatedCouplingGain
            )
        }
    }

    private struct SubbandEnvelope: Sendable {
        let full: Float
        let low: Float
        let high: Float
    }

    private static let envelopeHistoryCapacity = 60 // 60 × 5 ms = 300 ms
    private static let minEnvelopeWindow = 48       // 240 ms multi-syllable window prevents coincidental headphone match
    private static let maxNLMSWeightEnergy: Float = 100.0

    public let config: Config
    public private(set) var lastAnalysis: FrameAnalysis = .passthrough()
    public private(set) var estimatedCouplingGain: Float = 0

    /// Remote sample lead required before each mic chunk for full lag search plus NLMS tap history.
    public var requiredRemoteLeadSamples: Int {
        config.maxLagSamples + (config.enableNLMS ? config.nlmsFilterLength : 0)
    }

    // Stateful NLMS adaptive filter (stored in reverse-lag order for contiguous `vDSP_dotpr`/`vDSP_vsma`).
    private var nlmsWeights: [Float]
    private var nlmsAnchorLag: Int?
    private var nlmsConverged = false
    private var nlmsGoodPriorFrames = 0
    private var nlmsLowERLEFrames = 0
    private var hasNonZeroWeights = false

    // Lag-consistency & coupling calibration state.
    private var previousBestLag: Int?
    private var consistentLagCount = 0
    private var envLagAnchor: Int?
    private var consistentEnvLagCount = 0
    private var couplingObservations = 0
    private var hangoverRemainingFrames = 0
    private var lastActiveRemoteRMS: Float = 0
    private var nlmsWeightNorm: Float = 0

    // Phase-invariant 5 ms subband envelope history.
    private var micEnvHistory: [SubbandEnvelope] = []
    private var remoteEnvHistory: [SubbandEnvelope] = []

    // Reusable per-frame scratch buffers to avoid ~3 MB/sec heap churn on the 50 Hz audio path.
    private var scratchMicCentered: [Float] = []
    private var scratchPrefixSum: [Double] = []
    private var scratchPrefixSq: [Double] = []
    private var scratchDots: [Float] = []

    public init(config: Config = .default) {
        self.config = config
        self.nlmsWeights = [Float](repeating: 0, count: config.nlmsFilterLength)
    }

    public mutating func reset() {
        lastAnalysis = .passthrough()
        estimatedCouplingGain = 0
        if hasNonZeroWeights {
            for i in nlmsWeights.indices { nlmsWeights[i] = 0 }
        }
        nlmsAnchorLag = nil
        nlmsConverged = false
        nlmsGoodPriorFrames = 0
        nlmsLowERLEFrames = 0
        hasNonZeroWeights = false
        previousBestLag = nil
        consistentLagCount = 0
        envLagAnchor = nil
        consistentEnvLagCount = 0
        couplingObservations = 0
        hangoverRemainingFrames = 0
        lastActiveRemoteRMS = 0
        nlmsWeightNorm = 0
        micEnvHistory.removeAll(keepingCapacity: true)
        remoteEnvHistory.removeAll(keepingCapacity: true)
    }

    /// Pure single-frame waveform correlation analysis against recent remote audio
    /// (whose tail aligns with `lag = 0` at the end of `mic`).
    public func analyzeFrame(mic: [Float], remoteHistory: [Float]) -> FrameAnalysis {
        var micCentered: [Float] = []
        var prefixSum: [Double] = []
        var prefixSq: [Double] = []
        var dots: [Float] = []
        return Self.analyzeFrameCore(
            mic: mic[...],
            remoteHistory: remoteHistory[...],
            config: config,
            estimatedCouplingGain: estimatedCouplingGain,
            micCentered: &micCentered,
            prefixSum: &prefixSum,
            prefixSq: &prefixSq,
            dots: &dots
        )
    }

    private mutating func analyzeFrameMutating(mic: ArraySlice<Float>, remoteHistory: ArraySlice<Float>) -> FrameAnalysis {
        Self.analyzeFrameCore(
            mic: mic,
            remoteHistory: remoteHistory,
            config: config,
            estimatedCouplingGain: estimatedCouplingGain,
            micCentered: &scratchMicCentered,
            prefixSum: &scratchPrefixSum,
            prefixSq: &scratchPrefixSq,
            dots: &scratchDots
        )
    }

    private static func analyzeFrameCore(
        mic: ArraySlice<Float>,
        remoteHistory: ArraySlice<Float>,
        config: Config,
        estimatedCouplingGain: Float,
        micCentered: inout [Float],
        prefixSum: inout [Double],
        prefixSq: inout [Double],
        dots: inout [Float]
    ) -> FrameAnalysis {
        let frameCount = mic.count
        guard frameCount > 0 else { return .passthrough(estimatedCouplingGain: estimatedCouplingGain) }

        let micStart = mic.startIndex
        var micEnergy: Double = 0
        var micSum: Double = 0
        for i in 0..<frameCount {
            let s = Double(mic[micStart + i])
            micSum += s
            micEnergy += s * s
        }
        let micRMS = Float(sqrt(micEnergy / Double(frameCount)))
        guard micEnergy > 1e-12, remoteHistory.count >= frameCount else {
            return .passthrough(micRMS: micRMS, estimatedCouplingGain: estimatedCouplingGain)
        }

        // Mean-center mic so any microphone DC offset cannot create spurious cross-correlation.
        let micMean = Float(micSum / Double(frameCount))
        if micCentered.count < frameCount {
            micCentered = [Float](repeating: 0, count: frameCount)
        }
        var micCenteredEnergy: Double = 0
        for i in 0..<frameCount {
            let c = mic[micStart + i] - micMean
            micCentered[i] = c
            micCenteredEnergy += Double(c) * Double(c)
        }
        guard micCenteredEnergy > 1e-12 else {
            return .passthrough(micRMS: micRMS, estimatedCouplingGain: estimatedCouplingGain)
        }

        let maxLag = min(config.maxLagSamples, remoteHistory.count - frameCount)
        let windowCount = maxLag + 1
        let startOffset = remoteHistory.count - frameCount - maxLag
        let sliceLength = windowCount + frameCount - 1

        // Prefix sums in Double avoid cancellation error for sliding-window remote energy and variance.
        if prefixSum.count < sliceLength + 1 {
            prefixSum = [Double](repeating: 0, count: sliceLength + 1)
            prefixSq = [Double](repeating: 0, count: sliceLength + 1)
        }
        prefixSum[0] = 0
        prefixSq[0] = 0
        let remoteBaseIdx = remoteHistory.startIndex + startOffset
        for i in 0..<sliceLength {
            let s = Double(remoteHistory[remoteBaseIdx + i])
            prefixSum[i + 1] = prefixSum[i] + s
            prefixSq[i + 1] = prefixSq[i] + s * s
        }

        if dots.count < windowCount {
            dots = [Float](repeating: 0, count: windowCount)
        }
        remoteHistory.withUnsafeBufferPointer { remotePtr in
            micCentered.withUnsafeBufferPointer { micPtr in
                dots.withUnsafeMutableBufferPointer { dotsPtr in
                    guard let remoteBase = remotePtr.baseAddress,
                          let micBase = micPtr.baseAddress,
                          let dotsBase = dotsPtr.baseAddress else { return }
                    // Because micCentered is zero-mean, dot(micCentered, r) == dot(micCentered, r - mean(r)).
                    vDSP_conv(
                        remoteBase.advanced(by: startOffset),
                        1,
                        micBase,
                        1,
                        dotsBase,
                        1,
                        vDSP_Length(windowCount),
                        vDSP_Length(frameCount)
                    )
                }
            }
        }

        let activeThreshold = Double(config.remoteActiveRMS)
        let invN = 1.0 / Double(frameCount)
        var bestCorr: Double = 0
        var bestLag = 0
        var bestRemoteRMS: Double = 0
        var peakRemoteRMS: Double = 0
        var foundActiveWindow = false

        for p in 0..<windowCount {
            let remSum = prefixSum[p + frameCount] - prefixSum[p]
            let remSq = max(0.0, prefixSq[p + frameCount] - prefixSq[p])
            let remRMS = sqrt(remSq * invN)
            guard remRMS >= activeThreshold else { continue }
            foundActiveWindow = true
            if remRMS > peakRemoteRMS { peakRemoteRMS = remRMS }
            let remVar = max(0.0, remSq - remSum * remSum * invN)
            guard remVar > 1e-12 else { continue }
            let denom = sqrt(micCenteredEnergy * remVar)
            guard denom > 0 else { continue }
            let corr = min(1.0, abs(Double(dots[p])) / denom)
            if corr > bestCorr {
                bestCorr = corr
                bestLag = maxLag - p
                bestRemoteRMS = remRMS
            }
        }

        guard foundActiveWindow else {
            return .passthrough(micRMS: micRMS, estimatedCouplingGain: estimatedCouplingGain)
        }

        let corrFloat = Float(bestCorr)
        // When raw waveform correlation is low (e.g. phase-distorted multi-tap room), bestLag may point at a
        // quiet reflection tap during a syllable onset; use peak active remote RMS when waveform lock is weak.
        let remoteRMSFloat = Float(corrFloat >= config.correlationThreshold ? bestRemoteRMS : max(bestRemoteRMS, peakRemoteRMS))
        let ratio = remoteRMSFloat > 0 ? micRMS / remoteRMSFloat : 0
        let residualRMS = micRMS * sqrt(max(0, 1 - corrFloat * corrFloat))
        let expectedBleed = max(remoteRMSFloat, estimatedCouplingGain * remoteRMSFloat)
        let doubleTalkLimit = max(config.doubleTalkResidualFloor, expectedBleed * config.doubleTalkResidualRatio)

        let isBleed =
            corrFloat >= config.correlationThreshold &&
            ratio <= config.maxBleedEnergyRatio &&
            residualRMS <= doubleTalkLimit

        return FrameAnalysis(
            isBleed: isBleed,
            correlation: corrFloat,
            bestLagSamples: bestLag,
            micRMS: micRMS,
            remoteRMS: remoteRMSFloat,
            micToRemoteRatio: ratio,
            residualRMS: residualRMS,
            gain: isBleed ? config.bleedAttenuation : 1.0,
            envelopeCorrelation: 0,
            nlmsERLE: 0,
            estimatedCouplingGain: estimatedCouplingGain
        )
    }

    /// Processes a single microphone frame (typically 20 ms / 320 samples at 16 kHz) through NLMS echo cancellation,
    /// phase-invariant envelope bleed detection, self-calibrating coupling gain, and reverberation hangover.
    public mutating func processMicFrame(mic: [Float], remoteHistory: [Float]) -> [Float] {
        var out: [Float] = []
        if processMicFrameSlice(mic: mic[...], remoteHistory: remoteHistory[...], appendTo: &out, directReturnIfUnmodified: true) {
            return mic
        }
        return out
    }

    /// Returns `true` when `mic` passed through unmodified (and `directReturnIfUnmodified == true` skipped copying to `output`).
    @discardableResult
    private mutating func processMicFrameSlice(
        mic: ArraySlice<Float>,
        remoteHistory: ArraySlice<Float>,
        appendTo output: inout [Float],
        directReturnIfUnmodified: Bool = false
    ) -> Bool {
        let frameCount = mic.count
        guard frameCount > 0 else {
            lastAnalysis = .passthrough(estimatedCouplingGain: estimatedCouplingGain)
            return true
        }

        let base = analyzeFrameMutating(mic: mic, remoteHistory: remoteHistory)
        let remoteActive = base.remoteRMS >= config.remoteActiveRMS

        // Update 5 ms subband envelope ring buffers when remoteHistory covers at least the current frame.
        var envCorr: Float = 0
        var envLagSamples = 0
        if remoteHistory.count >= frameCount {
            let tailStart = remoteHistory.endIndex - frameCount
            appendEnvelopes(mic: mic, remoteTail: remoteHistory[tailStart..<remoteHistory.endIndex])
            if remoteActive {
                (envCorr, envLagSamples) = computeEnvelopeCorrelation()
            }
        }

        // Handle inactive remote audio (plus decaying room-reverb hangover).
        guard remoteActive else {
            if hangoverRemainingFrames > 0 {
                hangoverRemainingFrames -= 1
                let reverbCeiling = max(
                    config.doubleTalkResidualFloor * 0.75,
                    estimatedCouplingGain * lastActiveRemoteRMS * 0.55
                )
                if base.micRMS <= reverbCeiling {
                    let hangoverAnalysis = FrameAnalysis(
                        isBleed: true,
                        correlation: 0,
                        bestLagSamples: nlmsAnchorLag ?? 0,
                        micRMS: base.micRMS,
                        remoteRMS: base.remoteRMS,
                        micToRemoteRatio: 0,
                        residualRMS: base.micRMS * config.bleedAttenuation,
                        gain: config.bleedAttenuation,
                        envelopeCorrelation: envCorr,
                        nlmsERLE: 0,
                        estimatedCouplingGain: estimatedCouplingGain
                    )
                    lastAnalysis = hangoverAnalysis
                    Self.appendScaled(mic, by: config.bleedAttenuation, to: &output)
                    return false
                } else {
                    // User jumped in immediately after remote stopped -> cancel hangover with zero lag.
                    hangoverRemainingFrames = 0
                }
            }
            lastAnalysis = base
            if !directReturnIfUnmodified { output.append(contentsOf: mic) }
            return true
        }

        lastActiveRemoteRMS = base.remoteRMS

        // If remote is loud while mic is near-silent (headphone use), gently decay any stale coupling estimate.
        if base.micRMS < config.remoteActiveRMS * 0.25 {
            if couplingObservations > 0 {
                estimatedCouplingGain *= 0.92
                if estimatedCouplingGain < 0.02 {
                    estimatedCouplingGain = 0
                    couplingObservations = 0
                }
            }
            hangoverRemainingFrames = 0
            lastAnalysis = FrameAnalysis(
                isBleed: false,
                correlation: base.correlation,
                bestLagSamples: base.bestLagSamples,
                micRMS: base.micRMS,
                remoteRMS: base.remoteRMS,
                micToRemoteRatio: base.micToRemoteRatio,
                residualRMS: base.micRMS,
                gain: 1.0,
                envelopeCorrelation: envCorr,
                nlmsERLE: 0,
                estimatedCouplingGain: estimatedCouplingGain
            )
            if !directReturnIfUnmodified { output.append(contentsOf: mic) }
            return true
        }

        // Track lag consistency across consecutive frames to anchor NLMS even under heavy phase distortion.
        if let prev = previousBestLag, abs(base.bestLagSamples - prev) <= 64 {
            consistentLagCount = min(consistentLagCount + 1, 16)
        } else {
            consistentLagCount = 0
        }
        previousBestLag = base.bestLagSamples

        if envCorr >= 0.65 {
            // Compare against the fixed run anchor (not previous frame) so diffuse reverb jitter (±10 ms)
            // stays locked while drifting independent headphone cadences cannot walk into a false lock.
            if let anchor = envLagAnchor, abs(envLagSamples - anchor) <= 160 {
                consistentEnvLagCount = min(consistentEnvLagCount + 1, 16)
            } else {
                envLagAnchor = envLagSamples
                consistentEnvLagCount = 1
            }
        } else {
            consistentEnvLagCount = 0
            envLagAnchor = nil
        }

        let hasCalibratedCoupling = couplingObservations >= 2 && estimatedCouplingGain > 0.02

        // Select or re-anchor NLMS delay window around the strongest acoustic path.
        if config.enableNLMS {
            updateNLMSAnchor(
                bestCorr: base.correlation,
                bestLag: base.bestLagSamples,
                envCorr: envCorr,
                envLagSamples: envLagSamples
            )
        }

        // Pass 1: A priori NLMS evaluation (frozen weights) for leak-free double-talk detection.
        let priorEval: (residual: [Float], rms: Float, erle: Float)?
        if config.enableNLMS, let anchor = nlmsAnchorLag,
           hasNonZeroWeights,
           remoteHistory.count >= frameCount + anchor + config.nlmsFilterLength {
            priorEval = evaluateNLMSPrior(mic: mic, remoteHistory: remoteHistory, anchorLag: anchor)
        } else {
            priorEval = nil
        }

        let priorResidualRMS = priorEval?.rms ?? base.micRMS
        let priorERLE = priorEval?.erle ?? 0

        // Double-talk detection: protect near-end user speech from both NLMS adaptation and bleed gating.
        let expectedBleedRMS = hasCalibratedCoupling ? estimatedCouplingGain * base.remoteRMS : 0
        let linearEchoExplained = nlmsConverged &&
            priorERLE >= 0.45 &&
            priorResidualRMS <= max(config.doubleTalkResidualFloor, expectedBleedRMS * 0.45)

        let isDoubleTalk: Bool
        if linearEchoExplained {
            // Frozen NLMS weights already cancelled the frame cleanly, proving no unpredicted near-end voice.
            isDoubleTalk = false
        } else if hasCalibratedCoupling {
            let energySurge = base.micRMS > max(expectedBleedRMS * 1.45, config.doubleTalkResidualFloor * 1.25)
            let residualSurge = nlmsConverged &&
                priorResidualRMS > max(config.doubleTalkResidualFloor, expectedBleedRMS * 0.45) &&
                base.micRMS > expectedBleedRMS * 1.08
            let waveformDoubleTalk = base.correlation >= config.correlationThreshold &&
                base.residualRMS > max(config.doubleTalkResidualFloor, max(base.remoteRMS, expectedBleedRMS) * config.doubleTalkResidualRatio)
            isDoubleTalk = energySurge || residualSurge || waveformDoubleTalk
        } else {
            let waveformDoubleTalk = base.correlation >= config.correlationThreshold &&
                base.residualRMS > max(config.doubleTalkResidualFloor, base.remoteRMS * config.doubleTalkResidualRatio)
            let ratioTooHigh = base.micToRemoteRatio > config.maxBleedEnergyRatio
            isDoubleTalk = waveformDoubleTalk || ratioTooHigh
        }

        // Pass 2: Causal NLMS adaptation (only when acoustic evidence exists and no double-talk is present).
        // Out-of-sample frozen `priorERLE` (never in-frame adapting `post.erle`) gates convergence and bleed
        // decisions so narrowband/harmonic headphone speech cannot overfit within a single frame.
        let acousticEvidence =
            base.correlation >= 0.22 ||
            (envCorr >= 0.72 && consistentEnvLagCount >= 3) ||
            priorERLE >= 0.15 ||
            hasCalibratedCoupling ||
            consistentLagCount >= 3

        if config.enableNLMS,
           let anchor = nlmsAnchorLag,
           !isDoubleTalk,
           base.micToRemoteRatio <= config.maxBleedEnergyRatio,
           acousticEvidence,
           remoteHistory.count >= frameCount + anchor + config.nlmsFilterLength {
            adaptNLMS(mic: mic, remoteHistory: remoteHistory, anchorLag: anchor)

            if priorERLE >= 0.35 {
                nlmsGoodPriorFrames = min(nlmsGoodPriorFrames + 1, 16)
                nlmsLowERLEFrames = 0
                if nlmsGoodPriorFrames >= 2 {
                    nlmsConverged = true
                }
            } else {
                if priorERLE < 0.25 {
                    nlmsGoodPriorFrames = 0
                }
                nlmsLowERLEFrames += 1
                if nlmsLowERLEFrames >= 12 {
                    // Gentle leakage prevents random drift if no real linear echo exists.
                    var leak: Float = 0.92
                    nlmsWeights.withUnsafeMutableBufferPointer { ptr in
                        guard let basePtr = ptr.baseAddress else { return }
                        vDSP_vsmul(basePtr, 1, &leak, basePtr, 1, vDSP_Length(ptr.count))
                    }
                    if nlmsLowERLEFrames >= 24 {
                        nlmsConverged = false
                    }
                }
            }
        }

        // Evaluate the three complementary bleed criteria (waveform, out-of-sample NLMS, phase-invariant envelope).
        let bleedReferenceRMS = max(base.remoteRMS, expectedBleedRMS)
        let doubleTalkLimit = max(config.doubleTalkResidualFloor, bleedReferenceRMS * config.doubleTalkResidualRatio)

        let waveformBleed =
            base.correlation >= config.correlationThreshold &&
            base.micToRemoteRatio <= config.maxBleedEnergyRatio &&
            base.residualRMS <= doubleTalkLimit

        let nlmsBleed =
            nlmsConverged &&
            priorERLE >= 0.40 &&
            base.micToRemoteRatio <= config.maxBleedEnergyRatio &&
            priorResidualRMS <= max(doubleTalkLimit, base.micRMS * 0.78)

        let envelopeBleed =
            envCorr >= config.envelopeCorrelationThreshold &&
            consistentEnvLagCount >= 5 &&
            (base.correlation >= 0.35 || (nlmsConverged && priorERLE >= 0.15) || (envCorr >= 0.88 && consistentEnvLagCount >= 6)) &&
            base.micToRemoteRatio <= config.maxBleedEnergyRatio &&
            (!hasCalibratedCoupling || base.micRMS <= expectedBleedRMS * 1.45)

        let isBleed = !isDoubleTalk && (waveformBleed || nlmsBleed || envelopeBleed)

        // Update self-calibrating acoustic coupling gain G_bleed on confirmed remote-only bleed frames.
        if isBleed {
            let observedGain = (nlmsConverged && nlmsWeightNorm > 0.02)
                ? max(base.micToRemoteRatio, nlmsWeightNorm)
                : base.micToRemoteRatio
            let clampedRatio = min(config.maxBleedEnergyRatio, max(0.01, observedGain))
            if couplingObservations == 0 {
                estimatedCouplingGain = clampedRatio
            } else {
                estimatedCouplingGain = 0.85 * estimatedCouplingGain + 0.15 * clampedRatio
            }
            couplingObservations += 1
            hangoverRemainingFrames = config.hangoverFrames
        } else if isDoubleTalk {
            hangoverRemainingFrames = 0
        }

        let reportedResidualRMS = min(base.residualRMS, priorResidualRMS)
        let finalAnalysis = FrameAnalysis(
            isBleed: isBleed,
            correlation: base.correlation,
            bestLagSamples: base.bestLagSamples,
            micRMS: base.micRMS,
            remoteRMS: base.remoteRMS,
            micToRemoteRatio: base.micToRemoteRatio,
            residualRMS: reportedResidualRMS,
            gain: isBleed ? config.bleedAttenuation : 1.0,
            envelopeCorrelation: envCorr,
            nlmsERLE: priorERLE,
            estimatedCouplingGain: estimatedCouplingGain
        )
        lastAnalysis = finalAnalysis

        if isBleed {
            guard config.bleedAttenuation < 0.999 else {
                if !directReturnIfUnmodified { output.append(contentsOf: mic) }
                return true
            }
            // Prefer attenuating the out-of-sample NLMS residual when frozen weights reduced echo energy.
            if let prior = priorEval, priorERLE >= 0.35, prior.rms < base.micRMS {
                Self.appendScaled(prior.residual[...], by: config.bleedAttenuation, to: &output)
            } else {
                Self.appendScaled(mic, by: config.bleedAttenuation, to: &output)
            }
            return false
        }

        // During double-talk after NLMS has cleanly converged, subtract the learned echo while keeping local voice.
        if isDoubleTalk,
           nlmsConverged,
           let cleanPrior = priorEval,
           cleanPrior.rms < base.micRMS * 0.98,
           cleanPrior.rms >= base.micRMS * 0.25 {
            output.append(contentsOf: cleanPrior.residual)
            return false
        }

        // Uncorrelated headphone audio or non-bleed speech passes bit-for-bit untouched.
        if !directReturnIfUnmodified { output.append(contentsOf: mic) }
        return true
    }

    /// Processes an arbitrary-length microphone chunk by slicing into `config.frameSize` (20 ms) frames aligned
    /// against the trailing end of `remoteHistory`. Tiny trailing stubs (`< frameSize / 2`) reuse `lastAnalysis.gain`
    /// rather than running short-window correlation or advancing stateful counters.
    public mutating func processMicSamples(_ mic: [Float], remoteHistory: [Float]) -> [Float] {
        guard !mic.isEmpty else { return [] }
        let step = config.frameSize
        let minAnalyzableSamples = max(16, step / 2)

        if mic.count < minAnalyzableSamples {
            return lastAnalysis.gain < 0.999 ? Self.scaled(mic, by: lastAnalysis.gain) : mic
        }
        if mic.count <= step {
            return processMicFrame(mic: mic, remoteHistory: remoteHistory)
        }

        var output = [Float]()
        output.reserveCapacity(mic.count)
        let totalMic = mic.count
        let leadSamples = requiredRemoteLeadSamples
        var offset = 0
        while offset < totalMic {
            let end = min(offset + step, totalMic)
            let frameSlice = mic[offset..<end]
            if frameSlice.count < minAnalyzableSamples {
                if lastAnalysis.gain < 0.999 {
                    Self.appendScaled(frameSlice, by: lastAnalysis.gain, to: &output)
                } else {
                    output.append(contentsOf: frameSlice)
                }
            } else {
                let trailingMic = totalMic - end
                let remoteEnd = remoteHistory.count - trailingMic
                if remoteEnd >= frameSlice.count {
                    let historyStart = max(0, remoteEnd - frameSlice.count - leadSamples)
                    processMicFrameSlice(
                        mic: frameSlice,
                        remoteHistory: remoteHistory[historyStart..<remoteEnd],
                        appendTo: &output
                    )
                } else {
                    output.append(contentsOf: frameSlice)
                }
            }
            offset = end
        }
        return output
    }

    // MARK: - Layer 1 Internals (NLMS & Phase-Invariant Envelope Coherence)

    private mutating func updateNLMSAnchor(
        bestCorr: Float,
        bestLag: Int,
        envCorr: Float,
        envLagSamples: Int
    ) {
        let preMargin = min(48, config.nlmsFilterLength / 8)
        let proposedAnchor: Int?
        if bestCorr >= 0.25 {
            proposedAnchor = max(0, bestLag - preMargin)
        } else if envCorr >= 0.50 {
            proposedAnchor = max(0, envLagSamples - preMargin)
        } else if consistentLagCount >= 2 {
            proposedAnchor = max(0, bestLag - preMargin)
        } else {
            proposedAnchor = nil
        }

        guard let target = proposedAnchor else { return }

        if let current = nlmsAnchorLag {
            let safeHigh = current + config.nlmsFilterLength - max(96, config.nlmsFilterLength / 4)
            let outsideWindow = bestLag < current || bestLag > safeHigh
            if outsideWindow, nlmsLowERLEFrames >= 8, (bestCorr >= 0.35 || envCorr >= 0.65) {
                nlmsAnchorLag = target
                for i in nlmsWeights.indices { nlmsWeights[i] = 0 }
                hasNonZeroWeights = false
                nlmsConverged = false
                nlmsGoodPriorFrames = 0
                nlmsLowERLEFrames = 0
                nlmsWeightNorm = 0
            }
        } else {
            nlmsAnchorLag = target
        }
    }

    private func evaluateNLMSPrior(
        mic: ArraySlice<Float>,
        remoteHistory: ArraySlice<Float>,
        anchorLag: Int
    ) -> (residual: [Float], rms: Float, erle: Float) {
        let frameCount = mic.count
        let filterLen = config.nlmsFilterLength
        let baseIdx = remoteHistory.count - frameCount - anchorLag - (filterLen - 1)
        guard baseIdx >= 0 else {
            let micArray = Array(mic)
            let rms = Float(sqrt(Self.energy(of: micArray) / Double(frameCount)))
            return (micArray, rms, 0)
        }

        var residual = [Float](repeating: 0, count: frameCount)
        var residualSqSum: Double = 0
        var micSqSum: Double = 0
        let micStart = mic.startIndex

        remoteHistory.withUnsafeBufferPointer { remotePtr in
            nlmsWeights.withUnsafeBufferPointer { weightPtr in
                guard let remoteBase = remotePtr.baseAddress, let weightBase = weightPtr.baseAddress else { return }
                let len = vDSP_Length(filterLen)
                for n in 0..<frameCount {
                    var predicted: Float = 0
                    vDSP_dotpr(remoteBase.advanced(by: baseIdx + n), 1, weightBase, 1, &predicted, len)
                    let m = mic[micStart + n]
                    let e = predicted.isFinite ? (m - predicted) : m
                    residual[n] = e
                    residualSqSum += Double(e) * Double(e)
                    micSqSum += Double(m) * Double(m)
                }
            }
        }

        let rms = Float(sqrt(residualSqSum / Double(frameCount)))
        let erle: Float = micSqSum > 1e-12 ? Float(max(-1.0, min(1.0, 1.0 - residualSqSum / micSqSum))) : 0
        return (residual, rms, erle)
    }

    private mutating func adaptNLMS(
        mic: ArraySlice<Float>,
        remoteHistory: ArraySlice<Float>,
        anchorLag: Int
    ) {
        let frameCount = mic.count
        let filterLen = config.nlmsFilterLength
        let baseIdx = remoteHistory.count - frameCount - anchorLag - (filterLen - 1)
        guard baseIdx >= 0 else { return }

        let mu = config.nlmsStepSize
        let eps = config.nlmsRegularization
        let micStart = mic.startIndex
        var diverged = false

        remoteHistory.withUnsafeBufferPointer { remotePtr in
            nlmsWeights.withUnsafeMutableBufferPointer { weightPtr in
                guard let remoteBase = remotePtr.baseAddress, let weightBase = weightPtr.baseAddress else { return }
                let len = vDSP_Length(filterLen)
                var refEnergy: Float = 0
                vDSP_svesq(remoteBase.advanced(by: baseIdx), 1, &refEnergy, len)

                for n in 0..<frameCount {
                    let refStart = remoteBase.advanced(by: baseIdx + n)
                    if n > 0 {
                        let entering = remoteBase[baseIdx + n + filterLen - 1]
                        let leaving = remoteBase[baseIdx + n - 1]
                        refEnergy = max(0, refEnergy + entering * entering - leaving * leaving)
                    }

                    var predicted: Float = 0
                    vDSP_dotpr(refStart, 1, weightBase, 1, &predicted, len)
                    let m = mic[micStart + n]
                    let e = m - predicted
                    if !e.isFinite {
                        diverged = true
                        break
                    }

                    if refEnergy > 1e-7 {
                        var step = mu * e / (refEnergy + eps)
                        if step.isFinite {
                            vDSP_vsma(refStart, 1, &step, weightBase, 1, weightBase, 1, len)
                        }
                    }
                }
            }
        }

        var weightEnergy: Float = 0
        vDSP_svesq(nlmsWeights, 1, &weightEnergy, vDSP_Length(filterLen))
        if diverged || !weightEnergy.isFinite || weightEnergy > Self.maxNLMSWeightEnergy {
            for i in nlmsWeights.indices { nlmsWeights[i] = 0 }
            hasNonZeroWeights = false
            nlmsConverged = false
            nlmsGoodPriorFrames = 0
            nlmsWeightNorm = 0
            return
        }

        hasNonZeroWeights = weightEnergy > 1e-12
        nlmsWeightNorm = sqrt(max(0, weightEnergy))
    }

    private mutating func appendEnvelopes(mic: ArraySlice<Float>, remoteTail: ArraySlice<Float>) {
        let subLen = max(16, config.sampleRate / 200) // 5 ms = 80 samples at 16 kHz
        let count = min(mic.count, remoteTail.count)
        guard count >= subLen else { return }

        let maxLagSubs = max(1, (config.maxLagSamples + subLen - 1) / subLen)
        let maxRemoteHistory = Self.envelopeHistoryCapacity + maxLagSubs

        var pos = 0
        let micBase = mic.startIndex
        let remoteBase = remoteTail.startIndex
        while pos + subLen <= count {
            micEnvHistory.append(Self.subbandEnvelope(mic[(micBase + pos)..<(micBase + pos + subLen)]))
            remoteEnvHistory.append(Self.subbandEnvelope(remoteTail[(remoteBase + pos)..<(remoteBase + pos + subLen)]))
            pos += subLen
        }

        if micEnvHistory.count > Self.envelopeHistoryCapacity {
            micEnvHistory.removeFirst(micEnvHistory.count - Self.envelopeHistoryCapacity)
        }
        if remoteEnvHistory.count > maxRemoteHistory {
            remoteEnvHistory.removeFirst(remoteEnvHistory.count - maxRemoteHistory)
        }
    }

    private struct BandStats {
        let mean: Double
        let variance: Double
        let valid: Bool
    }

    private static func computeMicBandStats(
        mic: [SubbandEnvelope],
        start: Int,
        count: Int
    ) -> (full: BandStats, low: BandStats, high: BandStats) {
        let invN = 1.0 / Double(count)
        var sumF = 0.0, sumL = 0.0, sumH = 0.0
        for i in 0..<count {
            let e = mic[start + i]
            sumF += Double(e.full)
            sumL += Double(e.low)
            sumH += Double(e.high)
        }
        let meanF = sumF * invN
        let meanL = sumL * invN
        let meanH = sumH * invN
        var varF = 0.0, varL = 0.0, varH = 0.0
        for i in 0..<count {
            let e = mic[start + i]
            let df = Double(e.full) - meanF
            let dl = Double(e.low) - meanL
            let dh = Double(e.high) - meanH
            varF += df * df
            varL += dl * dl
            varH += dh * dh
        }
        let validF = meanF > 1e-5 && sqrt(varF * invN) / meanF >= 0.04
        let validL = meanL > 1e-5 && sqrt(varL * invN) / meanL >= 0.04
        let validH = meanH > 1e-5 && sqrt(varH * invN) / meanH >= 0.04
        return (
            BandStats(mean: meanF, variance: varF, valid: validF),
            BandStats(mean: meanL, variance: varL, valid: validL),
            BandStats(mean: meanH, variance: varH, valid: validH)
        )
    }

    private func computeEnvelopeCorrelation() -> (corr: Float, lagSamples: Int) {
        let subLen = max(16, config.sampleRate / 200)
        let windowLen = min(micEnvHistory.count, Self.envelopeHistoryCapacity)
        guard windowLen >= Self.minEnvelopeWindow, remoteEnvHistory.count >= windowLen else {
            return (0, 0)
        }

        let maxLagSubs = min(
            max(0, (config.maxLagSamples + subLen - 1) / subLen),
            remoteEnvHistory.count - windowLen
        )
        let micStart = micEnvHistory.count - windowLen
        let remEnd = remoteEnvHistory.count

        // Precompute lag-invariant mic band means/variances once instead of repeating 25x per frame.
        let micStats = Self.computeMicBandStats(mic: micEnvHistory, start: micStart, count: windowLen)
        guard micStats.full.valid || micStats.low.valid || micStats.high.valid else {
            return (0, 0)
        }

        let invN = 1.0 / Double(windowLen)
        var bestCorr: Float = 0
        var bestLagSubs = 0

        for lag in 0...maxLagSubs {
            let remStart = remEnd - windowLen - lag
            var sumYF = 0.0, sumYL = 0.0, sumYH = 0.0
            for i in 0..<windowLen {
                let r = remoteEnvHistory[remStart + i]
                sumYF += Double(r.full)
                sumYL += Double(r.low)
                sumYH += Double(r.high)
            }
            let meanYF = sumYF * invN
            let meanYL = sumYL * invN
            let meanYH = sumYH * invN

            let evalF = micStats.full.valid && meanYF > 1e-5
            let evalL = micStats.low.valid && meanYL > 1e-5
            let evalH = micStats.high.valid && meanYH > 1e-5
            if !evalF && !evalL && !evalH { continue }

            var covF = 0.0, varYF = 0.0
            var covL = 0.0, varYL = 0.0
            var covH = 0.0, varYH = 0.0
            for i in 0..<windowLen {
                let m = micEnvHistory[micStart + i]
                let r = remoteEnvHistory[remStart + i]
                if evalF {
                    let dy = Double(r.full) - meanYF
                    covF += (Double(m.full) - micStats.full.mean) * dy
                    varYF += dy * dy
                }
                if evalL {
                    let dy = Double(r.low) - meanYL
                    covL += (Double(m.low) - micStats.low.mean) * dy
                    varYL += dy * dy
                }
                if evalH {
                    let dy = Double(r.high) - meanYH
                    covH += (Double(m.high) - micStats.high.mean) * dy
                    varYH += dy * dy
                }
            }

            let fullCorr = evalF ? Self.finishPearson(cov: covF, varX: micStats.full.variance, varY: varYF, meanY: meanYF, invN: invN) : 0
            let lowCorr = evalL ? Self.finishPearson(cov: covL, varX: micStats.low.variance, varY: varYL, meanY: meanYL, invN: invN) : 0
            let highCorr = evalH ? Self.finishPearson(cov: covH, varX: micStats.high.variance, varY: varYH, meanY: meanYH, invN: invN) : 0

            // Require agreement across full, low, and high bands at the same lag so independent headphone speakers
            // with coincidental broadband loudness never trip the phase-invariant bleed detector.
            let subbandMin = min(lowCorr, highCorr)
            let combined = (lowCorr > 0.55 && highCorr > 0.45)
                ? min(fullCorr, 0.5 * (fullCorr + 0.5 * (lowCorr + highCorr)))
                : min(fullCorr, subbandMin)
            if combined > bestCorr {
                bestCorr = combined
                bestLagSubs = lag
            }
        }

        return (bestCorr, bestLagSubs * subLen)
    }

    @inline(__always)
    private static func finishPearson(cov: Double, varX: Double, varY: Double, meanY: Double, invN: Double) -> Float {
        guard cov > 0 else { return 0 }
        let stdY = sqrt(varY * invN)
        guard stdY / meanY >= 0.04 else { return 0 }
        let denom = sqrt(varX * varY)
        guard denom > 1e-12 else { return 0 }
        return Float(min(1.0, max(0.0, cov / denom)))
    }

    private static func subbandEnvelope(_ slice: ArraySlice<Float>) -> SubbandEnvelope {
        let n = slice.count
        guard n > 0 else { return SubbandEnvelope(full: 0, low: 0, high: 0) }
        var fullSq: Double = 0
        var lowSq: Double = 0
        var highSq: Double = 0
        var prev: Float = slice[slice.startIndex]
        for s in slice {
            let low = 0.5 * (s + prev)
            let high = 0.5 * (s - prev)
            prev = s
            fullSq += Double(s) * Double(s)
            lowSq += Double(low) * Double(low)
            highSq += Double(high) * Double(high)
        }
        let invN = 1.0 / Double(n)
        return SubbandEnvelope(
            full: Float(sqrt(fullSq * invN)),
            low: Float(sqrt(lowSq * invN)),
            high: Float(sqrt(highSq * invN))
        )
    }

    private static func scaled(_ samples: [Float], by factor: Float) -> [Float] {
        var output = [Float](repeating: 0, count: samples.count)
        var gain = factor
        vDSP_vsmul(samples, 1, &gain, &output, 1, vDSP_Length(samples.count))
        return output
    }

    private static func appendScaled(_ slice: ArraySlice<Float>, by factor: Float, to output: inout [Float]) {
        guard !slice.isEmpty else { return }
        let startCount = output.count
        output.append(contentsOf: repeatElement(Float(0), count: slice.count))
        var gain = factor
        slice.withUnsafeBufferPointer { srcPtr in
            output.withUnsafeMutableBufferPointer { dstPtr in
                guard let srcBase = srcPtr.baseAddress, let dstBase = dstPtr.baseAddress else { return }
                vDSP_vsmul(srcBase, 1, &gain, dstBase.advanced(by: startCount), 1, vDSP_Length(slice.count))
            }
        }
    }

    // MARK: - Layer 2: Word-Level Transcript Span Echo Stripping

    private struct IndexedToken {
        let normalized: String
        let wordRange: Range<String.Index>
    }

    /// Common short conversational backchannels that should not be eaten by coincidental 1–2 word overlap.
    private static let shortBackchannelTokens: Set<String> = [
        "ok", "okay", "yeah", "yes", "yep", "yup", "no", "nope", "uh", "um", "uhhuh",
        "mmhmm", "hmm", "hm", "mhm", "right", "sure", "got", "it", "thanks", "thank",
        "you", "cool", "great", "nice", "good", "alright", "all", "bye", "hi", "hey", "hello",
    ]

    /// Meaningless grammatical/hesitation debris left over after >= 70% of a chunk is stripped as echo.
    private static let strayFragmentTokens: Set<String> = [
        "a", "an", "the", "and", "or", "but", "of", "to", "in", "on", "at", "by", "for",
        "with", "as", "is", "are", "was", "were", "be", "that", "this", "it", "uh", "um",
        "er", "ah", "eh", "hm", "hmm", "so", "if", "from", "into", "about", "than", "then",
    ]

    /// Equivalence groups for common English homophones and ASR phonetic slips.
    private static let homophoneGroups: [String: Int] = {
        let groups: [[String]] = [
            ["their", "there", "theyre"],
            ["your", "youre"],
            ["to", "too", "two"],
            ["then", "than"],
            ["here", "hear"],
            ["weather", "whether"],
            ["right", "write"],
            ["know", "no"],
            ["for", "four"],
            ["by", "buy"],
            ["see", "sea"],
            ["week", "weak"],
            ["meet", "meat"],
            ["new", "knew"],
            ["our", "hour"],
            ["one", "won"],
            ["sent", "cent"],
            ["wait", "weight"],
            ["break", "brake"],
            ["peace", "piece"],
            ["role", "roll"],
            ["site", "sight"],
            ["mail", "male"],
            ["cell", "sell"],
            ["read", "red"],
            ["led", "lead"],
            ["passed", "past"],
            ["affect", "effect"],
            ["accept", "except"],
            ["aloud", "allowed"],
            ["coarse", "course"],
            ["fair", "fare"],
            ["great", "grate"],
            ["hole", "whole"],
            ["made", "maid"],
            ["main", "mane"],
            ["pair", "pear"],
            ["plain", "plane"],
            ["principal", "principle"],
            ["rain", "reign"],
            ["road", "rode"],
            ["scene", "seen"],
            ["some", "sum"],
            ["steal", "steel"],
            ["wear", "where"],
            ["wood", "would"],
            ["ok", "okay"],
            ["yeah", "yes", "yep"],
            ["gonna", "going"],
            ["wanna", "want"],
            ["cant", "cannot"],
        ]
        var map: [String: Int] = [:]
        for (idx, group) in groups.enumerated() {
            for word in group { map[word] = idx }
        }
        return map
    }()

    /// Strips echoed remote word spans from a transcribed microphone utterance while preserving any genuinely spoken
    /// local words (with their original casing and punctuation).
    ///
    /// Unlike `isEchoedUtterance`, this does NOT require `remoteRMS > micRMS` for multi-word (`>= 3`) spans, and
    /// stitches ALL temporally overlapping remote utterances chronologically so chunk-boundary mismatches cannot
    /// defeat echo removal.
    public static func stripEchoedSpans(
        micText: String,
        micStart: TimeInterval,
        micEnd: TimeInterval,
        micRMS: Float,
        remoteUtterances: [EchoCandidate],
        timeToleranceSeconds: TimeInterval = 3.5
    ) -> EchoStripResult {
        let trimmedMic = micText.trimmingCharacters(in: .whitespacesAndNewlines)
        let micTokens = indexedTokens(of: trimmedMic)
        guard !micTokens.isEmpty else {
            return EchoStripResult(
                text: trimmedMic,
                wasModified: false,
                droppedEntirely: false,
                matchedTokenCount: 0,
                totalTokenCount: 0
            )
        }

        let lo = min(micStart, micEnd)
        let hi = max(micStart, micEnd)

        let overlapping: [(candidate: EchoCandidate, tokens: [String])] = remoteUtterances
            .compactMap { candidate -> (EchoCandidate, [String])? in
                let candLo = min(candidate.startSeconds, candidate.endSeconds)
                let candHi = max(candidate.startSeconds, candidate.endSeconds)
                guard lo <= candHi + timeToleranceSeconds, hi >= candLo - timeToleranceSeconds else {
                    return nil
                }
                let tokens = normalizedTokens(candidate.text)
                guard !tokens.isEmpty else { return nil }
                return (candidate, tokens)
            }
            .sorted { lhs, rhs in
                let lStart = min(lhs.candidate.startSeconds, lhs.candidate.endSeconds)
                let rStart = min(rhs.candidate.startSeconds, rhs.candidate.endSeconds)
                if lStart != rStart { return lStart < rStart }
                return max(lhs.candidate.startSeconds, lhs.candidate.endSeconds)
                    < max(rhs.candidate.startSeconds, rhs.candidate.endSeconds)
            }

        guard !overlapping.isEmpty else {
            return EchoStripResult(
                text: trimmedMic,
                wasModified: false,
                droppedEntirely: false,
                matchedTokenCount: 0,
                totalTokenCount: micTokens.count
            )
        }

        // Special conservative handling for very short (1–2 word) utterances to avoid eating user backchannels.
        if micTokens.count <= 2 {
            let tightTolerance: TimeInterval = 1.5
            let micWords = micTokens.map(\.normalized)
            for (candidate, remWords) in overlapping {
                let candLo = min(candidate.startSeconds, candidate.endSeconds)
                let candHi = max(candidate.startSeconds, candidate.endSeconds)
                guard lo <= candHi + tightTolerance, hi >= candLo - tightTolerance else { continue }
                guard candidate.rms > micRMS * 1.0 else { continue }
                guard containsContiguousMatch(needle: micWords, haystack: remWords) else { continue }

                if micWords.count == 2 {
                    let hasNonFiller = micWords.contains { !shortBackchannelTokens.contains($0) }
                    let highSimilarityShortRemote = remWords.count <= 4 && candidate.rms > micRMS * 1.25
                    if hasNonFiller || highSimilarityShortRemote {
                        return EchoStripResult(
                            text: "",
                            wasModified: true,
                            droppedEntirely: true,
                            matchedTokenCount: micWords.count,
                            totalTokenCount: micWords.count
                        )
                    }
                } else {
                    let word = micWords[0]
                    let isDistinctive = !shortBackchannelTokens.contains(word) && candidate.rms > micRMS * 1.5
                    let exactSingleWordEcho = remWords.count == 1 && candidate.rms > micRMS * 1.8
                    if isDistinctive || exactSingleWordEcho {
                        return EchoStripResult(
                            text: "",
                            wasModified: true,
                            droppedEntirely: true,
                            matchedTokenCount: 1,
                            totalTokenCount: 1
                        )
                    }
                }
            }
            return EchoStripResult(
                text: trimmedMic,
                wasModified: false,
                droppedEntirely: false,
                matchedTokenCount: 0,
                totalTokenCount: micTokens.count
            )
        }

        // Stitch all temporally overlapping remote utterances into one chronological token stream.
        let remWords = overlapping.flatMap(\.tokens)
        guard !remWords.isEmpty else {
            return EchoStripResult(
                text: trimmedMic,
                wasModified: false,
                droppedEntirely: false,
                matchedTokenCount: 0,
                totalTokenCount: micTokens.count
            )
        }

        var dropMask = [Bool](repeating: false, count: micTokens.count)
        let micWords = micTokens.map(\.normalized)
        var totalMatched = 0

        // Iteratively extract the strongest echoed local alignment until no qualifying span remains.
        while let span = bestEchoSpan(micWords: micWords, remWords: remWords, maskedMic: dropMask) {
            for i in span.micStart...span.micEnd {
                dropMask[i] = true
            }
            totalMatched += span.matchedCount
        }

        let droppedCount = dropMask.filter { $0 }.count
        guard droppedCount > 0 else {
            return EchoStripResult(
                text: trimmedMic,
                wasModified: false,
                droppedEntirely: false,
                matchedTokenCount: 0,
                totalTokenCount: micTokens.count
            )
        }

        let keptIndices = micTokens.indices.filter { !dropMask[$0] }
        if keptIndices.isEmpty {
            return EchoStripResult(
                text: "",
                wasModified: true,
                droppedEntirely: true,
                matchedTokenCount: totalMatched,
                totalTokenCount: micTokens.count
            )
        }

        // If >= 70% of tokens were echoed and only a single stray article/preposition/hesitation remains, drop all.
        let echoedFraction = Double(droppedCount) / Double(micTokens.count)
        if echoedFraction >= 0.70, keptIndices.count == 1 {
            let leftover = micTokens[keptIndices[0]].normalized
            if leftover.count <= 1 || strayFragmentTokens.contains(leftover) {
                return EchoStripResult(
                    text: "",
                    wasModified: true,
                    droppedEntirely: true,
                    matchedTokenCount: totalMatched,
                    totalTokenCount: micTokens.count
                )
            }
        }

        let reconstructed = reconstructText(from: trimmedMic, tokens: micTokens, dropMask: dropMask)
        if reconstructed.isEmpty {
            return EchoStripResult(
                text: "",
                wasModified: true,
                droppedEntirely: true,
                matchedTokenCount: totalMatched,
                totalTokenCount: micTokens.count
            )
        }

        return EchoStripResult(
            text: reconstructed,
            wasModified: true,
            droppedEntirely: false,
            matchedTokenCount: totalMatched,
            totalTokenCount: micTokens.count
        )
    }

    private struct AlignedSpan {
        let micStart: Int
        let micEnd: Int
        let matchedCount: Int
    }

    /// Finds the highest-scoring qualifying echoed span using local sequence alignment (Smith-Waterman),
    /// tolerating 1-word ASR substitutions/insertions/deletions inside >= 4-word matches and exact/fuzzy
    /// contiguous matches of >= 3 words.
    private static func bestEchoSpan(
        micWords: [String],
        remWords: [String],
        maskedMic: [Bool]
    ) -> AlignedSpan? {
        let m = micWords.count
        let r = remWords.count
        guard m >= 3, r >= 3 else { return nil }

        let cols = r + 1
        var dp = [Int](repeating: 0, count: (m + 1) * cols)
        // Direction codes: 0 = stop, 1 = diag, 2 = up (mic gap), 3 = left (rem gap)
        var dir = [UInt8](repeating: 0, count: (m + 1) * cols)

        let matchScore = 3
        let mismatchPenalty = 2
        let gapPenalty = 2

        var bestScore = 0
        var bestI = 0
        var bestJ = 0

        for i in 1...m {
            if maskedMic[i - 1] { continue }
            let micWord = micWords[i - 1]
            let row = i * cols
            let prevRow = (i - 1) * cols

            for j in 1...r {
                let isMatch = tokensMatch(micWord, remWords[j - 1])
                let diag = dp[prevRow + j - 1] + (isMatch ? matchScore : -mismatchPenalty)
                let up = dp[prevRow + j] - gapPenalty
                let left = dp[row + j - 1] - gapPenalty

                var score = 0
                var d: UInt8 = 0
                if diag > score {
                    score = diag
                    d = 1
                }
                if up > score {
                    score = up
                    d = 2
                }
                if left > score {
                    score = left
                    d = 3
                }
                dp[row + j] = score
                dir[row + j] = d
                if score > bestScore {
                    bestScore = score
                    bestI = i
                    bestJ = j
                }
            }
        }

        // Minimum score for 3 consecutive matches is 9 (or 4 matched + 1 gap = 10).
        guard bestScore >= 9 else { return nil }

        // Traceback alignment operations from (bestI, bestJ).
        struct Step {
            let micIdx: Int?
            let remIdx: Int?
            let isMatch: Bool
        }
        var steps: [Step] = []
        var ci = bestI
        var cj = bestJ
        while ci > 0 && cj > 0 {
            let d = dir[ci * cols + cj]
            if d == 0 { break }
            if d == 1 {
                let matched = !maskedMic[ci - 1] && tokensMatch(micWords[ci - 1], remWords[cj - 1])
                steps.append(Step(micIdx: ci - 1, remIdx: cj - 1, isMatch: matched))
                ci -= 1
                cj -= 1
            } else if d == 2 {
                steps.append(Step(micIdx: ci - 1, remIdx: nil, isMatch: false))
                ci -= 1
            } else {
                steps.append(Step(micIdx: nil, remIdx: cj - 1, isMatch: false))
                cj -= 1
            }
        }
        steps.reverse()

        // Trim any non-matching edges so the span strictly begins and ends on matched tokens.
        while let first = steps.first, !first.isMatch { steps.removeFirst() }
        while let last = steps.last, !last.isMatch { steps.removeLast() }
        guard !steps.isEmpty else { return nil }

        var matchedCount = 0
        var consecutiveGaps = 0
        var maxConsecutiveGaps = 0
        var micFirst = Int.max
        var micLast = -1
        var remFirst = Int.max
        var remLast = -1

        for step in steps {
            if let mi = step.micIdx {
                if maskedMic[mi] { return nil }
                micFirst = min(micFirst, mi)
                micLast = max(micLast, mi)
            }
            if let ri = step.remIdx {
                remFirst = min(remFirst, ri)
                remLast = max(remLast, ri)
            }
            if step.isMatch {
                matchedCount += 1
                consecutiveGaps = 0
            } else {
                consecutiveGaps += 1
                maxConsecutiveGaps = max(maxConsecutiveGaps, consecutiveGaps)
            }
        }

        guard micFirst <= micLast, remFirst <= remLast else { return nil }
        let micSpanLen = micLast - micFirst + 1
        let remSpanLen = remLast - remFirst + 1
        let isPureContiguous = (matchedCount == micSpanLen) && (matchedCount == remSpanLen)

        if isPureContiguous && matchedCount >= 3 {
            return AlignedSpan(micStart: micFirst, micEnd: micLast, matchedCount: matchedCount)
        }

        if matchedCount >= 4,
           maxConsecutiveGaps <= 1,
           Double(matchedCount) / Double(max(micSpanLen, remSpanLen)) >= 0.72 {
            return AlignedSpan(micStart: micFirst, micEnd: micLast, matchedCount: matchedCount)
        }

        // If a noisy longer traceback failed validation, check if a strict >=3 contiguous sub-run exists inside it.
        var runStart: Int?
        var runCount = 0
        var bestRun: AlignedSpan?
        for step in steps {
            if step.isMatch, let mi = step.micIdx {
                if runStart == nil { runStart = mi }
                runCount += 1
                if runCount >= 3, runCount > (bestRun?.matchedCount ?? 0), let rs = runStart {
                    bestRun = AlignedSpan(micStart: rs, micEnd: mi, matchedCount: runCount)
                }
            } else {
                runStart = nil
                runCount = 0
            }
        }
        return bestRun
    }

    private static func containsContiguousMatch(needle: [String], haystack: [String]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        let limit = haystack.count - needle.count
        for start in 0...limit {
            var allMatch = true
            for offset in 0..<needle.count {
                if !tokensMatch(needle[offset], haystack[start + offset]) {
                    allMatch = false
                    break
                }
            }
            if allMatch { return true }
        }
        return false
    }

    private static func tokensMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if let ga = homophoneGroups[a], let gb = homophoneGroups[b], ga == gb {
            return true
        }
        // Plural / tense suffix match for words >= 3 chars (e.g. "api"/"apis", "ship"/"ships").
        let minLen = min(a.count, b.count)
        let maxLen = max(a.count, b.count)
        if minLen >= 3, maxLen - minLen <= 2 {
            let shorter = a.count <= b.count ? a : b
            let longer = a.count <= b.count ? b : a
            if longer.hasPrefix(shorter) {
                let suffix = longer.dropFirst(shorter.count)
                if suffix == "s" || suffix == "d" || suffix == "ed" || suffix == "es" {
                    return true
                }
            }
        }
        // Single-edit typo tolerance for words >= 5 chars (two edits for >= 8 chars).
        guard minLen >= 5 else { return false }
        let maxEdits = minLen >= 8 ? 2 : 1
        guard abs(a.count - b.count) <= maxEdits else { return false }
        return levenshteinDistance(a, b, maxDistance: maxEdits) <= maxEdits
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String, maxDistance: Int) -> Int {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let n = a.count
        let m = b.count
        if abs(n - m) > maxDistance { return maxDistance + 1 }

        var prev = Array(0...m)
        var curr = [Int](repeating: 0, count: m + 1)

        for i in 1...n {
            curr[0] = i
            var rowMin = i
            for j in 1...m {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                let val = min(prev[j] + 1, min(curr[j - 1] + 1, prev[j - 1] + cost))
                curr[j] = val
                rowMin = min(rowMin, val)
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prev, &curr)
        }
        return prev[m]
    }

    private static func indexedTokens(of text: String) -> [IndexedToken] {
        var result: [IndexedToken] = []
        var current = ""
        var tokenStart: String.Index?
        var tokenEnd: String.Index?

        var idx = text.startIndex
        while idx < text.endIndex {
            let nextIdx = text.index(after: idx)
            let ch = text[idx]
            let scalars = ch.unicodeScalars
            let isAlnum = scalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            let isApostrophe = (ch == "'" || ch == "\u{2019}")

            if isAlnum {
                if tokenStart == nil { tokenStart = idx }
                tokenEnd = nextIdx
                current.append(ch.lowercased())
            } else if isApostrophe, !current.isEmpty {
                tokenEnd = nextIdx
            } else if !current.isEmpty, let start = tokenStart, let end = tokenEnd {
                result.append(IndexedToken(normalized: current, wordRange: start..<end))
                current.removeAll(keepingCapacity: true)
                tokenStart = nil
                tokenEnd = nil
            }
            idx = nextIdx
        }

        if !current.isEmpty, let start = tokenStart, let end = tokenEnd {
            result.append(IndexedToken(normalized: current, wordRange: start..<end))
        }
        return result
    }

    /// Reconstructs user speech from all unmasked token runs, preserving original casing and attached punctuation
    /// while trimming dangling boundary punctuation left behind by stripped spans.
    private static func reconstructText(
        from original: String,
        tokens: [IndexedToken],
        dropMask: [Bool]
    ) -> String {
        let openingPunct: Set<Character> = ["\"", "\u{201C}", "'", "\u{2018}", "(", "["]
        let closingOrAttachedPunct: Set<Character> = [
            ".", "!", "?", "\u{2026}", ",", ";", ":", "\"", "\u{201D}", "'", "\u{2019}", ")", "]",
        ]
        let danglingTrailingPunct: Set<Character> = [",", ";", ":", "-", "\u{2013}", "\u{2014}"]
        let danglingLeadingPunct: Set<Character> = [",", ";", ":", ".", "-", "\u{2013}", "\u{2014}"]

        var segments: [String] = []
        var i = 0
        while i < tokens.count {
            guard !dropMask[i] else {
                i += 1
                continue
            }
            let runStart = i
            while i + 1 < tokens.count && !dropMask[i + 1] {
                i += 1
            }
            let runEnd = i

            // Expand start slightly backward for immediately attached opening quotes/parens.
            var sliceStart = tokens[runStart].wordRange.lowerBound
            let prevBound = runStart > 0 ? tokens[runStart - 1].wordRange.upperBound : original.startIndex
            while sliceStart > prevBound {
                let prev = original.index(before: sliceStart)
                if openingPunct.contains(original[prev]) {
                    sliceStart = prev
                } else {
                    break
                }
            }

            // Expand end forward for immediately attached trailing punctuation (before whitespace/next token).
            var sliceEnd = tokens[runEnd].wordRange.upperBound
            let nextBound = runEnd + 1 < tokens.count ? tokens[runEnd + 1].wordRange.lowerBound : original.endIndex
            while sliceEnd < nextBound {
                let ch = original[sliceEnd]
                if closingOrAttachedPunct.contains(ch) {
                    sliceEnd = original.index(after: sliceEnd)
                } else {
                    break
                }
            }

            let piece = String(original[sliceStart..<sliceEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                segments.append(piece)
            }
            i += 1
        }

        var joined = segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = joined.first, danglingLeadingPunct.contains(first) || first.isWhitespace {
            joined.removeFirst()
        }
        while let last = joined.last, danglingTrailingPunct.contains(last) || last.isWhitespace {
            joined.removeLast()
        }
        return joined
    }

    // MARK: - Legacy All-or-Nothing Helper (Backward Compatibility)

    /// Returns `true` when a transcribed microphone utterance is likely an acoustic echo of a remote utterance:
    /// temporal overlap within ±1.5 s, normalized token Jaccard overlap > 0.75, and remote RMS dominates mic RMS.
    public static func isEchoedUtterance(
        micText: String,
        micStart: TimeInterval,
        micEnd: TimeInterval,
        micRMS: Float,
        remoteUtterances: [EchoCandidate],
        timeToleranceSeconds: TimeInterval = 1.5,
        tokenOverlapThreshold: Double = 0.75,
        remoteDominanceRatio: Float = 1.0
    ) -> Bool {
        let micTokens = normalizedTokens(micText)
        guard !micTokens.isEmpty, !remoteUtterances.isEmpty else { return false }

        let lo = min(micStart, micEnd)
        let hi = max(micStart, micEnd)
        let micCounts = tokenFrequencies(micTokens)

        for candidate in remoteUtterances {
            guard candidate.rms > 0, candidate.rms > micRMS * remoteDominanceRatio else { continue }
            let candLo = min(candidate.startSeconds, candidate.endSeconds)
            let candHi = max(candidate.startSeconds, candidate.endSeconds)
            guard lo <= candHi + timeToleranceSeconds, hi >= candLo - timeToleranceSeconds else { continue }

            let remoteTokens = normalizedTokens(candidate.text)
            guard !remoteTokens.isEmpty else { continue }
            let similarity = tokenJaccard(micCounts, tokenFrequencies(remoteTokens))
            if similarity > tokenOverlapThreshold {
                return true
            }
        }
        return false
    }

    /// Lowercased alphanumeric word tokens for punctuation- and case-insensitive transcript comparison.
    public static func normalizedTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if (scalar == "'" || scalar == "\u{2019}"), !current.isEmpty {
                continue
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    /// Multiset Jaccard similarity in `[0, 1]` between normalized word tokens of two utterances.
    public static func tokenJaccard(_ lhs: String, _ rhs: String) -> Double {
        tokenJaccard(tokenFrequencies(normalizedTokens(lhs)), tokenFrequencies(normalizedTokens(rhs)))
    }

    private static func tokenFrequencies(_ tokens: [String]) -> [String: Int] {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(tokens.count)
        for token in tokens {
            counts[token, default: 0] += 1
        }
        return counts
    }

    private static func tokenJaccard(_ a: [String: Int], _ b: [String: Int]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var intersection = 0
        var union = 0
        for (token, countA) in a {
            let countB = b[token] ?? 0
            intersection += min(countA, countB)
            union += max(countA, countB)
        }
        for (token, countB) in b where a[token] == nil {
            union += countB
        }
        guard union > 0 else { return 0 }
        return Double(intersection) / Double(union)
    }

    private static func energy(of samples: [Float]) -> Double {
        var sumSq: Float = 0
        vDSP_svesq(samples, 1, &sumSq, vDSP_Length(samples.count))
        return Double(sumSq)
    }
}
