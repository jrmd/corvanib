import Foundation

/// A self-contained 16 kHz mono audio segment emitted by `StreamingChunker` for background transcription.
public struct AudioChunk: Sendable, Equatable {
    /// Why the chunker cut the audio at the end of this segment.
    public enum SplitReason: Sendable, Equatable {
        /// Emitted on a genuine speech pause (`>= pauseDuration` or `>= longPauseDuration`).
        case pause
        /// Emitted on a shorter micro-pause once the chunk passed `softSplitStartDuration`.
        case softPause
        /// Forced split at `maxChunkDuration` during continuous speech.
        case maxDuration
        /// Final tail flushed when recording stops.
        case final
    }

    public let index: Int
    public let samples: [Float]
    public let startSampleOffset: Int
    public let isFinal: Bool
    public let splitReason: SplitReason

    public init(
        index: Int,
        samples: [Float],
        startSampleOffset: Int,
        isFinal: Bool,
        splitReason: SplitReason? = nil
    ) {
        self.index = index
        self.samples = samples
        self.startSampleOffset = startSampleOffset
        self.isFinal = isFinal
        self.splitReason = splitReason ?? (isFinal ? .final : .pause)
    }
}

/// A transcribed audio chunk paired with how the chunker ended it.
public struct TranscribedChunk: Sendable, Equatable {
    public let text: String
    public let splitReason: AudioChunk.SplitReason

    public init(text: String, splitReason: AudioChunk.SplitReason) {
        self.text = text
        self.splitReason = splitReason
    }
}

/// Stitched multi-chunk transcript along with UTF-16 offsets of chunk seams where artificial ASR boundary
/// punctuation or capitalization was softened for downstream clean-up.
public struct StitchedTranscript: Sendable, Equatable {
    public let text: String
    public let softenedSeamUTF16Offsets: [Int]

    public init(text: String, softenedSeamUTF16Offsets: [Int] = []) {
        self.text = text
        self.softenedSeamUTF16Offsets = softenedSeamUTF16Offsets
    }
}

/// Complete output of a `StreamingTranscriptionSession`, preserving per-chunk boundaries alongside stitched raw text.
public struct StreamingTranscriptionResult: Sendable, Equatable {
    public let text: String
    public let chunks: [TranscribedChunk]

