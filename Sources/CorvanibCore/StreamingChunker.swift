import Foundation

/// A self-contained 16 kHz mono audio segment emitted by `StreamingChunker` for background transcription.
public struct AudioChunk: Sendable, Equatable {
    public let index: Int
    public let samples: [Float]
    public let startSampleOffset: Int
    public let isFinal: Bool

    public init(index: Int, samples: [Float], startSampleOffset: Int, isFinal: Bool) {
        self.index = index
        self.samples = samples
        self.startSampleOffset = startSampleOffset
        self.isFinal = isFinal
    }
}

/// Pure-Swift adaptive RMS + zero-crossing energy VAD and pause-segmentation state machine.
/// Segments incoming 16 kHz mono audio into ASR-sized chunks at natural speech pauses and flushes
/// emitted buffers immediately so memory stays bounded during long dictations.
public struct StreamingChunker: Sendable {
    public struct Config: Sendable, Equatable {
        public let sampleRate: Int
        public let frameSamples: Int
        public let minChunkDuration: TimeInterval
        public let pauseDuration: TimeInterval
        public let softSplitStartDuration: TimeInterval
        public let softPauseDuration: TimeInterval
        public let maxChunkDuration: TimeInterval
        public let preSpeechPaddingDuration: TimeInterval
        public let trailingSilenceDuration: TimeInterval
        public let maxLeadingSilenceDuration: TimeInterval
        public let minimumFinalSamples: Int
        public let initialNoiseFloorRMS: Float
        public let minNoiseFloorRMS: Float
        public let maxNoiseFloorRMS: Float
        public let minSpeechRMS: Float
        public let speechThresholdMultiplier: Float
        public let silenceThresholdMultiplier: Float
        public let minSpeechZCR: Float
        public let maxSpeechZCR: Float

        public init(
            sampleRate: Int = 16_000,
            frameSamples: Int = 320,
            minChunkDuration: TimeInterval = 2.0,
            pauseDuration: TimeInterval = 0.65,
            softSplitStartDuration: TimeInterval = 18.0,
            softPauseDuration: TimeInterval = 0.30,
            maxChunkDuration: TimeInterval = 25.0,
            preSpeechPaddingDuration: TimeInterval = 0.25,
            trailingSilenceDuration: TimeInterval = 0.20,
            maxLeadingSilenceDuration: TimeInterval = 3.0,
            minimumFinalSamples: Int = 4_800,
            initialNoiseFloorRMS: Float = 0.006,
            minNoiseFloorRMS: Float = 0.0015,
            maxNoiseFloorRMS: Float = 0.05,
            minSpeechRMS: Float = 0.012,
            speechThresholdMultiplier: Float = 2.5,
            silenceThresholdMultiplier: Float = 1.6,
            minSpeechZCR: Float = 0.005,
            maxSpeechZCR: Float = 0.45
        ) {
            self.sampleRate = max(1, sampleRate)
            self.frameSamples = max(16, frameSamples)
            self.minChunkDuration = max(0.3, minChunkDuration)
            self.pauseDuration = max(0.1, pauseDuration)
            self.softSplitStartDuration = max(self.minChunkDuration, softSplitStartDuration)
            self.softPauseDuration = max(0.08, min(self.pauseDuration, softPauseDuration))
            self.maxChunkDuration = max(self.softSplitStartDuration + 1.0, maxChunkDuration)
            self.preSpeechPaddingDuration = max(0, preSpeechPaddingDuration)
            self.trailingSilenceDuration = max(0, trailingSilenceDuration)
            self.maxLeadingSilenceDuration = max(self.preSpeechPaddingDuration, maxLeadingSilenceDuration)
            self.minimumFinalSamples = max(1, minimumFinalSamples)
            self.initialNoiseFloorRMS = max(0.0001, initialNoiseFloorRMS)
            self.minNoiseFloorRMS = max(0.0001, minNoiseFloorRMS)
            self.maxNoiseFloorRMS = max(self.minNoiseFloorRMS, maxNoiseFloorRMS)
            self.minSpeechRMS = max(0.001, minSpeechRMS)
            self.speechThresholdMultiplier = max(1.1, speechThresholdMultiplier)
            self.silenceThresholdMultiplier = max(1.0, min(self.speechThresholdMultiplier, silenceThresholdMultiplier))
            self.minSpeechZCR = max(0, minSpeechZCR)
            self.maxSpeechZCR = min(1.0, max(self.minSpeechZCR, maxSpeechZCR))
        }

        public static let `default` = Config()

        private func alignToFrame(_ samples: Int) -> Int {
            guard samples > 0 else { return 0 }
            return ((samples + frameSamples - 1) / frameSamples) * frameSamples
        }

