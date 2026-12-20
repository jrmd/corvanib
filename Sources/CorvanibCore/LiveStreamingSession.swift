import Foundation

/// Pure policy & incremental refinement coordinator for live mid-speech transcript updates.
/// Applies spelling-only dictionary replacements immediately (never multiline/dynamic snippets mid-speech)
/// and runs `TaggerTidier` live only when Tagger is active, prepared, and language-gated for English.
public struct LiveTranscriptRefiner: Sendable {
    public typealias TidyHandler = @Sendable (String, [DictionaryEntry], CleanupLevel) async throws -> String
    public typealias SeamAwareTidyHandler = @Sendable (String, [DictionaryEntry], CleanupLevel, [Int]) async throws -> String

    /// Minimum alphabetic words required in `.auto` language mode before trusting English language detection
    /// for live English-only `TaggerTidier` cleanup.
    public static let defaultMinimumAutoWords = 4

    public let spellingEntries: [DictionaryEntry]
    public let fuzzyDictionaryMatching: Bool
    public let cleanupEnabled: Bool
    public let cleanupModel: CleanupModel
    public let cleanupLevel: CleanupLevel
    public let tidierPrepared: Bool
    public let speechModel: SpeechModel
    public let speechLanguage: SpeechLanguage
    public let autoRouteCleanupByLanguage: Bool
    public let minimumAutoWords: Int
    public let languageDetector: LanguageRouter.Detector
    private let tidyHandler: TidyHandler?
    private let seamAwareTidyHandler: SeamAwareTidyHandler?

    public init(
        dictionary: [DictionaryEntry],
        fuzzyDictionaryMatching: Bool = true,
        cleanupEnabled: Bool,
        cleanupModel: CleanupModel,
        cleanupLevel: CleanupLevel = .balanced,
        tidierPrepared: Bool,
        speechModel: SpeechModel,
        speechLanguage: SpeechLanguage = .auto,
        autoRouteCleanupByLanguage: Bool = true,
        minimumAutoWords: Int = defaultMinimumAutoWords,
        languageDetector: @escaping LanguageRouter.Detector = LanguageRouter.defaultDetector,
        tidyHandler: TidyHandler? = nil,
        seamAwareTidyHandler: SeamAwareTidyHandler? = nil
    ) {
        self.spellingEntries = Self.spellingOnlyEntries(from: dictionary)
        self.fuzzyDictionaryMatching = fuzzyDictionaryMatching
        self.cleanupEnabled = cleanupEnabled
        self.cleanupModel = cleanupModel
        self.cleanupLevel = cleanupLevel
        self.tidierPrepared = tidierPrepared
        self.speechModel = speechModel
        self.speechLanguage = speechLanguage
        self.autoRouteCleanupByLanguage = autoRouteCleanupByLanguage
        self.minimumAutoWords = max(1, minimumAutoWords)
        self.languageDetector = languageDetector
        self.tidyHandler = tidyHandler
        self.seamAwareTidyHandler = seamAwareTidyHandler
    }

    /// Filters dictionary entries down to enabled spelling entries only (excluding snippets so multiline
    /// or dynamic templates never expand prematurely during live streaming).
    public static func spellingOnlyEntries(from entries: [DictionaryEntry]) -> [DictionaryEntry] {
        entries.filter { $0.enabled && !$0.isSnippet }
    }