    public init(text: String, chunks: [TranscribedChunk]) {
        self.text = text
        self.chunks = chunks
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
        public let longPauseDuration: TimeInterval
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
            minChunkDuration: TimeInterval = 5.0,
            pauseDuration: TimeInterval = 1.25,
            longPauseDuration: TimeInterval = 3.0,
            softSplitStartDuration: TimeInterval = 18.0,
            softPauseDuration: TimeInterval = 0.45,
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
            self.longPauseDuration = max(self.pauseDuration, longPauseDuration)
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
        var longPauseSamples: Int { alignToFrame(Int(longPauseDuration * Double(sampleRate))) }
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
    private var sampleHead = 0
    private var frameEnergies: [Float] = []
    private var frameHead = 0
    private var analyzedUpTo = 0
    private var pendingStartOffset = 0
    private var hasSpeechInPending = false
    private var trailingSilenceSamples = 0
    private var nextChunkIndex = 0

    public var bufferedSampleCount: Int { pendingSamples.count - sampleHead }
    public var hasSpeechBuffered: Bool { hasSpeechInPending }
    public var speechBufferedSampleCount: Int { hasSpeechInPending ? max(0, analyzedUpTo - trailingSilenceSamples) : 0 }
    public var trailingSilenceSampleCount: Int { trailingSilenceSamples }
    public func snapshotPendingSamples() -> [Float] {
        sampleHead == 0 ? pendingSamples : Array(pendingSamples[sampleHead...])
    }
    internal var hasAlignedFrameEnergies: Bool { analyzedUpTo == (frameEnergies.count - frameHead) * config.frameSamples }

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
        sampleHead = 0
        frameEnergies.removeAll(keepingCapacity: false)
        frameHead = 0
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

        while analyzedUpTo + frameSize <= bufferedSampleCount {
            let (rms, zcr) = Self.analyzeFrame(pendingSamples, start: sampleHead + analyzedUpTo, count: frameSize)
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

            // 1. Emit on a genuine speech pause once enough speech has accumulated (or a shorter pause
            //    once the chunk grows long, or an extended pause after a short phrase so silence doesn't pile up).
            let speechRegionSamples = max(0, analyzedUpTo - trailingSilenceSamples)
            let isSoftWindow = speechRegionSamples >= config.softSplitStartSamples
            let requiredPause = isSoftWindow ? config.softPauseSamples : config.pauseSamples
            let meetsNormalPause = speechRegionSamples >= config.minChunkSamples && trailingSilenceSamples >= requiredPause
            let meetsLongPause = speechRegionSamples >= config.minimumFinalSamples && trailingSilenceSamples >= config.longPauseSamples
            if hasSpeechInPending && (meetsNormalPause || meetsLongPause) {
                let excessSilence = max(0, trailingSilenceSamples - config.trailingSilenceKeepSamples)
                let splitIndex = max(config.minimumFinalSamples, analyzedUpTo - excessSilence)
                let keepAfterSplit = max(splitIndex, analyzedUpTo - config.preSpeechSamples)
                let reason: AudioChunk.SplitReason = (meetsNormalPause && isSoftWindow) ? .softPause : .pause
                if let chunk = sliceAndFlush(emitEnd: splitIndex, discardEnd: keepAfterSplit, isFinal: false, splitReason: reason) {
                    emitted.append(chunk)
                }
                continue
            }

            // 2. Hard ceiling during continuous speech: split at the quietest dip near the tail.
            if analyzedUpTo >= config.maxChunkSamples {
                let splitIndex = chooseQuietSplitIndex()
                if let chunk = sliceAndFlush(emitEnd: splitIndex, discardEnd: splitIndex, isFinal: false, splitReason: .maxDuration, preserveSpeechState: true) {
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
            sampleHead = 0
            frameEnergies.removeAll(keepingCapacity: false)
            frameHead = 0
            analyzedUpTo = 0
            hasSpeechInPending = false
            trailingSilenceSamples = 0
            isSpeechActive = false
        }
        let count = bufferedSampleCount
        guard count >= config.minimumFinalSamples else { return nil }
        if emittedChunkCount > 0 && !hasSpeechInPending {
            let tailRMS = pendingSamples.withUnsafeBufferPointer { buf -> Float in
                guard let base = buf.baseAddress else { return 0 }
                let slice = UnsafeBufferPointer(start: base.advanced(by: sampleHead), count: count)
                return Self.rms(of: slice)
            }
            if tailRMS < config.minSpeechRMS * 0.6 {
                return nil
            }
        }
        let samples = sampleHead == 0 ? pendingSamples : Array(pendingSamples[sampleHead...])
        let chunk = AudioChunk(
            index: nextChunkIndex,
            samples: samples,
            startSampleOffset: pendingStartOffset,
            isFinal: true,
            splitReason: .final
        )
        nextChunkIndex += 1
        emittedChunkCount += 1
        pendingStartOffset += count
        return chunk
    }

    private mutating func dropPendingPrefix(samples dropSamples: Int, frames dropFrames: Int) {
        sampleHead = min(pendingSamples.count, sampleHead + dropSamples)
        frameHead = min(frameEnergies.count, frameHead + dropFrames)
        compactBuffersIfNeeded()
    }

    private mutating func compactBuffersIfNeeded() {
        if sampleHead == pendingSamples.count {
            pendingSamples.removeAll(keepingCapacity: true)
            sampleHead = 0
        } else if sampleHead >= 16_000 && sampleHead * 2 >= pendingSamples.count {
            pendingSamples.removeFirst(sampleHead)
            sampleHead = 0
        }
        if frameHead == frameEnergies.count {
            frameEnergies.removeAll(keepingCapacity: true)
            frameHead = 0
        } else if frameHead >= 64 && frameHead * 2 >= frameEnergies.count {
            frameEnergies.removeFirst(frameHead)
            frameHead = 0
        }
    }

    private mutating func trimExcessLeadingSilenceOnSpeechStart(currentFrameSize: Int) {
        let silenceBeforeSpeech = analyzedUpTo - currentFrameSize
        guard silenceBeforeSpeech > config.preSpeechSamples else { return }
        let dropFrames = (silenceBeforeSpeech - config.preSpeechSamples) / config.frameSamples
        guard dropFrames > 0 else { return }
        let dropSamples = dropFrames * config.frameSamples
        dropPendingPrefix(samples: dropSamples, frames: dropFrames)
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
        dropPendingPrefix(samples: dropSamples, frames: dropFrames)
        analyzedUpTo -= dropSamples
        pendingStartOffset += dropSamples
    }

    private func chooseQuietSplitIndex() -> Int {
        let totalFrames = frameEnergies.count - frameHead
        let searchFrames = min(totalFrames / 4, max(1, (2 * config.sampleRate) / config.frameSamples))
        let minFrame = max(config.minChunkSamples / config.frameSamples, totalFrames - searchFrames)
        guard minFrame < totalFrames else { return analyzedUpTo }
        var bestFrame = totalFrames - 1
        var lowestEnergy = Float.greatestFiniteMagnitude
        for i in minFrame..<totalFrames {
            let energy = frameEnergies[frameHead + i]
            if energy < lowestEnergy {
                lowestEnergy = energy
                bestFrame = i
            }
        }
        return max(config.minimumFinalSamples, (bestFrame + 1) * config.frameSamples)
    }

    private mutating func sliceAndFlush(
        emitEnd: Int,
        discardEnd: Int,
        isFinal: Bool,
        splitReason: AudioChunk.SplitReason,
        preserveSpeechState: Bool = false
    ) -> AudioChunk? {
        let frameSize = config.frameSamples
        let analyzedFrames = analyzedUpTo / frameSize
        let emitFrames = min(analyzedFrames, max(0, emitEnd / frameSize))
        let discardFrames = min(analyzedFrames, max(emitFrames, discardEnd / frameSize))
        let clampedEmit = emitFrames * frameSize
        let clampedDiscard = discardFrames * frameSize
        guard clampedEmit >= config.minimumFinalSamples, clampedEmit <= bufferedSampleCount else { return nil }

        let chunk = AudioChunk(
            index: nextChunkIndex,
            samples: Array(pendingSamples[sampleHead..<(sampleHead + clampedEmit)]),
            startSampleOffset: pendingStartOffset,
            isFinal: isFinal,
            splitReason: splitReason
        )
        nextChunkIndex += 1
        emittedChunkCount += 1

        dropPendingPrefix(samples: clampedDiscard, frames: discardFrames)
        analyzedUpTo = max(0, analyzedUpTo - clampedDiscard)
        pendingStartOffset += clampedDiscard
        trailingSilenceSamples = 0

        if preserveSpeechState {
            let speechOff = max(config.minSpeechRMS * 0.65, noiseFloorRMS * config.silenceThresholdMultiplier)
            hasSpeechInPending = frameEnergies[frameHead...].contains { $0 >= speechOff }
        } else {
            hasSpeechInPending = false
        }
        return chunk
    }

    private static func rms(of samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        for sample in samples {
            sumSq += sample * sample
        }
        return sqrt(sumSq / Float(samples.count))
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

/// Joins independently transcribed chunks cleanly across whitespace, punctuation, capitalization, and CJK script boundaries.
public enum TranscriptStitcher {
    private static let attachingLeadingCharacters: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "”", "’", "'", "%",
        "。", "、", "，", "！", "？", "；", "：", "」", "』", "）"
    ]

    private static let attachingTrailingCharacters: Set<Character> = [
        "(", "[", "{", "“", "‘", "「", "『", "（", "-", "—", "/"
    ]

    private static let sentenceBreakCharacters: Set<Character> = [
        ".", "!", "?", "…", ":", "。", "！", "？", "\n"
    ]

    private static let closingWrappers: Set<Character> = [
        ")", "]", "}", "”", "’", "\"", "'"
    ]

    private static let leadingWrappers: Set<Character> = [
        "(", "[", "{", "“", "‘", "\"", "'"
    ]

    /// Standard abbreviations whose trailing period belongs to the word rather than ending a sentence.
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc",
        "inc", "ltd", "corp", "no", "fig", "approx", "est", "dept", "gov",
        "gen", "col", "lt", "sgt", "rev", "jan", "feb", "mar", "apr",
        "aug", "sep", "sept", "oct", "nov", "dec"
    ]

    /// English determiners, conjunctions, and prepositions that cannot grammatically end a sentence,
    /// so a period after them at a chunk boundary is unambiguously an ASR chunk-end artifact.
    private static let danglingContinuationWords: Set<String> = [
        "a", "an", "the", "my", "our", "your", "their", "its",
        "and", "or", "but", "nor", "because", "although", "unless", "until", "whether", "than",
        "per", "via", "among", "despite", "during", "toward", "towards"
    ]

    public static func append(_ segment: String, to accumulated: String) -> String {
        let next = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return accumulated }
        let base = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return next }
        return joinTrimmed(base, next)
    }