        var minChunkSamples: Int { alignToFrame(Int(minChunkDuration * Double(sampleRate))) }
        var pauseSamples: Int { alignToFrame(Int(pauseDuration * Double(sampleRate))) }
        var softSplitStartSamples: Int { alignToFrame(Int(softSplitStartDuration * Double(sampleRate))) }
        var softPauseSamples: Int { alignToFrame(Int(softPauseDuration * Double(sampleRate))) }
        var maxChunkSamples: Int { alignToFrame(Int(maxChunkDuration * Double(sampleRate))) }
        var preSpeechSamples: Int { alignToFrame(Int(preSpeechPaddingDuration * Double(sampleRate))) }
        var trailingSilenceKeepSamples: Int { alignToFrame(Int(trailingSilenceDuration * Double(sampleRate))) }
        var maxLeadingSilenceSamples: Int { alignToFrame(Int(maxLeadingSilenceDuration * Double(sampleRate))) }
    }

    public let config: Config
    public private(set) var totalSamplesReceived = 0
    public private(set) var emittedChunkCount = 0
    public private(set) var isSpeechActive = false
    public private(set) var noiseFloorRMS: Float

    private var pendingSamples: [Float] = []
    private var frameEnergies: [Float] = []
    private var analyzedUpTo = 0
    private var pendingStartOffset = 0
    private var hasSpeechInPending = false
    private var trailingSilenceSamples = 0
    private var nextChunkIndex = 0

    public var bufferedSampleCount: Int { pendingSamples.count }
    internal var hasAlignedFrameEnergies: Bool { analyzedUpTo == frameEnergies.count * config.frameSamples }

    public init(config: Config = .default) {
        self.config = config
        self.noiseFloorRMS = min(config.maxNoiseFloorRMS, max(config.minNoiseFloorRMS, config.initialNoiseFloorRMS))
        self.pendingSamples.reserveCapacity(config.sampleRate * 5)
    }

    public mutating func reset() {
        totalSamplesReceived = 0
        emittedChunkCount = 0
        isSpeechActive = false
        noiseFloorRMS = min(config.maxNoiseFloorRMS, max(config.minNoiseFloorRMS, config.initialNoiseFloorRMS))
        pendingSamples.removeAll(keepingCapacity: false)
        frameEnergies.removeAll(keepingCapacity: false)
        analyzedUpTo = 0
        pendingStartOffset = 0
        hasSpeechInPending = false
        trailingSilenceSamples = 0
        nextChunkIndex = 0
    }

    /// Feeds new 16 kHz mono samples and returns any completed chunks ready for background ASR.
    public mutating func append(_ samples: [Float]) -> [AudioChunk] {
        guard !samples.isEmpty else { return [] }
        totalSamplesReceived += samples.count
        pendingSamples.append(contentsOf: samples)

        var emitted: [AudioChunk] = []
        let frameSize = config.frameSamples

        while analyzedUpTo + frameSize <= pendingSamples.count {
            let (rms, zcr) = Self.analyzeFrame(pendingSamples, start: analyzedUpTo, count: frameSize)
            analyzedUpTo += frameSize
            frameEnergies.append(rms)

            let speechOn = max(config.minSpeechRMS, noiseFloorRMS * config.speechThresholdMultiplier)
            let speechOff = max(config.minSpeechRMS * 0.65, noiseFloorRMS * config.silenceThresholdMultiplier)
            let frameIsSpeech: Bool
            if isSpeechActive {
                frameIsSpeech = rms >= speechOff
            } else {
                frameIsSpeech = rms >= speechOn && zcr >= config.minSpeechZCR && zcr <= config.maxSpeechZCR
            }

            if !frameIsSpeech {
                let alpha: Float = rms < noiseFloorRMS ? 0.08 : 0.01
                noiseFloorRMS = min(config.maxNoiseFloorRMS, max(config.minNoiseFloorRMS, noiseFloorRMS + alpha * (rms - noiseFloorRMS)))
            }

            if frameIsSpeech {
                if !hasSpeechInPending {
                    trimExcessLeadingSilenceOnSpeechStart(currentFrameSize: frameSize)
                }
                isSpeechActive = true
                hasSpeechInPending = true
                trailingSilenceSamples = 0
            } else {
                isSpeechActive = false
                if hasSpeechInPending {
                    trailingSilenceSamples += frameSize
                } else {
                    trimIdleSilence()
                    continue
                }
            }

            // 1. Emit on a natural speech pause (or shorter micro-pause once chunk grows long).
            let requiredPause = analyzedUpTo >= config.softSplitStartSamples ? config.softPauseSamples : config.pauseSamples
            if hasSpeechInPending && analyzedUpTo >= config.minChunkSamples && trailingSilenceSamples >= requiredPause {
                let excessSilence = max(0, trailingSilenceSamples - config.trailingSilenceKeepSamples)
                let splitIndex = max(config.minimumFinalSamples, analyzedUpTo - excessSilence)
                let keepAfterSplit = max(splitIndex, analyzedUpTo - config.preSpeechSamples)
                if let chunk = sliceAndFlush(emitEnd: splitIndex, discardEnd: keepAfterSplit, isFinal: false) {
                    emitted.append(chunk)
                }
                continue
            }

            // 2. Hard ceiling during continuous speech: split at the quietest dip near the tail.
            if analyzedUpTo >= config.maxChunkSamples {
                let splitIndex = chooseQuietSplitIndex()
                if let chunk = sliceAndFlush(emitEnd: splitIndex, discardEnd: splitIndex, isFinal: false, preserveSpeechState: true) {
                    emitted.append(chunk)
                }
            }
        }

        return emitted
    }

