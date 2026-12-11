import XCTest
@testable import CorvanibCore

final class StreamingChunkerTests: XCTestCase {
    private let sampleRate = 16_000

    // MARK: - StreamingChunker VAD & Pause Segmentation

    func testPureSilenceProducesNoChunksAndStaysBounded() {
        var chunker = StreamingChunker()
        for _ in 0..<40 {
            let chunks = chunker.append(silence(seconds: 0.5))
            XCTAssertTrue(chunks.isEmpty)
        }
        XCTAssertEqual(chunker.emittedChunkCount, 0)
        XCTAssertLessThanOrEqual(chunker.bufferedSampleCount, Int(chunker.config.maxLeadingSilenceDuration * Double(sampleRate)) + chunker.config.frameSamples)
    }

    func testNaturalPauseEmitsChunkAndFlushesBuffer() {
        var chunker = StreamingChunker()
        // 5.5s speech (> 5.0s default minChunkDuration) -> no chunk yet
        let duringSpeech = chunker.append(speech(seconds: 5.5))
        XCTAssertTrue(duringSpeech.isEmpty)
        XCTAssertTrue(chunker.isSpeechActive)

        // 1.4s pause (> 1.25s default pauseDuration) -> emits chunk 0 and flushes buffer
        let afterPause = chunker.append(silence(seconds: 1.4))
        XCTAssertEqual(afterPause.count, 1)
        XCTAssertEqual(afterPause[0].index, 0)
        XCTAssertFalse(afterPause[0].isFinal)
        XCTAssertEqual(afterPause[0].splitReason, .pause)
        XCTAssertGreaterThanOrEqual(afterPause[0].samples.count, 5 * sampleRate)
        XCTAssertLessThan(afterPause[0].samples.count, Int(6.2 * Double(sampleRate)))

        // Buffer flushed down to pre-speech context
        XCTAssertLessThanOrEqual(chunker.bufferedSampleCount, Int(chunker.config.preSpeechPaddingDuration * Double(sampleRate)) + chunker.config.frameSamples)
    }