    public static func join(_ segments: [String]) -> String {
        segments.reduce("") { append($1, to: $0) }
    }

    /// Appends a live/raw chunk while fixing unambiguous chunk-boundary artifacts:
    /// - lowercases artificial sentence-initial capitalization when the prior chunk did not end a sentence
    /// - strips artificial trailing periods from forced max-duration splits or dangling continuation words
    public static func append(
        _ segment: String,
        to accumulated: String,
        previousSplitReason: AudioChunk.SplitReason?,
        dictionary: [DictionaryEntry] = [],
        preserveLeadingCase: Bool = false
    ) -> String {
        appendChunk(
            segment,
            to: accumulated,
            previousSplitReason: previousSplitReason,
            softenAllSentencePeriods: false,
            dictionary: dictionary,
            preserveLeadingCase: preserveLeadingCase
        ).text
    }

    /// Stitches chunks for raw output (live preview, `DictationResult.raw`, or when clean-up is off/skipped).
    public static func stitchRaw(
        _ chunks: [TranscribedChunk],
        dictionary: [DictionaryEntry] = [],
        preserveLeadingCase: Bool = false
    ) -> String {
        var accumulated = ""
        var previousSplitReason: AudioChunk.SplitReason?
        for chunk in chunks {
            let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            accumulated = append(
                trimmed,
                to: accumulated,
                previousSplitReason: previousSplitReason,
                dictionary: dictionary,
                preserveLeadingCase: preserveLeadingCase
            )
            previousSplitReason = chunk.splitReason
        }
        return accumulated
    }