    /// Flushes the final un-transcribed tail when recording stops.
    public mutating func finish() -> AudioChunk? {
        defer {
            pendingSamples.removeAll(keepingCapacity: false)
            frameEnergies.removeAll(keepingCapacity: false)
            analyzedUpTo = 0
            hasSpeechInPending = false
            trailingSilenceSamples = 0
            isSpeechActive = false
        }
        guard pendingSamples.count >= config.minimumFinalSamples else { return nil }
        if emittedChunkCount > 0 && !hasSpeechInPending {
            let tailRMS = WhisperGainNormalizer.rms(of: pendingSamples)
            if tailRMS < config.minSpeechRMS * 0.6 {
                return nil
            }
        }
        let chunk = AudioChunk(
            index: nextChunkIndex,
            samples: pendingSamples,
            startSampleOffset: pendingStartOffset,
            isFinal: true
        )
        nextChunkIndex += 1
        emittedChunkCount += 1
        pendingStartOffset += pendingSamples.count
        return chunk
    }

    private mutating func trimExcessLeadingSilenceOnSpeechStart(currentFrameSize: Int) {
        let silenceBeforeSpeech = analyzedUpTo - currentFrameSize
        guard silenceBeforeSpeech > config.preSpeechSamples else { return }
        let dropFrames = (silenceBeforeSpeech - config.preSpeechSamples) / config.frameSamples
        guard dropFrames > 0 else { return }
        let dropSamples = dropFrames * config.frameSamples
        pendingSamples.removeFirst(dropSamples)
        frameEnergies.removeFirst(min(dropFrames, frameEnergies.count))
        analyzedUpTo -= dropSamples
        pendingStartOffset += dropSamples
    }

    private mutating func trimIdleSilence() {
        let maxSilent = emittedChunkCount > 0 ? config.preSpeechSamples : config.maxLeadingSilenceSamples
        guard analyzedUpTo > maxSilent else { return }
        let targetKeep = emittedChunkCount > 0 ? config.preSpeechSamples : config.maxLeadingSilenceSamples
        let dropFrames = (analyzedUpTo - targetKeep) / config.frameSamples
        guard dropFrames > 0 else { return }
        let dropSamples = dropFrames * config.frameSamples
        pendingSamples.removeFirst(dropSamples)
        frameEnergies.removeFirst(min(dropFrames, frameEnergies.count))
        analyzedUpTo -= dropSamples
        pendingStartOffset += dropSamples
    }

    private func chooseQuietSplitIndex() -> Int {
        let totalFrames = frameEnergies.count
        let searchFrames = min(totalFrames / 4, max(1, (2 * config.sampleRate) / config.frameSamples))
        let minFrame = max(config.minChunkSamples / config.frameSamples, totalFrames - searchFrames)
        guard minFrame < totalFrames else { return analyzedUpTo }
        var bestFrame = totalFrames - 1
        var lowestEnergy = Float.greatestFiniteMagnitude
        for i in minFrame..<totalFrames {
            if frameEnergies[i] < lowestEnergy {
                lowestEnergy = frameEnergies[i]
                bestFrame = i
            }
        }
        return max(config.minimumFinalSamples, (bestFrame + 1) * config.frameSamples)
    }

