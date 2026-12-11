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

/// Deterministic acoustic bleed suppressor and transcript echo filter for laptop-speaker calls.
///
/// Searches 0–120 ms of recent remote system audio against each 20 ms (320-sample) microphone frame using
/// normalized cross-correlation, mic-to-remote energy ratio, and residual-energy double-talk detection.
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

        public init(
            sampleRate: Int = 16_000,
            frameSize: Int = 320,
            maxLagSamples: Int = 1_920,
            remoteActiveRMS: Float = 0.008,
            correlationThreshold: Float = 0.55,
            maxBleedEnergyRatio: Float = 0.95,
            doubleTalkResidualRatio: Float = 0.35,
            doubleTalkResidualFloor: Float = 0.035,
            bleedAttenuation: Float = 0.05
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

        public static func passthrough(micRMS: Float = 0, remoteRMS: Float = 0) -> FrameAnalysis {
            FrameAnalysis(
                isBleed: false,
                correlation: 0,
                bestLagSamples: 0,
                micRMS: micRMS,
                remoteRMS: remoteRMS,
                micToRemoteRatio: remoteRMS > 0 ? micRMS / remoteRMS : 0,
                residualRMS: micRMS,
                gain: 1.0
            )
        }
    }

    public let config: Config
    public private(set) var lastAnalysis: FrameAnalysis = .passthrough()

    public init(config: Config = .default) {
        self.config = config
    }

    public mutating func reset() {
        lastAnalysis = .passthrough()
    }

    /// Analyzes a microphone frame against recent remote audio (whose tail aligns with `lag = 0` at the end of `mic`).
    public func analyzeFrame(mic: [Float], remoteHistory: [Float]) -> FrameAnalysis {
        let frameCount = mic.count
        guard frameCount > 0 else { return .passthrough() }

        let micEnergy = Self.energy(of: mic)
        let micRMS = Float(sqrt(micEnergy / Double(frameCount)))
        guard micEnergy > 1e-12, remoteHistory.count >= frameCount else {
            return .passthrough(micRMS: micRMS)
        }

        // Mean-center mic so any microphone DC offset cannot create spurious cross-correlation.
        var micSum: Double = 0
        for s in mic { micSum += Double(s) }
        let micMean = Float(micSum / Double(frameCount))
        var micCentered = [Float](repeating: 0, count: frameCount)
        var micCenteredEnergy: Double = 0
        for i in 0..<frameCount {
            let c = mic[i] - micMean
            micCentered[i] = c
            micCenteredEnergy += Double(c) * Double(c)
        }
        guard micCenteredEnergy > 1e-12 else {
            return .passthrough(micRMS: micRMS)
        }

        let maxLag = min(config.maxLagSamples, remoteHistory.count - frameCount)
        let windowCount = maxLag + 1
        let startOffset = remoteHistory.count - frameCount - maxLag
        let sliceLength = windowCount + frameCount - 1

        // Prefix sums in Double avoid cancellation error for sliding-window remote energy and variance.
        var prefixSum = [Double](repeating: 0, count: sliceLength + 1)
        var prefixSq = [Double](repeating: 0, count: sliceLength + 1)
        for i in 0..<sliceLength {
            let s = Double(remoteHistory[startOffset + i])
            prefixSum[i + 1] = prefixSum[i] + s
            prefixSq[i + 1] = prefixSq[i] + s * s
        }

        var dots = [Float](repeating: 0, count: windowCount)
        remoteHistory.withUnsafeBufferPointer { remotePtr in
            micCentered.withUnsafeBufferPointer { micPtr in
                guard let remoteBase = remotePtr.baseAddress, let micBase = micPtr.baseAddress else { return }
                // Because micCentered is zero-mean, dot(micCentered, r) == dot(micCentered, r - mean(r)).
                vDSP_conv(
                    remoteBase.advanced(by: startOffset),
                    1,
                    micBase,
                    1,
                    &dots,
                    1,
                    vDSP_Length(windowCount),
                    vDSP_Length(frameCount)
                )
            }
        }

        let activeThreshold = Double(config.remoteActiveRMS)
        let invN = 1.0 / Double(frameCount)
        var bestCorr: Double = 0
        var bestLag = 0
        var bestRemoteRMS: Double = 0
        var foundActiveWindow = false

        for p in 0..<windowCount {
            let remSum = prefixSum[p + frameCount] - prefixSum[p]
            let remSq = max(0.0, prefixSq[p + frameCount] - prefixSq[p])
            let remRMS = sqrt(remSq * invN)
            guard remRMS >= activeThreshold else { continue }
            foundActiveWindow = true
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
            return .passthrough(micRMS: micRMS)
        }

        let corrFloat = Float(bestCorr)
        let remoteRMSFloat = Float(bestRemoteRMS)
        let ratio = remoteRMSFloat > 0 ? micRMS / remoteRMSFloat : 0
        let residualRMS = micRMS * sqrt(max(0, 1 - corrFloat * corrFloat))
        let doubleTalkLimit = max(config.doubleTalkResidualFloor, remoteRMSFloat * config.doubleTalkResidualRatio)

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
            gain: isBleed ? config.bleedAttenuation : 1.0
        )
    }

    /// Processes a single microphone frame (typically 20 ms / 320 samples at 16 kHz), attenuating acoustic bleed
    /// while passing clean headphone or double-talk frames untouched.
    public mutating func processMicFrame(mic: [Float], remoteHistory: [Float]) -> [Float] {
        let analysis = analyzeFrame(mic: mic, remoteHistory: remoteHistory)
        lastAnalysis = analysis
        guard analysis.isBleed, analysis.gain < 0.999 else { return mic }
        var output = [Float](repeating: 0, count: mic.count)
        var gain = analysis.gain
        vDSP_vsmul(mic, 1, &gain, &output, 1, vDSP_Length(mic.count))
        return output
    }

    /// Processes an arbitrary-length microphone chunk by slicing into `config.frameSize` (20 ms) frames aligned
    /// against the trailing end of `remoteHistory`.
    public mutating func processMicSamples(_ mic: [Float], remoteHistory: [Float]) -> [Float] {
        guard !mic.isEmpty else { return [] }
        let step = config.frameSize
        if mic.count <= step {
            return processMicFrame(mic: mic, remoteHistory: remoteHistory)
        }

        var output = [Float]()
        output.reserveCapacity(mic.count)
        let totalMic = mic.count
        var offset = 0
        while offset < totalMic {
            let end = min(offset + step, totalMic)
            let frame = Array(mic[offset..<end])
            let trailingMic = totalMic - end
            let remoteEnd = remoteHistory.count - trailingMic
            if remoteEnd >= frame.count {
                let historyStart = max(0, remoteEnd - frame.count - config.maxLagSamples)
                let historySlice = Array(remoteHistory[historyStart..<remoteEnd])
                output.append(contentsOf: processMicFrame(mic: frame, remoteHistory: historySlice))
            } else {
                output.append(contentsOf: frame)
            }
            offset = end
        }
        return output
    }

    // MARK: - Transcript-Level Echo Deduplication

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