    /// Stitches chunks for downstream clean-up (Tagger or LLM), softening artificial chunk-boundary plain periods
    /// and leading capitalization so the clean-up model can decide punctuation and casing from full cross-chunk context.
    /// Strong terminal marks (`?`, `!`, `…`), ellipses, and abbreviations are preserved.
    public static func stitchForCleanup(
        _ chunks: [TranscribedChunk],
        dictionary: [DictionaryEntry] = [],
        preserveLeadingCase: Bool = false
    ) -> StitchedTranscript {
        var accumulated = ""
        var previousSplitReason: AudioChunk.SplitReason?
        var seamOffsets: [Int] = []
        for chunk in chunks {
            let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let step = appendChunk(
                trimmed,
                to: accumulated,
                previousSplitReason: previousSplitReason,
                softenAllSentencePeriods: true,
                dictionary: dictionary,
                preserveLeadingCase: preserveLeadingCase
            )
            accumulated = step.text
            if let seamOffset = step.softenedSeamUTF16Offset {
                seamOffsets.append(seamOffset)
            }
            previousSplitReason = chunk.splitReason
        }
        return StitchedTranscript(text: accumulated, softenedSeamUTF16Offsets: seamOffsets)
    }

    private static func appendChunk(
        _ segment: String,
        to accumulated: String,
        previousSplitReason: AudioChunk.SplitReason?,
        softenAllSentencePeriods: Bool,
        dictionary: [DictionaryEntry],
        preserveLeadingCase: Bool
    ) -> (text: String, softenedSeamUTF16Offset: Int?) {
        let next = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return (accumulated, nil) }
        let base = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return (next, nil) }

        if let lastChar = base.last, let firstChar = next.first,
           attachingLeadingCharacters.contains(firstChar) || attachingTrailingCharacters.contains(lastChar) {
            return (base + next, nil)
        }

        var adjustedBase = base
        var adjustedNext = next
        var softened = false

        if isStripSafeTrailingPeriod(adjustedBase) {
            let shouldStrip = softenAllSentencePeriods
                || previousSplitReason == .maxDuration
                || endsWithDanglingContinuationWord(adjustedBase)
            if shouldStrip {
                adjustedBase = String(adjustedBase.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if !preserveLeadingCase {
                    adjustedNext = TextContextAdjuster.lowercaseLeadingLetterIfAppropriate(adjustedNext, dictionary: dictionary)
                }
                softened = true
            }
        } else if !endsWithSentenceBreak(adjustedBase) {
            if !preserveLeadingCase {
                adjustedNext = TextContextAdjuster.lowercaseLeadingLetterIfAppropriate(adjustedNext, dictionary: dictionary)
            }
            softened = true
        }

        guard !adjustedBase.isEmpty else { return (adjustedNext, nil) }
        let seamOffset = softened ? (adjustedBase as NSString).length : nil
        return (joinTrimmed(adjustedBase, adjustedNext), seamOffset)
    }

    private static func joinTrimmed(_ base: String, _ next: String) -> String {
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

    /// True when `text` ends with a single plain period (`.` or `。`) that is not an ellipsis or abbreviation.
    private static func isStripSafeTrailingPeriod(_ text: String) -> Bool {
        guard let last = text.last, last == "." || last == "。" else { return false }
        let beforePeriod = text.dropLast()
        guard let prev = beforePeriod.last, prev != ".", prev != "。" else { return false }
        if last == "。" { return true }

        let lastToken = lastWhitespaceSeparatedToken(of: text)
        var body = lastToken.dropLast()
        while let first = body.first, leadingWrappers.contains(first) { body = body.dropFirst() }
        guard !body.isEmpty else { return false }

        // Dotted abbreviations like `e.g.`, `i.e.`, `U.S.`, `a.m.`, `Ph.D.` end with a letter after an inner `.`.
        if body.contains("."), let lastBodyChar = body.last, lastBodyChar.isLetter {
            return false
        }
        if abbreviations.contains(body.lowercased()) {
            return false
        }
        return true
    }

    private static func endsWithDanglingContinuationWord(_ text: String) -> Bool {
        guard text.last == "." else { return false }
        let lastToken = lastWhitespaceSeparatedToken(of: text)
        var body = lastToken.dropLast()
        while let first = body.first, leadingWrappers.contains(first) { body = body.dropFirst() }
        return danglingContinuationWords.contains(body.lowercased())
    }

    private static func lastWhitespaceSeparatedToken(of text: String) -> Substring {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if !text[prev].isWhitespace { break }
            end = prev
        }
        var start = end
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isWhitespace { break }
            start = prev
        }
        return start == end ? text[...] : text[start..<end]
    }

    private static func endsWithSentenceBreak(_ text: String) -> Bool {
        var slice = text[...]
        while let last = slice.last, closingWrappers.contains(last) {
            slice = slice.dropLast()
        }
        guard let inner = slice.last else { return false }
        return sentenceBreakCharacters.contains(inner)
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
    private let workerTask: Task<StreamingTranscriptionResult, Error>
    private let counter = Counter()

    public var chunksTranscribed: Int { counter.value }

    public init(
        minimumSamples: Int = 4_800,
        maxBufferedChunks: Int = 64,
        dictionary: [DictionaryEntry] = [],
        preserveLeadingCase: Bool = false,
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
            var chunks: [TranscribedChunk] = []
            for await chunk in stream {
                try Task.checkCancellation()
                guard chunk.samples.count >= minimumSamples else { continue }
                let started = Date()
                let segment = try await transcribe(chunk.samples)
                try Task.checkCancellation()
                counter.increment()
                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let previousSplitReason = chunks.last?.splitReason
                    chunks.append(TranscribedChunk(text: trimmed, splitReason: chunk.splitReason))
                    let updated = TranscriptStitcher.append(
                        trimmed,
                        to: accumulated,
                        previousSplitReason: previousSplitReason,
                        dictionary: dictionary,
                        preserveLeadingCase: preserveLeadingCase
                    )
                    if updated != accumulated {
                        accumulated = updated
                        onPartialTranscript(accumulated)
                    }
                }
                DiagnosticLog.log(.pipeline, "streaming chunk #\(chunk.index) (\(chunk.isFinal ? "final" : "live"), \(chunk.splitReason)) · \(chunk.samples.count) samples transcribed in \(String(format: "%.2f", Date().timeIntervalSince(started))) s · total \(accumulated.count) characters")
            }
            return StreamingTranscriptionResult(text: accumulated, chunks: chunks)
        }
    }

    public func enqueue(_ chunk: AudioChunk) {
        continuation.yield(chunk)
    }

    public func finishInput() {
        continuation.finish()
    }

    public func finish() async throws -> String {
        try await finishWithChunks().text
    }

    public func finishWithChunks() async throws -> StreamingTranscriptionResult {
        continuation.finish()
        return try await workerTask.value
    }

    public func cancel() {
        continuation.finish()
        workerTask.cancel()
    }
}