    func testMultipleUtterancesEmitOrderedChunksWithMonotonicOffsets() {
        var chunker = StreamingChunker()
        var emitted: [AudioChunk] = []

        for _ in 0..<3 {
            emitted.append(contentsOf: chunker.append(speech(seconds: 5.5)))
            emitted.append(contentsOf: chunker.append(silence(seconds: 1.4)))
        }
        // Final short tail (1.2s speech) without trailing pause
        emitted.append(contentsOf: chunker.append(speech(seconds: 1.2)))
        if let tail = chunker.finish() {
            emitted.append(tail)
        }

        XCTAssertEqual(emitted.count, 4)
        XCTAssertEqual(emitted.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(emitted.map(\.isFinal), [false, false, false, true])
        XCTAssertEqual(emitted.map(\.splitReason), [.pause, .pause, .pause, .final])
        for i in 1..<emitted.count {
            XCTAssertGreaterThan(emitted[i].startSampleOffset, emitted[i - 1].startSampleOffset)
        }
    }

    func testMidSentenceThinkingPauseDoesNotSplitChunkPrematurely() {
        var chunker = StreamingChunker()
        // Short opening phrase + 0.8s thinking pause (previously split at 2.0s / 0.65s!)
        XCTAssertTrue(chunker.append(speech(seconds: 2.5)).isEmpty)
        XCTAssertTrue(chunker.append(silence(seconds: 0.8)).isEmpty)
        // Continues speaking for another 3.0s, then another 1.0s thinking pause (< 1.25s)
        XCTAssertTrue(chunker.append(speech(seconds: 3.0)).isEmpty)
        XCTAssertTrue(chunker.append(silence(seconds: 1.0)).isEmpty)
        XCTAssertTrue(chunker.append(speech(seconds: 2.0)).isEmpty)

        // Genuine 1.4s end-of-thought pause emits a single cohesive chunk
        let emitted = chunker.append(silence(seconds: 1.4))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].splitReason, .pause)
        XCTAssertGreaterThan(emitted[0].samples.count, Int(8.5 * Double(sampleRate)))
    }

    func testBriefSpeechBelowMinChunkDurationWaitsUntilLongPauseOrFinish() {
        var chunker = StreamingChunker()
        // 1.5s speech + 1.5s pause -> speech region < 5.0s and pause < 3.0s longPauseDuration
        XCTAssertTrue(chunker.append(speech(seconds: 1.5)).isEmpty)
        XCTAssertTrue(chunker.append(silence(seconds: 1.5)).isEmpty)

        // Calling finish() flushes the short phrase cleanly
        let finalChunk = chunker.finish()
        XCTAssertNotNil(finalChunk)
        XCTAssertEqual(finalChunk?.isFinal, true)
        XCTAssertEqual(finalChunk?.splitReason, .final)
    }

    func testExtendedSilenceFlushesShortPhraseWithoutBufferingDeadSilence() {
        var chunker = StreamingChunker()
        XCTAssertTrue(chunker.append(speech(seconds: 1.5)).isEmpty)
        // 3.1s continuous silence (>= 3.0s longPauseDuration) flushes the short phrase cleanly
        let emitted = chunker.append(silence(seconds: 3.1))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].splitReason, .pause)
        // Excess trailing silence was trimmed down to ~0.20s
        XCTAssertLessThan(emitted[0].samples.count, Int(2.2 * Double(sampleRate)))
    }

    func testSoftSplitTriggersOnMicroPauseAfterThreshold() {
        var chunker = StreamingChunker()
        // 18.5s continuous speech (> 18s softSplitStartDuration)
        XCTAssertTrue(chunker.append(speech(seconds: 18.5)).isEmpty)
        // 0.30s brief breath is still below 0.45s softPauseDuration
        XCTAssertTrue(chunker.append(silence(seconds: 0.30)).isEmpty)
        XCTAssertTrue(chunker.append(speech(seconds: 0.5)).isEmpty)
        // 0.50s pause (> 0.45s softPauseDuration, < 1.25s normal pauseDuration) triggers soft split
        let emitted = chunker.append(silence(seconds: 0.50))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].splitReason, .softPause)
        XCTAssertGreaterThanOrEqual(emitted[0].samples.count, 19 * sampleRate)
    }

    func testContinuousSpeechWithoutPausesSplitsAtMaxChunkDurationPreferringQuietDip() {
        var chunker = StreamingChunker()
        var emitted: [AudioChunk] = []
        // 23.5s loud speech + 0.2s quiet dip (still above silence threshold, or brief dip) + 2.0s loud speech
        emitted.append(contentsOf: chunker.append(speech(seconds: 23.5, amplitude: 0.20)))
        emitted.append(contentsOf: chunker.append(speech(seconds: 0.2, amplitude: 0.03)))
        emitted.append(contentsOf: chunker.append(speech(seconds: 2.0, amplitude: 0.20)))

        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].splitReason, .maxDuration)
        // Split should have occurred around the 23.5-23.7s quiet dip rather than at the 25.0s hard end
        let splitSeconds = Double(emitted[0].samples.count) / Double(sampleRate)
        XCTAssertGreaterThanOrEqual(splitSeconds, 23.0)
        XCTAssertLessThanOrEqual(splitSeconds, 24.1)
        XCTAssertTrue(chunker.hasAlignedFrameEnergies)
    }

    func testFrameEnergiesStayAlignedAcrossMixedPauseSoftAndForcedSplits() {
        var chunker = StreamingChunker()
        let tapBlockSize = 1365

        func feed(_ signal: [Float]) -> [AudioChunk] {
            var out: [AudioChunk] = []
            var offset = 0
            while offset < signal.count {
                let end = min(signal.count, offset + tapBlockSize)
                out.append(contentsOf: chunker.append(Array(signal[offset..<end])))
                XCTAssertTrue(chunker.hasAlignedFrameEnergies, "frameEnergies drifted from analyzedUpTo")
                offset = end
            }
            return out
        }

        // 1. Leading silence + natural pause split
        let c1 = feed(silence(seconds: 2.2) + speech(seconds: 5.5) + silence(seconds: 1.4))
        XCTAssertEqual(c1.count, 1)
        XCTAssertEqual(c1[0].splitReason, .pause)

        // 2. Soft micro-pause split (>18s speech + 0.50s pause)
        let c2 = feed(speech(seconds: 18.5) + silence(seconds: 0.50))
        XCTAssertEqual(c2.count, 1)
        XCTAssertEqual(c2[0].splitReason, .softPause)

        // 3. Another natural pause split
        let c3 = feed(speech(seconds: 5.5) + silence(seconds: 1.4))
        XCTAssertEqual(c3.count, 1)
        XCTAssertEqual(c3[0].splitReason, .pause)

        // 4. Forced split at 25s with a clear quiet dip at 23.5s — verifies quiet-dip indexing is still exact!
        let c4 = feed(
            speech(seconds: 23.5, amplitude: 0.20)
            + speech(seconds: 0.25, amplitude: 0.025)
            + speech(seconds: 2.0, amplitude: 0.20)
        )
        XCTAssertEqual(c4.count, 1)
        XCTAssertEqual(c4[0].splitReason, .maxDuration)
        let forcedSplitSeconds = Double(c4[0].samples.count) / Double(sampleRate)
        XCTAssertGreaterThanOrEqual(forcedSplitSeconds, 23.2)
        XCTAssertLessThanOrEqual(forcedSplitSeconds, 24.4)
        XCTAssertTrue(chunker.hasAlignedFrameEnergies)
    }

    func testThirtyMinuteDictationKeepsMemoryStrictlyBounded() {
        var chunker = StreamingChunker()
        var emittedCount = 0
        var maxBuffered = 0
        let tapBlockSize = 1365 // ~85ms at 16 kHz, matching a 4096-frame 48 kHz tap

        // Simulate 30 minutes (1800s): 180 utterances of 8.5s speech + 1.5s pause
        let utterance = speech(seconds: 8.5) + silence(seconds: 1.5)
        for _ in 0..<180 {
            var offset = 0
            while offset < utterance.count {
                let end = min(utterance.count, offset + tapBlockSize)
                let slice = Array(utterance[offset..<end])
                let chunks = chunker.append(slice)
                emittedCount += chunks.count
                maxBuffered = max(maxBuffered, chunker.bufferedSampleCount)
                offset = end
            }
        }
        if chunker.finish() != nil { emittedCount += 1 }

        XCTAssertEqual(chunker.totalSamplesReceived, 30 * 60 * sampleRate)
        XCTAssertGreaterThanOrEqual(emittedCount, 175)
        // Memory stays bounded well below maxChunkSamples (25s), nowhere near the 5-min / 30-min total!
        XCTAssertLessThan(maxBuffered, Int(12.0 * Double(sampleRate)))
        XCTAssertEqual(chunker.bufferedSampleCount, 0)
    }

    func testFinishDropsAccidentalTapShorterThanMinimumSamples() {
        var chunker = StreamingChunker()
        _ = chunker.append(speech(seconds: 0.15)) // 2,400 samples < 4,800 minimum
        XCTAssertNil(chunker.finish())
    }

    func testFinishSuppressesTrailingSilenceAfterEmittedChunk() {
        var chunker = StreamingChunker()
        let first = chunker.append(speech(seconds: 5.5) + silence(seconds: 1.4))
        XCTAssertEqual(first.count, 1)
        // Extra 0.6s of dead silence before releasing key
        XCTAssertTrue(chunker.append(silence(seconds: 0.6)).isEmpty)
        XCTAssertNil(chunker.finish(), "Trailing silence after an emitted chunk must not trigger a spurious ASR call")
    }

    func testFinishPreservesQuietSubThresholdShortUtteranceWhenNoChunksEmitted() {
        var chunker = StreamingChunker()
        // Very quiet speech (amplitude 0.008 -> RMS ~0.0056, below 0.012 minSpeechRMS)
        let live = chunker.append(speech(seconds: 1.5, amplitude: 0.008))
        XCTAssertTrue(live.isEmpty)
        let tail = chunker.finish()
        XCTAssertNotNil(tail, "A quiet short dictation that never triggered VAD must still reach ASR on stop")
        XCTAssertEqual(tail?.samples.count, Int(1.5 * Double(sampleRate)))
    }

    func testZCRRejectsDCOffsetAndNyquistNoise() {
        var chunker = StreamingChunker()
        // Constant DC offset has high RMS (0.2) but ZCR = 0.0
        let dc = [Float](repeating: 0.2, count: 3 * sampleRate)
        XCTAssertTrue(chunker.append(dc).isEmpty)
        XCTAssertFalse(chunker.isSpeechActive)

        // Alternating +0.2 / -0.2 has ZCR = 1.0 (Nyquist hiss)
        let nyquist = (0..<(3 * sampleRate)).map { $0 % 2 == 0 ? Float(0.2) : Float(-0.2) }
        XCTAssertTrue(chunker.append(nyquist).isEmpty)
        XCTAssertFalse(chunker.isSpeechActive)
    }

    func testAdaptiveNoiseFloorTracksAmbientNoise() {
        var chunker = StreamingChunker()
        let initialFloor = chunker.noiseFloorRMS
        // Low-level constant ambient hum below speechOn threshold (RMS ~ 0.011 < 0.015)
        _ = chunker.append(speech(seconds: 3.0, frequency: 120, amplitude: 0.015))
        XCTAssertGreaterThan(chunker.noiseFloorRMS, initialFloor)

        // Quiet room brings noise floor back down
        let raisedFloor = chunker.noiseFloorRMS
        _ = chunker.append(silence(seconds: 3.0))
        XCTAssertLessThan(chunker.noiseFloorRMS, raisedFloor)
    }

    func testResetClearsAllChunkerState() {
        var chunker = StreamingChunker()
        _ = chunker.append(speech(seconds: 5.5) + silence(seconds: 1.4))
        XCTAssertEqual(chunker.emittedChunkCount, 1)
        chunker.reset()
        XCTAssertEqual(chunker.totalSamplesReceived, 0)
        XCTAssertEqual(chunker.emittedChunkCount, 0)
        XCTAssertEqual(chunker.bufferedSampleCount, 0)
        XCTAssertFalse(chunker.isSpeechActive)
    }

    // MARK: - TranscriptStitcher

    func testStitcherJoinsNormalSentencesCleanly() {
        XCTAssertEqual(
            TranscriptStitcher.join(["Hello world.", "How are you?", "I'm great."]),
            "Hello world. How are you? I'm great."
        )
    }

    func testStitcherTrimsWhitespaceAndSkipsEmptySegments() {
        XCTAssertEqual(
            TranscriptStitcher.join(["  ", "  First sentence. \n", "", "   ", "\tSecond sentence.  "]),
            "First sentence. Second sentence."
        )
    }

    func testStitcherHandlesPunctuationAndBracketBoundaries() {
        XCTAssertEqual(TranscriptStitcher.join(["Hello", ", world", "!"]), "Hello, world!")
        XCTAssertEqual(TranscriptStitcher.join(["Wait", "…", "really?"]), "Wait… really?")
        XCTAssertEqual(TranscriptStitcher.join(["See (", "details", ")"]), "See (details)")
        XCTAssertEqual(TranscriptStitcher.join(["well-", "tested"]), "well-tested")
        XCTAssertEqual(TranscriptStitcher.join(["it", "'s fine"]), "it's fine")
    }

    func testStitcherJoinsCJKWithoutAsciiSpacesAndSpacesMixedScript() {
        XCTAssertEqual(TranscriptStitcher.join(["今日は", "いい天気です。"]), "今日はいい天気です。")
        XCTAssertEqual(TranscriptStitcher.join(["こんにちは", "世界"]), "こんにちは世界")
        XCTAssertEqual(TranscriptStitcher.join(["今日は", "Swift", "を書く"]), "今日は Swift を書く")
    }

    func testStitchRawFixesCommaUnpunctuatedForcedAndDanglingChunkSeams() {
        let dictionary = [
            DictionaryEntry(heard: "", replacement: "Tailscale"),
            DictionaryEntry(heard: "", replacement: "Corvanib"),
        ]

        // 1. Comma / unpunctuated chunk seams lowercase artificial ASR sentence-initial capitalization
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "Now that we do chunking,", splitReason: .pause),
                TranscribedChunk(text: "Pauses cause capitalization issues.", splitReason: .final),
            ]),
            "Now that we do chunking, pauses cause capitalization issues."
        )
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "pauses cause", splitReason: .pause),
                TranscribedChunk(text: "Capitalization to appear randomly.", splitReason: .final),
            ]),
            "pauses cause capitalization to appear randomly."
        )

        // 2. Forced maxDuration splits strip artificial trailing periods and lowercase ordinary leading words
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "Now that we do chunking pauses cause.", splitReason: .maxDuration),
                TranscribedChunk(text: "Capitalization and punctuation in random places.", splitReason: .final),
            ]),
            "Now that we do chunking pauses cause capitalization and punctuation in random places."
        )

        // 3. Unambiguous dangling continuation words strip artificial trailing periods even on pause splits
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "We need to check the.", splitReason: .pause),
                TranscribedChunk(text: "Database logs tomorrow.", splitReason: .final),
            ]),
            "We need to check the database logs tomorrow."
        )
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "I stopped because.", splitReason: .pause),
                TranscribedChunk(text: "The build failed.", splitReason: .final),
            ]),
            "I stopped because the build failed."
        )

        // 4. Genuine pause-separated sentences remain punctuated in raw output (including strandable words like "will." / "is.")
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "I went to the store.", splitReason: .pause),
                TranscribedChunk(text: "Then I came home.", splitReason: .final),
            ]),
            "I went to the store. Then I came home."
        )
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "Yes, I will.", splitReason: .pause),
                TranscribedChunk(text: "Thanks for checking.", splitReason: .final),
            ]),
            "Yes, I will. Thanks for checking."
        )

        // 5. Preserves pronouns, acronyms, CamelCase, initialisms, and dictionary proper nouns
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "When we pause,", splitReason: .pause),
                TranscribedChunk(text: "I'm checking SwiftUI and", splitReason: .maxDuration),
                TranscribedChunk(text: "Tailscale over the.", splitReason: .pause),
                TranscribedChunk(text: "API in the U.S.", splitReason: .final),
            ], dictionary: dictionary),
            "When we pause, I'm checking SwiftUI and Tailscale over the API in the U.S."
        )

        // 6. Preserves leading capitalization when preserveLeadingCase is true (e.g. German nouns)
        XCTAssertEqual(
            TranscriptStitcher.stitchRaw([
                TranscribedChunk(text: "Ich denke,", splitReason: .pause),
                TranscribedChunk(text: "Pausen verursachen Probleme.", splitReason: .final),
            ], preserveLeadingCase: true),
            "Ich denke, Pausen verursachen Probleme."
        )
    }

    func testStitchForCleanupSoftensArtificialSentencePeriodsAndRecordsExactSeams() {
        let dictionary = [DictionaryEntry(heard: "", replacement: "Tailscale")]

        // Exact reported regression: mid-sentence pause caused bogus ". Capitalization"
        let midSentence = TranscriptStitcher.stitchForCleanup([
            TranscribedChunk(text: "Now that we do chunking pauses cause.", splitReason: .pause),
            TranscribedChunk(text: "Capitalization and punctuation to be added in strange and random places where it doesn't feel correct.", splitReason: .final),
        ])
        XCTAssertEqual(
            midSentence.text,
            "Now that we do chunking pauses cause capitalization and punctuation to be added in strange and random places where it doesn't feel correct."
        )
        XCTAssertEqual(midSentence.softenedSeamUTF16Offsets, [("Now that we do chunking pauses cause" as NSString).length])

        // Two real sentences: softened so Tagger/LLM can decide with full cross-chunk context
        let twoSentences = TranscriptStitcher.stitchForCleanup([
            TranscribedChunk(text: "We shipped the fix yesterday.", splitReason: .pause),
            TranscribedChunk(text: "Can you test it today?", splitReason: .final),
        ])
        XCTAssertEqual(twoSentences.text, "We shipped the fix yesterday can you test it today?")
        XCTAssertEqual(twoSentences.softenedSeamUTF16Offsets, [("We shipped the fix yesterday" as NSString).length])

        // Strong terminal punctuation (? / ! / …), ellipses, and abbreviations are preserved without softening
        let preserved = TranscriptStitcher.stitchForCleanup([
            TranscribedChunk(text: "Did you see Dr.", splitReason: .pause),
            TranscribedChunk(text: "Smith in the U.S.", splitReason: .pause),
            TranscribedChunk(text: "Wait...", splitReason: .pause),
            TranscribedChunk(text: "Really?", splitReason: .pause),
            TranscribedChunk(text: "Yes!", splitReason: .pause),
            TranscribedChunk(text: "Tailscale worked.", splitReason: .final),
        ], dictionary: dictionary)
        XCTAssertEqual(preserved.text, "Did you see Dr. Smith in the U.S. Wait... Really? Yes! Tailscale worked.")
        XCTAssertTrue(preserved.softenedSeamUTF16Offsets.isEmpty)

        // First-person pronoun and dictionary terms keep their capitalization even when period is stripped
        let keptCase = TranscriptStitcher.stitchForCleanup([
            TranscribedChunk(text: "Yesterday morning.", splitReason: .pause),
            TranscribedChunk(text: "I tested.", splitReason: .pause),
            TranscribedChunk(text: "Tailscale locally.", splitReason: .final),
        ], dictionary: dictionary)
        XCTAssertEqual(keptCase.text, "Yesterday morning I tested Tailscale locally.")
        XCTAssertEqual(
            keptCase.softenedSeamUTF16Offsets,
            [
                ("Yesterday morning" as NSString).length,
                ("Yesterday morning I tested" as NSString).length,
            ]
        )
    }

    func testDictionaryReplacerMapsUTF16SeamOffsetsAcrossReplacements() {
        let entries = [
            DictionaryEntry(heard: "tail scale", replacement: "Tailscale"),
            DictionaryEntry(heard: "buddy and lola", replacement: "Buddy & Lola"),
        ]
        // Replacement before seam shifts seam left by 1 UTF-16 unit
        let beforeText = "check tail scale pauses cause capitalization"
        let beforeSeam = ("check tail scale pauses cause" as NSString).length
        let res1 = DictionaryReplacer.applyMappingOffsets(beforeText, entries: entries, fuzzyMatching: false, utf16Offsets: [beforeSeam])
        XCTAssertEqual(res1.text, "check Tailscale pauses cause capitalization")
        XCTAssertEqual(res1.utf16Offsets, [("check Tailscale pauses cause" as NSString).length])

        // Replacement straddling seam anchors seam at end of replacement
        let spanText = "ask buddy and lola today"
        let spanSeam = ("ask buddy and" as NSString).length
        let res2 = DictionaryReplacer.applyMappingOffsets(spanText, entries: entries, fuzzyMatching: false, utf16Offsets: [spanSeam])
        XCTAssertEqual(res2.text, "ask Buddy & Lola today")
        XCTAssertEqual(res2.utf16Offsets, [("ask Buddy & Lola" as NSString).length])
    }

    func testPipelineMultiChunkCleanupPassesSoftenedSeamInputAndFallsBackToRawOnFailure() async throws {
        final class RecordingTidier: TextTidying, @unchecked Sendable {
            private let lock = NSLock()
            var receivedText: String?
            var receivedSeamOffsets: [Int]?
            var shouldFail = false

            func prepare() async throws {}
            func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
                try await tidy(text, dictionary: dictionary, level: level, chunkSeamUTF16Offsets: [])
            }
            func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int]) async throws -> String {
                let fail = lock.withLock {
                    receivedText = text
                    receivedSeamOffsets = chunkSeamUTF16Offsets
                    return shouldFail
                }
                if fail { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]) }
                return "Now that we do chunking, pauses cause capitalization and punctuation."
            }
        }

        let tidier = RecordingTidier()
        let pipeline = DictationPipeline(routingTidier: tidier, cleanupModel: .corvanibTagger68M)
        let chunks = [
            TranscribedChunk(text: "Now that we do chunking pauses cause.", splitReason: .pause),
            TranscribedChunk(text: "Capitalization and punctuation.", splitReason: .final),
        ]
        let raw = TranscriptStitcher.stitchRaw(chunks)
        XCTAssertEqual(raw, "Now that we do chunking pauses cause. Capitalization and punctuation.")

        let success = try await pipeline.runCleanupPass(
            corrected: raw,
            chunks: chunks,
            entries: [],
            effectiveCohereMode: .verbatim
        )
        XCTAssertNil(success.failure)
        XCTAssertEqual(success.final, "Now that we do chunking, pauses cause capitalization and punctuation.")
        XCTAssertEqual(tidier.receivedText, "Now that we do chunking pauses cause capitalization and punctuation.")
        XCTAssertEqual(tidier.receivedSeamOffsets, [("Now that we do chunking pauses cause" as NSString).length])

        // When clean-up fails, fallback must be the raw-stitched text (not the softened cleanup input)
        tidier.shouldFail = true
        let failed = try await pipeline.runCleanupPass(
            corrected: raw,
            chunks: chunks,
            entries: [],
            effectiveCohereMode: .verbatim
        )
        XCTAssertNotNil(failed.failure)
        XCTAssertEqual(failed.final, raw)
    }

    // MARK: - StreamingTranscriptionSession

    func testSessionTranscribesChunksInOrderAndPublishesIncrementalPartials() async throws {
        let partials = ThreadSafeArray<String>()
        let session = StreamingTranscriptionSession(
            minimumSamples: 4_800,
            transcribe: { samples in
                // Encode chunk identity via first sample value
                let id = Int((samples.first ?? 0).rounded())
                switch id {
                case 1: return "First phrase."
                case 2: return "Second phrase."
                case 3: return "Final tail."
                default: return ""
                }
            },
            onPartialTranscript: { text in
                partials.append(text)
            }
        )

        session.enqueue(AudioChunk(index: 0, samples: [Float](repeating: 1, count: 8_000), startSampleOffset: 0, isFinal: false))
        session.enqueue(AudioChunk(index: 1, samples: [Float](repeating: 2, count: 8_000), startSampleOffset: 8_000, isFinal: false))
        session.enqueue(AudioChunk(index: 2, samples: [Float](repeating: 3, count: 8_000), startSampleOffset: 16_000, isFinal: true))

        let final = try await session.finish()
        XCTAssertEqual(final, "First phrase. Second phrase. Final tail.")
        XCTAssertEqual(session.chunksTranscribed, 3)
        XCTAssertEqual(partials.snapshot(), [
            "First phrase.",
            "First phrase. Second phrase.",
            "First phrase. Second phrase. Final tail."
        ])
    }

    func testSessionCompletesEarlierChunksBeforeStopSoOnlyTailRunsAtFinish() async throws {
        let firstChunkDone = expectation(description: "chunk 0 transcribed in background before stop")
        let transcribedIndices = ThreadSafeArray<Int>()

        let session = StreamingTranscriptionSession(
            minimumSamples: 4_800,
            transcribe: { samples in
                let id = Int((samples.first ?? 0).rounded())
                transcribedIndices.append(id)
                if id == 0 { firstChunkDone.fulfill() }
                return id == 0 ? "Earlier sentence." : "Tail sentence."
            },
            onPartialTranscript: { _ in }
        )

        // Chunk 0 arrives during recording and transcribes while user is still talking
        session.enqueue(AudioChunk(index: 0, samples: [Float](repeating: 0, count: 8_000), startSampleOffset: 0, isFinal: false))
        await fulfillment(of: [firstChunkDone], timeout: 2.0)
        XCTAssertEqual(transcribedIndices.snapshot(), [0])

        // On stop, only the tail chunk is enqueued
        session.enqueue(AudioChunk(index: 1, samples: [Float](repeating: 1, count: 8_000), startSampleOffset: 8_000, isFinal: true))
        let result = try await session.finish()
        XCTAssertEqual(result, "Earlier sentence. Tail sentence.")
        XCTAssertEqual(transcribedIndices.snapshot(), [0, 1])
    }

    func testSessionSkipsSubMinimumChunks() async throws {
        let session = StreamingTranscriptionSession(
            minimumSamples: 4_800,
            transcribe: { _ in "should not run" },
            onPartialTranscript: { _ in XCTFail("should not emit partial for skipped chunk") }
        )
        session.enqueue(AudioChunk(index: 0, samples: [Float](repeating: 0.1, count: 2_000), startSampleOffset: 0, isFinal: true))
        let result = try await session.finish()
        XCTAssertEqual(result, "")
        XCTAssertEqual(session.chunksTranscribed, 0)
    }

    func testSessionPropagatesTranscriptionError() async {
        struct BoomError: Error {}
        let session = StreamingTranscriptionSession(
            minimumSamples: 4_800,
            transcribe: { _ in throw BoomError() },
            onPartialTranscript: { _ in }
        )
        session.enqueue(AudioChunk(index: 0, samples: [Float](repeating: 0.1, count: 8_000), startSampleOffset: 0, isFinal: true))
        do {
            _ = try await session.finish()
            XCTFail("Expected BoomError")
        } catch is BoomError {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSessionCancellationStopsWorkerCleanly() async {
        let started = expectation(description: "worker started")
        let session = StreamingTranscriptionSession(
            minimumSamples: 4_800,
            transcribe: { _ in
                started.fulfill()
                try await Task.sleep(for: .seconds(10))
                return "never"
            },
            onPartialTranscript: { _ in }
        )
        session.enqueue(AudioChunk(index: 0, samples: [Float](repeating: 0.1, count: 8_000), startSampleOffset: 0, isFinal: false))
        await fulfillment(of: [started], timeout: 2.0)
        session.cancel()

        do {
            _ = try await session.finish()
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    // MARK: - DictationPipeline Streaming & Voice Isolation Settings

    func testPipelineStreamingDurationLimitAndPartialStreamInitialValue() async {
        XCTAssertEqual(DictationPipeline.streamingMaximumDuration, 1_800)
        XCTAssertEqual(PipelineRules.maximumSamples(streaming: true), 30 * 60 * 16_000)
        XCTAssertEqual(PipelineRules.maximumSamples(streaming: false), 5 * 60 * 16_000)

        let pipeline = DictationPipeline(cleanupEnabled: false)
        let defaultLimit = await pipeline.activeMaximumDuration
        XCTAssertEqual(defaultLimit, 1_800)

        await pipeline.setStreamingEnabled(false)
        let nonStreamingLimit = await pipeline.activeMaximumDuration
        XCTAssertEqual(nonStreamingLimit, 300)

        await pipeline.setVoiceIsolationEnabled(true)

        let stream = await pipeline.partialTranscriptStream
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial, "")
    }

    // MARK: - Helpers

    private func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(sampleRate)))
    }

    private func speech(seconds: Double, frequency: Float = 440, amplitude: Float = 0.15) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        return (0..<count).map { i in
            let t = Float(i) / Float(sampleRate)
            // Two harmonics so ZCR and RMS resemble voiced speech
            return amplitude * (0.75 * sin(2 * Float.pi * frequency * t) + 0.25 * sin(2 * Float.pi * (frequency * 2.3) * t))
        }
    }
}

private final class ThreadSafeArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []
    func append(_ item: Element) { lock.withLock { items.append(item) } }
    func snapshot() -> [Element] { lock.withLock { items } }
}