    /// Counts whitespace-separated tokens that contain at least one letter.
    public static func alphabeticWordCount(in text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).reduce(into: 0) { count, token in
            if token.contains(where: \.isLetter) {
                count += 1
            }
        }
    }

    /// Returns whether live mid-speech `TaggerTidier` cleanup is safe and appropriate for `text`.
    /// When `languageContext` is supplied (for example, already-committed chunks + current tail),
    /// `.auto` word-count and language detection run against `languageContext` while Tagger itself
    /// still runs only on the active segment.
    public func canRunLiveTagger(for text: String, languageContext: String? = nil) -> Bool {
        guard cleanupEnabled, cleanupModel.isTagger, tidierPrepared, (tidyHandler != nil || seamAwareTidyHandler != nil) else {
            return false
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        guard autoRouteCleanupByLanguage else {
            return true
        }
        // Parakeet v2 is English-only.
        if speechModel == .parakeetV2 {
            return true
        }
        if speechModel.supportsLanguageSelection && speechLanguage != .auto {
            return speechLanguage == .english
        }
        let detectionText = (languageContext?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? text
        guard Self.alphabeticWordCount(in: detectionText) >= minimumAutoWords else {
            return false
        }
        guard let detected = LanguageRouter.detectLanguage(
            in: detectionText,
            explicitLanguage: .auto,
            detect: languageDetector
        ) else {
            return false
        }
        return detected.isEnglish
    }

    /// Refines a single segment (spelling-only dictionary + optional live `TaggerTidier`),
    /// returning `nil` only if the task was cancelled or the segment is empty.
    public func refineSegment(_ segment: String, languageContext: String? = nil) async -> String? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let corrected = DictionaryReplacer.apply(trimmed, entries: spellingEntries, fuzzyMatching: fuzzyDictionaryMatching)
        guard canRunLiveTagger(for: corrected, languageContext: languageContext) else {
            return corrected
        }
        do {
            let tidied: String
            if let seamAwareTidyHandler {
                tidied = try await seamAwareTidyHandler(corrected, spellingEntries, cleanupLevel, [])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let tidyHandler {
                tidied = try await tidyHandler(corrected, spellingEntries, cleanupLevel)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                return corrected
            }
            return tidied.isEmpty ? corrected : tidied
        } catch is CancellationError {
            return nil
        } catch {
            DiagnosticLog.log(.cleanup, "live tagger skipped after error: \(DiagnosticLog.describe(error))")
            return corrected
        }
    }

    /// Refines a rolling multi-chunk window (spelling-only dictionary + optional seam-aware live `TaggerTidier`)
    /// so backtracks and corrections that span chunk boundaries are resolved live.
    public func refineWindow(
        _ chunks: [TranscribedChunk],
        languageContext: String? = nil,
        preserveLeadingCase: Bool = false
    ) async -> String? {
        let nonEmpty = chunks.compactMap { chunk -> TranscribedChunk? in
            let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : TranscribedChunk(text: trimmed, splitReason: chunk.splitReason)
        }
        guard !nonEmpty.isEmpty else { return nil }
        let rawStitched = TranscriptStitcher.stitchRaw(
            nonEmpty,
            dictionary: spellingEntries,
            preserveLeadingCase: preserveLeadingCase
        )
        let corrected = DictionaryReplacer.apply(rawStitched, entries: spellingEntries, fuzzyMatching: fuzzyDictionaryMatching)
        guard canRunLiveTagger(for: corrected, languageContext: languageContext) else {
            return corrected
        }
        do {
            let tidied: String
            if let seamAwareTidyHandler {
                if nonEmpty.count > 1 {
                    let stitched = TranscriptStitcher.stitchForCleanup(
                        nonEmpty,
                        dictionary: spellingEntries,
                        preserveLeadingCase: preserveLeadingCase
                    )
                    let mapped = DictionaryReplacer.applyMappingOffsets(
                        stitched.text,
                        entries: spellingEntries,
                        fuzzyMatching: fuzzyDictionaryMatching,
                        utf16Offsets: stitched.softenedSeamUTF16Offsets
                    )
                    tidied = try await seamAwareTidyHandler(mapped.text, spellingEntries, cleanupLevel, mapped.utf16Offsets)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    tidied = try await seamAwareTidyHandler(corrected, spellingEntries, cleanupLevel, [])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if let tidyHandler {
                tidied = try await tidyHandler(corrected, spellingEntries, cleanupLevel)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                return corrected
            }
            return tidied.isEmpty ? corrected : tidied
        } catch is CancellationError {
            return nil
        } catch {
            DiagnosticLog.log(.cleanup, "live tagger skipped after error: \(DiagnosticLog.describe(error))")
            return corrected
        }
    }

    /// Joins `committed` and `volatile` ASR segments cleanly, applies spelling-only dictionary replacements,
    /// and runs `TaggerTidier` inline when eligible. Falls back gracefully to spelling-corrected raw text on error.
    public func refine(
        committed: String,
        volatile: String,
        previousSplitReason: AudioChunk.SplitReason? = nil,
        preserveLeadingCase: Bool = false,
        isFinal: Bool = false
    ) async -> LiveTranscriptUpdate? {
        let trimmedCommitted = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVolatile = volatile.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawFull = TranscriptStitcher.append(
            trimmedVolatile,
            to: trimmedCommitted,
            previousSplitReason: previousSplitReason,
            dictionary: spellingEntries,
            preserveLeadingCase: preserveLeadingCase
        )
        guard !rawFull.isEmpty else { return nil }

        let correctedCommitted = trimmedCommitted.isEmpty
            ? ""
            : DictionaryReplacer.apply(trimmedCommitted, entries: spellingEntries, fuzzyMatching: fuzzyDictionaryMatching)
        let correctedVolatile = trimmedVolatile.isEmpty
            ? ""
            : DictionaryReplacer.apply(trimmedVolatile, entries: spellingEntries, fuzzyMatching: fuzzyDictionaryMatching)
        let correctedFull = DictionaryReplacer.apply(rawFull, entries: spellingEntries, fuzzyMatching: fuzzyDictionaryMatching)

        var displayText = correctedFull
        if canRunLiveTagger(for: correctedFull) {
            do {
                let tidied: String?
                if let seamAwareTidyHandler {
                    tidied = try await seamAwareTidyHandler(correctedFull, spellingEntries, cleanupLevel, [])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let tidyHandler {
                    tidied = try await tidyHandler(correctedFull, spellingEntries, cleanupLevel)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    tidied = nil
                }
                if let tidied, !tidied.isEmpty {
                    displayText = tidied
                }
            } catch is CancellationError {
                return nil
            } catch {
                // Never stall or drop live feedback if a mid-stream tidy call fails.
                DiagnosticLog.log(.cleanup, "live tagger skipped after error: \(DiagnosticLog.describe(error))")
            }
        }

        return LiveTranscriptUpdate(
            committed: isFinal ? displayText : correctedCommitted,
            volatile: isFinal ? "" : correctedVolatile,
            fullText: displayText,
            isFinal: isFinal
        )
    }
}

/// Tuning parameters for low-latency rolling-tail live transcription.
public struct LiveRollingConfig: Sendable, Equatable {
    /// Pause-commit chunker settings. `maxChunkDuration` stays <= 14.0s so every rolling tail fits inside
    /// Parakeet's fast single-chunk 15.0s encoder-ladder path (never invoking multi-window `ChunkProcessor`).
    public let chunkerConfig: StreamingChunker.Config
    /// Minimum buffered samples in the active tail before attempting the first hypothesis decode (>= 4,800 / 0.30s).
    public let minimumHypothesisSamples: Int
    /// Minimum detected speech samples in the active tail so pure noise blips don't trigger wasted decodes.
    public let minimumHypothesisSpeechSamples: Int
    /// Minimum new samples between rolling hypothesis decodes during continuous speech.
    public let hypothesisStepSamples: Int
    /// Trailing silence duration after new speech that triggers an immediate phrase-end flush decode.
    public let pauseFlushSilenceSamples: Int
    /// Minimum new samples since last decode before a pause-flush fires.
    public let minimumPauseFlushDeltaSamples: Int
    /// Soft character budget for the rolling multi-chunk live Tagger window before older chunks are evicted and frozen.
    public let liveTaggerWindowMaxChars: Int
    /// Hard character ceiling for the rolling multi-chunk live Tagger window when suffix alignment repeatedly fails.
    public let liveTaggerWindowHardMaxChars: Int

    public init(
        chunkerConfig: StreamingChunker.Config = LiveRollingConfig.defaultChunkerConfig,
        minimumHypothesisSamples: Int = 5_600,
        minimumHypothesisSpeechSamples: Int = 2_560,
        hypothesisStepSamples: Int = 5_600,
        pauseFlushSilenceSamples: Int = 3_200,
        minimumPauseFlushDeltaSamples: Int = 1_600,
        liveTaggerWindowMaxChars: Int = 220,
        liveTaggerWindowHardMaxChars: Int = 500
    ) {
        self.chunkerConfig = chunkerConfig
        self.minimumHypothesisSamples = max(chunkerConfig.minimumFinalSamples, minimumHypothesisSamples)
        self.minimumHypothesisSpeechSamples = max(chunkerConfig.frameSamples, minimumHypothesisSpeechSamples)
        self.hypothesisStepSamples = max(chunkerConfig.frameSamples, hypothesisStepSamples)
        self.pauseFlushSilenceSamples = max(chunkerConfig.frameSamples, pauseFlushSilenceSamples)
        self.minimumPauseFlushDeltaSamples = max(chunkerConfig.frameSamples, minimumPauseFlushDeltaSamples)
        self.liveTaggerWindowMaxChars = max(1, liveTaggerWindowMaxChars)
        self.liveTaggerWindowHardMaxChars = max(self.liveTaggerWindowMaxChars, liveTaggerWindowHardMaxChars)
    }

    public static let defaultChunkerConfig = StreamingChunker.Config(
        minChunkDuration: 4.0,
        pauseDuration: 0.9,
        longPauseDuration: 2.0,
        softSplitStartDuration: 10.0,
        softPauseDuration: 0.35,
        maxChunkDuration: 14.0
    )

    /// Fast ~0.35s time-to-first-word & rolling-update profile for Parakeet (`v2`/`v3`/`Ultra`),
    /// leveraging FluidAudio's short-window `encoderLadder` and immediate pending-token flush (`isLastChunk: true`).
    public static let parakeet = LiveRollingConfig(
        chunkerConfig: defaultChunkerConfig,
        minimumHypothesisSamples: 5_600,        // 0.35 s
        minimumHypothesisSpeechSamples: 2_560,  // 0.16 s
        hypothesisStepSamples: 5_600,           // 0.35 s
        pauseFlushSilenceSamples: 3_200,        // 0.20 s
        minimumPauseFlushDeltaSamples: 1_600    // 0.10 s
    )

    /// Balanced rolling-tail profile for Cohere Transcribe 2.0 Nano (450M).
    public static let cohereNano = LiveRollingConfig(
        chunkerConfig: defaultChunkerConfig,
        minimumHypothesisSamples: 8_000,        // 0.50 s
        minimumHypothesisSpeechSamples: 3_840,  // 0.24 s
        hypothesisStepSamples: 11_200,          // 0.70 s
        pauseFlushSilenceSamples: 4_800,        // 0.30 s
        minimumPauseFlushDeltaSamples: 2_400    // 0.15 s
    )

    /// Conservative rolling-tail profile for Cohere Transcribe 2.0 (2B FP16) so GPU inference never falls behind.
    public static let cohere2B = LiveRollingConfig(
        chunkerConfig: defaultChunkerConfig,
        minimumHypothesisSamples: 12_800,       // 0.80 s
        minimumHypothesisSpeechSamples: 4_800,  // 0.30 s
        hypothesisStepSamples: 20_000,          // 1.25 s
        pauseFlushSilenceSamples: 6_400,        // 0.40 s
        minimumPauseFlushDeltaSamples: 3_200    // 0.20 s
    )

    public static func forSpeechModel(_ model: SpeechModel) -> LiveRollingConfig {
        switch model {
        case .parakeetV2, .parakeetV3, .parakeetUltra: .parakeet
        case .cohereTranscribe2Nano: .cohereNano
        case .cohereTranscribe2: .cohere2B
        }
    }
}

/// Low-latency rolling-tail live transcription session for both Parakeet and Cohere models.
///
/// Combines `StreamingChunker` (for bounded-memory pause commits across 30-minute dictations and full-accuracy
/// final chunk stitching) with a fast serialized rolling-tail hypothesis decoder that decodes the active
/// uncommitted audio (`<= 14 s`) every ~0.35 s on Parakeet via `AsrManager.transcribe` (`isLastChunk: true` +
/// short-window `encoderLadder`), cutting time-to-first-word from ~2.5–3.5 s down to ~0.4 s.
public final class LiveRollingTranscriptionSession: @unchecked Sendable {
    private enum WorkItem {
        case committed(AudioChunk)
        case hypothesis(samples: [Float], endSample: Int)
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private let config: LiveRollingConfig
        private var chunker: StreamingChunker
        private var pendingCommittedChunks: [AudioChunk] = []
        private var totalSamplesFed = 0
        private var hasDecodedCurrentTail = false
        private var lastHypothesisSampleCount = 0
        private var inputFinished = false
        private var cancelled = false
        private var committedCount = 0

        init(config: LiveRollingConfig) {
            self.config = config
            self.chunker = StreamingChunker(config: config.chunkerConfig)
        }

        /// Feeds 16 kHz mono samples and returns whether the worker should wake immediately.
        func append(_ samples: [Float]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !inputFinished, !cancelled, !samples.isEmpty else { return false }
            totalSamplesFed += samples.count
            let emitted = chunker.append(samples)
            if !emitted.isEmpty {
                pendingCommittedChunks.append(contentsOf: emitted)
                hasDecodedCurrentTail = false
                lastHypothesisSampleCount = totalSamplesFed
                return true
            }
            return shouldScheduleHypothesisLocked()
        }

        /// Flushes the final chunk on stop.
        func finishInput() {
            lock.lock()
            defer { lock.unlock() }
            guard !inputFinished else { return }
            inputFinished = true
            if !cancelled, let finalChunk = chunker.finish() {
                pendingCommittedChunks.append(finalChunk)
            }
        }

        func markCancelled() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            inputFinished = true
            pendingCommittedChunks.removeAll(keepingCapacity: false)
        }

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        var hasPendingCommitted: Bool {
            lock.withLock { !pendingCommittedChunks.isEmpty }
        }

        var isInputFinished: Bool {
            lock.withLock { inputFinished }
        }

        func incrementCommittedCount() {
            lock.withLock { committedCount += 1 }
        }

        var chunksTranscribed: Int {
            lock.withLock { committedCount }
        }

        /// Picks the next highest-priority work item (committed chunks always precede tentative hypotheses).
        func nextWorkItem() -> WorkItem? {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return nil }
            if !pendingCommittedChunks.isEmpty {
                return .committed(pendingCommittedChunks.removeFirst())
            }
            guard !inputFinished, shouldScheduleHypothesisLocked() else {
                return nil
            }
            let snapshot = chunker.snapshotPendingSamples()
            guard snapshot.count >= config.minimumHypothesisSamples else {
                return nil
            }
            hasDecodedCurrentTail = true
            lastHypothesisSampleCount = totalSamplesFed
            return .hypothesis(samples: snapshot, endSample: totalSamplesFed)
        }

        private func shouldScheduleHypothesisLocked() -> Bool {
            guard chunker.hasSpeechBuffered else { return false }
            guard chunker.bufferedSampleCount >= config.minimumHypothesisSamples else { return false }
            guard chunker.speechBufferedSampleCount >= config.minimumHypothesisSpeechSamples else { return false }

            // First hypothesis of the current tail fires immediately once minimum speech arrives.
            if !hasDecodedCurrentTail {
                return true
            }

            let speechEndSample = totalSamplesFed - chunker.trailingSilenceSampleCount
            // Once we have already decoded all speech plus the post-speech pause margin, stay idle during silence.
            if lastHypothesisSampleCount >= speechEndSample + config.pauseFlushSilenceSamples {
                return false
            }

            let delta = totalSamplesFed - lastHypothesisSampleCount
            if delta >= config.hypothesisStepSamples {
                return true
            }
            if chunker.trailingSilenceSampleCount >= config.pauseFlushSilenceSamples
                && delta >= config.minimumPauseFlushDeltaSamples {
                return true
            }
            return false
        }
    }

    private let state: State
    private let wakeContinuation: AsyncStream<Void>.Continuation
    private let workerTask: Task<StreamingTranscriptionResult, Error>

    public var chunksTranscribed: Int {
        state.chunksTranscribed
    }

    public init(
        config: LiveRollingConfig = .parakeet,
        dictionary: [DictionaryEntry] = [],
        preserveLeadingCase: Bool = false,
        refiner: LiveTranscriptRefiner,
        transcribe: @escaping @Sendable ([Float]) async throws -> String,
        onUpdate: @escaping @Sendable (LiveTranscriptUpdate) -> Void
    ) {
        let state = State(config: config)
        self.state = state

        let (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wakeContinuation = wakeContinuation

        let startedAt = Date()
        let minimumSamples = config.chunkerConfig.minimumFinalSamples

        self.workerTask = Task {
            var committedRaw = ""
            var frozenDisplay = ""
            var mutableWindowChunks: [TranscribedChunk] = []
            var mutableWindowDisplay = ""
            var committedChunks: [TranscribedChunk] = []
            var lastEmittedUpdate: LiveTranscriptUpdate?
            var loggedFirstHypothesis = false

            func joinFrozenAndWindow(_ frozen: String, _ window: String) -> String {
                if frozen.isEmpty { return window }
                if window.isEmpty { return frozen }
                return TranscriptStitcher.append(window, to: frozen)
            }

            func rawCharCount(_ chunks: [TranscribedChunk]) -> Int {
                guard !chunks.isEmpty else { return 0 }
                return chunks.reduce(0) { $0 + $1.text.count } + max(0, chunks.count - 1)
            }

            func firstCharCaseInsensitiveEqual(_ a: String.SubSequence, _ b: String) -> Bool {
                guard let firstA = a.first, let firstB = b.first else { return false }
                return String(firstA).lowercased() == String(firstB).lowercased() && a.dropFirst() == b.dropFirst()
            }

            func extractAlignedPrefix(windowDisplay: String, suffixDisplay: String) -> String? {
                if windowDisplay == suffixDisplay {
                    return ""
                }
                if windowDisplay.count == suffixDisplay.count,
                   firstCharCaseInsensitiveEqual(windowDisplay[...], suffixDisplay) {
                    return ""
                }
                guard windowDisplay.count > suffixDisplay.count else {
                    return nil
                }
                let cutIdx = windowDisplay.index(windowDisplay.endIndex, offsetBy: -suffixDisplay.count)
                guard windowDisplay[windowDisplay.index(before: cutIdx)].isWhitespace else {
                    return nil
                }
                let tailSlice = windowDisplay[cutIdx...]
                if tailSlice == suffixDisplay || firstCharCaseInsensitiveEqual(tailSlice, suffixDisplay) {
                    return String(windowDisplay[..<cutIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return nil
            }

            func splitUpdateParts(
                frozenDisplay: String,
                committedDisplay: String,
                windowWithTailDisplay: String,
                fullDisplay: String
            ) -> (committed: String, volatile: String) {
                if committedDisplay.isEmpty {
                    return ("", fullDisplay)
                }
                if fullDisplay == committedDisplay {
                    return (committedDisplay, "")
                }
                if fullDisplay.hasPrefix(committedDisplay) {
                    let tail = String(fullDisplay.dropFirst(committedDisplay.count))
                    if tail.first?.isWhitespace == true {
                        return (committedDisplay, tail.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                return (frozenDisplay, windowWithTailDisplay)
            }

            func publishIfChanged(committed: String, volatile: String, fullText: String, sampleCount: Int) {
                guard !state.isCancelled, !Task.isCancelled else { return }
                guard !fullText.isEmpty else { return }
                let update = LiveTranscriptUpdate(
                    committed: committed,
                    volatile: volatile,
                    fullText: fullText,
                    isFinal: false
                )
                guard update != lastEmittedUpdate else { return }
                lastEmittedUpdate = update
                if !loggedFirstHypothesis {
                    loggedFirstHypothesis = true
                    DiagnosticLog.log(
                        .pipeline,
                        "live first words in \(String(format: "%.2f", Date().timeIntervalSince(startedAt))) s · \(sampleCount) samples · \(update.fullText.count) chars"
                    )
                }
                onUpdate(update)
            }

            func drainWork() async throws {
                while !Task.isCancelled, !state.isCancelled, let work = state.nextWorkItem() {
                    switch work {
                    case .committed(let chunk):
                        guard chunk.samples.count >= minimumSamples else { continue }
                        let decodeStart = Date()
                        let segment = try await transcribe(chunk.samples)
                        try Task.checkCancellation()
                        state.incrementCommittedCount()
                        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            let previousSplitReason = committedChunks.last?.splitReason
                            let transcribedChunk = TranscribedChunk(text: trimmed, splitReason: chunk.splitReason)
                            committedChunks.append(transcribedChunk)
                            committedRaw = TranscriptStitcher.append(
                                trimmed,
                                to: committedRaw,
                                previousSplitReason: previousSplitReason,
                                dictionary: dictionary,
                                preserveLeadingCase: preserveLeadingCase
                            )
                            if !chunk.isFinal {
                                if !refiner.canRunLiveTagger(for: trimmed, languageContext: committedRaw) && mutableWindowChunks.isEmpty {
                                    if let refinedSegment = await refiner.refineSegment(trimmed, languageContext: committedRaw) {
                                        frozenDisplay = TranscriptStitcher.append(
                                            refinedSegment,
                                            to: frozenDisplay,
                                            previousSplitReason: previousSplitReason,
                                            dictionary: refiner.spellingEntries,
                                            preserveLeadingCase: preserveLeadingCase
                                        )
                                        publishIfChanged(
                                            committed: frozenDisplay,
                                            volatile: "",
                                            fullText: frozenDisplay,
                                            sampleCount: chunk.samples.count
                                        )
                                    }
                                } else {
                                    mutableWindowChunks.append(transcribedChunk)
                                    if var windowDisplay = await refiner.refineWindow(
                                        mutableWindowChunks,
                                        languageContext: committedRaw,
                                        preserveLeadingCase: preserveLeadingCase
                                    ) {
                                        while mutableWindowChunks.count >= 2 && rawCharCount(mutableWindowChunks) > config.liveTaggerWindowMaxChars {
                                            var evicted = false
                                            for splitIdx in 1..<mutableWindowChunks.count {
                                                let remaining = Array(mutableWindowChunks[splitIdx...])
                                                guard let remDisplay = await refiner.refineWindow(
                                                    remaining,
                                                    languageContext: committedRaw,
                                                    preserveLeadingCase: preserveLeadingCase
                                                ) else {
                                                    break
                                                }
                                                if let prefixToFreeze = extractAlignedPrefix(windowDisplay: windowDisplay, suffixDisplay: remDisplay) {
                                                    if !prefixToFreeze.isEmpty {
                                                        frozenDisplay = joinFrozenAndWindow(frozenDisplay, prefixToFreeze)
                                                    }
                                                    mutableWindowChunks = remaining
                                                    windowDisplay = remDisplay
                                                    evicted = true
                                                    break
                                                }
                                            }
                                            if !evicted {
                                                if rawCharCount(mutableWindowChunks) > config.liveTaggerWindowHardMaxChars {
                                                    frozenDisplay = joinFrozenAndWindow(frozenDisplay, windowDisplay)
                                                    mutableWindowChunks.removeAll()
                                                    windowDisplay = ""
                                                }
                                                break
                                            }
                                        }
                                        mutableWindowDisplay = windowDisplay
                                        let committedDisplay = joinFrozenAndWindow(frozenDisplay, mutableWindowDisplay)
                                        publishIfChanged(
                                            committed: committedDisplay,
                                            volatile: "",
                                            fullText: committedDisplay,
                                            sampleCount: chunk.samples.count
                                        )
                                    }
                                }
                            }
                        }
                        DiagnosticLog.log(
                            .pipeline,
                            "live committed chunk #\(chunk.index) (\(chunk.isFinal ? "final" : "live"), \(chunk.splitReason)) · \(chunk.samples.count) samples in \(String(format: "%.2f", Date().timeIntervalSince(decodeStart))) s · total \(committedRaw.count) chars"
                        )

                    case .hypothesis(let samples, _):
                        guard samples.count >= minimumSamples else { continue }
                        do {
                            let segment = try await transcribe(samples)
                            try Task.checkCancellation()
                            // If stop() or a chunk commit arrived while this tentative decode ran, skip emitting stale tail.
                            guard !state.isCancelled, !state.isInputFinished, !state.hasPendingCommitted else {
                                continue
                            }
                            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { continue }
                            let languageContext: String
                            if committedRaw.isEmpty {
                                languageContext = trimmed
                            } else if committedRaw.count <= 420 {
                                languageContext = committedRaw + " " + trimmed
                            } else {
                                languageContext = String(committedRaw.suffix(420)) + " " + trimmed
                            }
                            if !refiner.canRunLiveTagger(for: trimmed, languageContext: languageContext) && mutableWindowChunks.isEmpty {
                                guard let refinedTail = await refiner.refineSegment(trimmed, languageContext: languageContext) else {
                                    continue
                                }
                                let fullDisplay = TranscriptStitcher.append(
                                    refinedTail,
                                    to: frozenDisplay,
                                    previousSplitReason: committedChunks.last?.splitReason,
                                    dictionary: refiner.spellingEntries,
                                    preserveLeadingCase: preserveLeadingCase
                                )
                                publishIfChanged(
                                    committed: frozenDisplay,
                                    volatile: refinedTail,
                                    fullText: fullDisplay,
                                    sampleCount: samples.count
                                )
                            } else {
                                let hypothesisChunks = mutableWindowChunks + [TranscribedChunk(text: trimmed, splitReason: .final)]
                                guard let windowWithTail = await refiner.refineWindow(
                                    hypothesisChunks,
                                    languageContext: languageContext,
                                    preserveLeadingCase: preserveLeadingCase
                                ) else {
                                    continue
                                }
                                let committedDisplay = joinFrozenAndWindow(frozenDisplay, mutableWindowDisplay)
                                let fullDisplay = joinFrozenAndWindow(frozenDisplay, windowWithTail)
                                let parts = splitUpdateParts(
                                    frozenDisplay: frozenDisplay,
                                    committedDisplay: committedDisplay,
                                    windowWithTailDisplay: windowWithTail,
                                    fullDisplay: fullDisplay
                                )
                                publishIfChanged(
                                    committed: parts.committed,
                                    volatile: parts.volatile,
                                    fullText: fullDisplay,
                                    sampleCount: samples.count
                                )
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Never kill an active dictation on a transient tentative hypothesis error;
                            // committed/final transcription still runs cleanly.
                            DiagnosticLog.log(.pipeline, "live hypothesis decode skipped: \(DiagnosticLog.describe(error))")
                        }
                    }
                }
            }

            for await _ in wakeStream {
                try Task.checkCancellation()
                try await drainWork()
            }

            // Final drain after `finishInput()` closes `wakeStream`.
            try Task.checkCancellation()
            try await drainWork()
            return StreamingTranscriptionResult(text: committedRaw, chunks: committedChunks)
        }
    }

    /// Enqueues 16 kHz mono Float32 samples into the rolling live transcriber.
    public func enqueue(_ samples: [Float]) {
        if state.append(samples) {
            wakeContinuation.yield(())
        }
    }

    /// Flushes any remaining buffered audio as the final chunk and returns the complete stitched raw result + chunks.
    public func finishWithChunks() async throws -> StreamingTranscriptionResult {
        state.finishInput()
        wakeContinuation.yield(())
        wakeContinuation.finish()
        return try await workerTask.value
    }

    /// Stops immediately without emitting further updates.
    public func cancel() {
        state.markCancelled()
        wakeContinuation.finish()
        workerTask.cancel()
    }
}