    private mutating func sliceAndFlush(
        emitEnd: Int,
        discardEnd: Int,
        isFinal: Bool,
        preserveSpeechState: Bool = false
    ) -> AudioChunk? {
        let frameSize = config.frameSamples
        let analyzedFrames = analyzedUpTo / frameSize
        let emitFrames = min(analyzedFrames, max(0, emitEnd / frameSize))
        let discardFrames = min(analyzedFrames, max(emitFrames, discardEnd / frameSize))
        let clampedEmit = emitFrames * frameSize
        let clampedDiscard = discardFrames * frameSize
        guard clampedEmit >= config.minimumFinalSamples, clampedEmit <= pendingSamples.count else { return nil }

        let chunk = AudioChunk(
            index: nextChunkIndex,
            samples: Array(pendingSamples[0..<clampedEmit]),
            startSampleOffset: pendingStartOffset,
            isFinal: isFinal
        )
        nextChunkIndex += 1
        emittedChunkCount += 1

        pendingSamples.removeFirst(clampedDiscard)
        frameEnergies.removeFirst(min(frameEnergies.count, discardFrames))
        analyzedUpTo = max(0, analyzedUpTo - clampedDiscard)
        pendingStartOffset += clampedDiscard
        trailingSilenceSamples = 0

        if preserveSpeechState {
            let speechOff = max(config.minSpeechRMS * 0.65, noiseFloorRMS * config.silenceThresholdMultiplier)
            hasSpeechInPending = frameEnergies.contains { $0 >= speechOff }
        } else {
            hasSpeechInPending = false
        }
        return chunk
    }

    static func analyzeFrame(_ samples: [Float], start: Int, count: Int) -> (rms: Float, zcr: Float) {
        guard count > 1 else { return (0, 0) }
        var sumSq: Float = 0
        var crossings = 0
        var prev = samples[start]
        sumSq += prev * prev
        for i in (start + 1)..<(start + count) {
            let cur = samples[i]
            sumSq += cur * cur
            if (prev >= 0 && cur < 0) || (prev < 0 && cur >= 0) {
                crossings += 1
            }
            prev = cur
        }
        return (sqrt(sumSq / Float(count)), Float(crossings) / Float(count - 1))
    }
}

/// Joins independently transcribed chunks cleanly across whitespace, punctuation, and CJK script boundaries.
public enum TranscriptStitcher {
    private static let attachingLeadingCharacters: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "”", "’", "'", "%",
        "。", "、", "，", "！", "？", "；", "：", "」", "』", "）"
    ]

    private static let attachingTrailingCharacters: Set<Character> = [
        "(", "[", "{", "“", "‘", "「", "『", "（", "-", "—", "/"
    ]

    public static func append(_ segment: String, to accumulated: String) -> String {
        let next = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return accumulated }
        let base = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return next }

        guard let lastChar = base.last, let firstChar = next.first else {
            return base + " " + next
        }
        if attachingLeadingCharacters.contains(firstChar) || attachingTrailingCharacters.contains(lastChar) {
            return base + next
        }
        if isNoSpaceScript(lastChar) && isNoSpaceScript(firstChar) {
            return base + next
        }
        return base + " " + next
    }

    public static func join(_ segments: [String]) -> String {
        segments.reduce("") { append($1, to: $0) }
    }

    private static func isNoSpaceScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF, // Hiragana & Katakana
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x3000...0x303F, // CJK Symbols and Punctuation
             0xFF00...0xFFEF: // Fullwidth forms
            return true
        default:
            return false
        }
    }
}

/// Runs serialized background ASR over chunks emitted during live capture and publishes stitched partial transcripts.
public final class StreamingTranscriptionSession: @unchecked Sendable {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private let continuation: AsyncStream<AudioChunk>.Continuation
    private let workerTask: Task<String, Error>
    private let counter = Counter()

    public var chunksTranscribed: Int { counter.value }

    public init(
        minimumSamples: Int = 4_800,
        maxBufferedChunks: Int = 64,
        transcribe: @escaping @Sendable ([Float]) async throws -> String,
        onPartialTranscript: @escaping @Sendable (String) -> Void
    ) {
        var capturedContinuation: AsyncStream<AudioChunk>.Continuation!
        let stream = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingOldest(maxBufferedChunks)) { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation

        let counter = self.counter
        self.workerTask = Task {
            var accumulated = ""
            for await chunk in stream {
                try Task.checkCancellation()
                guard chunk.samples.count >= minimumSamples else { continue }
                let started = Date()
                let segment = try await transcribe(chunk.samples)
                try Task.checkCancellation()
                counter.increment()
                let updated = TranscriptStitcher.append(segment, to: accumulated)
                if updated != accumulated {
                    accumulated = updated
                    onPartialTranscript(accumulated)
                }
                DiagnosticLog.log(.pipeline, "streaming chunk #\(chunk.index) (\(chunk.isFinal ? "final" : "live")) · \(chunk.samples.count) samples transcribed in \(String(format: "%.2f", Date().timeIntervalSince(started))) s · total \(accumulated.count) characters")
            }
            return accumulated
        }
    }

    public func enqueue(_ chunk: AudioChunk) {
        continuation.yield(chunk)
    }

    public func finishInput() {
        continuation.finish()
    }

    public func finish() async throws -> String {
        continuation.finish()
        return try await workerTask.value
    }

    public func cancel() {
        continuation.finish()
        workerTask.cancel()
    }
}
