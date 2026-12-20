import XCTest
@testable import CorvanibCore

private struct NoOpTidier: TextTidying {
    func prepare() async throws {}
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
}

final class SpeakerAlignerTests: XCTestCase {
    // MARK: - Helpers

    /// Builds a timeline from per-interval speaker probabilities (10 ms frames, 8 speakers).
    private func makeTimeline(
        durationSeconds: TimeInterval,
        numSpeakers: Int = 8,
        activity: [(start: TimeInterval, end: TimeInterval, speaker: Int, probability: Float)]
    ) -> DiarizationTimeline {
        var timeline = DiarizationTimeline(numSpeakers: numSpeakers, frameSeconds: 0.01)
        let totalFrames = Int((durationSeconds / 0.01).rounded())
        var probs = [Float](repeating: 0, count: totalFrames * numSpeakers)
        for span in activity {
            let lo = max(0, Int((span.start / 0.01).rounded()))
            let hi = min(totalFrames, Int((span.end / 0.01).rounded()))
            guard lo < hi, span.speaker >= 0, span.speaker < numSpeakers else { continue }
            for f in lo..<hi {
                probs[f * numSpeakers + span.speaker] = span.probability
            }
        }
        timeline.append(probabilities: probs, frameCount: totalFrames)
        return timeline
    }

    // MARK: - DiarizationTimeline

    func testTimelineQuantizationClampingAndCompactFootprint() {
        var timeline = DiarizationTimeline(numSpeakers: 8, frameSeconds: 0.01)
        // 3 frames x 8 speakers, including out-of-range and NaN values.
        var probs = [Float](repeating: 0, count: 3 * 8)
        probs[0 * 8 + 0] = 0.0
        probs[0 * 8 + 1] = 0.5
        probs[0 * 8 + 2] = 1.0
        probs[0 * 8 + 3] = 1.5     // clamps to 1.0
        probs[0 * 8 + 4] = -0.25   // clamps to 0.0
        probs[0 * 8 + 5] = .nan    // clamps to 0.0
        probs[1 * 8 + 2] = 0.75
        probs[2 * 8 + 7] = 0.25

        timeline.append(probabilities: probs, frameCount: 3)

        XCTAssertEqual(timeline.frameCount, 3)
        XCTAssertEqual(timeline.coveredDurationSeconds, 0.03, accuracy: 1e-9)
        XCTAssertEqual(timeline.storageBytes, 24, "8 bytes per 10 ms frame (~2.88 MB/hour)")

        XCTAssertEqual(timeline.probability(frame: 0, speaker: 0), 0.0, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 0, speaker: 1), 0.5, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 0, speaker: 2), 1.0, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 0, speaker: 3), 1.0, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 0, speaker: 4), 0.0, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 0, speaker: 5), 0.0, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 1, speaker: 2), 0.75, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 2, speaker: 7), 0.25, accuracy: 0.005)
        XCTAssertEqual(timeline.probability(frame: 99, speaker: 0), 0.0)
    }

    func testTimelineDominantSpeakerAndThreshold() {
        let timeline = makeTimeline(durationSeconds: 3.0, activity: [
            (0.0, 1.0, 0, 0.85),
            (0.0, 1.0, 1, 0.20),
            (1.0, 2.0, 1, 0.30), // below default 0.35 threshold
            (2.0, 3.0, 2, 0.90),
        ])

        XCTAssertEqual(timeline.dominantSpeaker(from: 0.0, to: 1.0), 0)
        XCTAssertNil(timeline.dominantSpeaker(from: 1.0, to: 2.0, threshold: 0.35))
        XCTAssertEqual(timeline.dominantSpeaker(from: 1.0, to: 2.0, threshold: 0.25), 1)
        XCTAssertEqual(timeline.dominantSpeaker(from: 2.0, to: 3.0), 2)
        XCTAssertNil(timeline.dominantSpeaker(from: 4.0, to: 5.0))
    }

    func testTimelineNearestSpeakerRespectsDistanceAndThreshold() {
        let timeline = makeTimeline(durationSeconds: 4.0, activity: [
            (0.2, 0.6, 0, 0.85),
            (2.5, 3.0, 3, 0.90),
        ])

        // 0.3 s past speaker 0's end is within 0.5 s fallback window.
        XCTAssertEqual(timeline.nearestSpeaker(around: 0.9, maxDistance: 0.5), 0)
        // 1.5 s is > 0.5 s away from both active spans.
        XCTAssertNil(timeline.nearestSpeaker(around: 1.5, maxDistance: 0.5))
        // 0.2 s before speaker 3's start resolves to speaker 3.
        XCTAssertEqual(timeline.nearestSpeaker(around: 2.3, maxDistance: 0.5), 3)
    }

    func testTimelineSegmentsBridgesShortGapsAndFiltersShortBlips() {
        let timeline = makeTimeline(durationSeconds: 5.0, activity: [
            // Speaker 0: 0.20-1.00, 0.30 s gap (<= 0.40 merge), 1.30-2.00 -> merges to 0.20-2.00
            (0.20, 1.00, 0, 0.80),
            (1.30, 2.00, 0, 0.85),
            // Speaker 0: isolated 0.15 s blip (< 0.25 minDuration) -> dropped
            (3.00, 3.15, 0, 0.90),
            // Speaker 1: 2.20-3.50 -> kept
            (2.20, 3.50, 1, 0.75),
            // Speaker 1: 4.10-4.60 (0.60 s gap > 0.40) -> separate span
            (4.10, 4.60, 1, 0.80),
        ])

        let spans = timeline.segments(
            from: 0.0,
            to: 5.0,
            threshold: 0.45,
            minDurationSeconds: 0.25,
            mergeGapSeconds: 0.4
        )

        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].speakerIndex, 0)
        XCTAssertEqual(spans[0].startSeconds, 0.20, accuracy: 0.011)
        XCTAssertEqual(spans[0].endSeconds, 2.00, accuracy: 0.011)

        XCTAssertEqual(spans[1].speakerIndex, 1)
        XCTAssertEqual(spans[1].startSeconds, 2.20, accuracy: 0.011)
        XCTAssertEqual(spans[1].endSeconds, 3.50, accuracy: 0.011)

        XCTAssertEqual(spans[2].speakerIndex, 1)
        XCTAssertEqual(spans[2].startSeconds, 4.10, accuracy: 0.011)
        XCTAssertEqual(spans[2].endSeconds, 4.60, accuracy: 0.011)
    }

    // MARK: - Word-Level Alignment & Hysteresis

    func testAlignWordsSplitsMultiSpeakerChunkAtWordBoundaries() {
        // Chunk starts at 10.0 s in the meeting.
        let timeline = makeTimeline(durationSeconds: 16.0, activity: [
            (10.0, 12.2, 0, 0.90),
            (12.2, 15.0, 1, 0.92),
        ])

        let words: [TimedWord] = [
            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.5),
            TimedWord(word: "ship", startTime: 0.5, endTime: 1.0),
            TimedWord(word: "today.", startTime: 1.0, endTime: 1.8),
            TimedWord(word: "Sounds", startTime: 2.3, endTime: 2.9),
            TimedWord(word: "great", startTime: 2.9, endTime: 3.5),
            TimedWord(word: "to", startTime: 3.5, endTime: 3.8),
            TimedWord(word: "me.", startTime: 3.8, endTime: 4.4),
        ]

        let turns = SpeakerAligner.alignWords(words, chunkStartSeconds: 10.0, timeline: timeline)

        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].speaker, .remote(0))
        XCTAssertEqual(turns[0].text, "Let's ship today.")
        XCTAssertEqual(turns[0].startSeconds, 10.1, accuracy: 0.001)
        XCTAssertEqual(turns[0].endSeconds, 11.8, accuracy: 0.001)
        XCTAssertFalse(turns[0].isTentative)

        XCTAssertEqual(turns[1].speaker, .remote(1))
        XCTAssertEqual(turns[1].text, "Sounds great to me.")
        XCTAssertEqual(turns[1].startSeconds, 12.3, accuracy: 0.001)
        XCTAssertEqual(turns[1].endSeconds, 14.4, accuracy: 0.001)
        XCTAssertFalse(turns[1].isTentative)
    }

    func testAlignWordsSmoothsSingleWordSandwichedBlip() {
        // Speaker 0 speaks throughout, except a 1-word diarization flicker to speaker 1 on word #3.
        let timeline = makeTimeline(durationSeconds: 5.0, activity: [
            (0.0, 1.5, 0, 0.88),
            (1.5, 2.0, 1, 0.70), // single-word blip
            (2.0, 4.5, 0, 0.90),
        ])

        let words: [TimedWord] = [
            TimedWord(word: "We", startTime: 0.1, endTime: 0.6),
            TimedWord(word: "should", startTime: 0.7, endTime: 1.4),
            TimedWord(word: "definitely", startTime: 1.5, endTime: 2.0),
            TimedWord(word: "test", startTime: 2.1, endTime: 2.8),
            TimedWord(word: "this.", startTime: 2.9, endTime: 3.6),
        ]

        let smoothed = SpeakerAligner.alignWords(words, chunkStartSeconds: 0.0, timeline: timeline, hysteresisMinWords: 2)
        XCTAssertEqual(smoothed.count, 1)
        XCTAssertEqual(smoothed[0].speaker, .remote(0))
        XCTAssertEqual(smoothed[0].text, "We should definitely test this.")

        // With hysteresis disabled (minWords = 1), the blip produces 3 turns.
        let unsmoothed = SpeakerAligner.alignWords(words, chunkStartSeconds: 0.0, timeline: timeline, hysteresisMinWords: 1)
        XCTAssertEqual(unsmoothed.count, 3)
        XCTAssertEqual(unsmoothed.map(\.speaker), [.remote(0), .remote(1), .remote(0)])
    }

    func testAlignWordsPreservesTwoWordInterjection() {
        let timeline = makeTimeline(durationSeconds: 5.0, activity: [
            (0.0, 1.5, 0, 0.90),
            (1.5, 2.7, 1, 0.90), // 2-word interjection meets hysteresisMinWords = 2
            (2.7, 4.5, 0, 0.90),
        ])

        let words: [TimedWord] = [
            TimedWord(word: "The", startTime: 0.1, endTime: 0.6),
            TimedWord(word: "build", startTime: 0.7, endTime: 1.4),
            TimedWord(word: "Oh", startTime: 1.5, endTime: 2.0),
            TimedWord(word: "nice!", startTime: 2.1, endTime: 2.6),
            TimedWord(word: "passed", startTime: 2.8, endTime: 3.5),
            TimedWord(word: "cleanly.", startTime: 3.6, endTime: 4.3),
        ]

        let turns = SpeakerAligner.alignWords(words, chunkStartSeconds: 0.0, timeline: timeline, hysteresisMinWords: 2)
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns.map(\.speaker), [.remote(0), .remote(1), .remote(0)])
        XCTAssertEqual(turns.map(\.text), ["The build", "Oh nice!", "passed cleanly."])
    }

    func testAlignWordsFallsBackToNearestAndLastActiveSpeaker() {
        // Only a short burst of speaker 2 at 0.5-1.0 s; later words are in low-confidence silence.
        let timeline = makeTimeline(durationSeconds: 4.0, activity: [
            (0.5, 1.0, 2, 0.85),
        ])

        let words: [TimedWord] = [
            TimedWord(word: "Hello", startTime: 0.1, endTime: 0.4), // nearest within 0.5 s -> speaker 2
            TimedWord(word: "there", startTime: 0.5, endTime: 1.0), // dominant -> speaker 2
            TimedWord(word: "everyone.", startTime: 2.5, endTime: 3.2), // >0.5 s away -> last active (2)
        ]

        let turns = SpeakerAligner.alignWords(words, chunkStartSeconds: 0.0, timeline: timeline)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].speaker, .remote(2))
        XCTAssertEqual(turns[0].text, "Hello there everyone.")
    }

    // MARK: - Retroactive Pending Chunk Resolution

    func testResolveReadyChunksWaitsForLookaheadThenResolvesRetroactively() {
        let chunk1 = PendingRemoteChunk(
            chunkStartSeconds: 0.0,
            chunkEndSeconds: 2.5,
            text: "First chunk here.",
            words: [
                TimedWord(word: "First", startTime: 0.2, endTime: 0.8),
                TimedWord(word: "chunk", startTime: 0.9, endTime: 1.5),
                TimedWord(word: "here.", startTime: 1.6, endTime: 2.4),
            ]
        )
        let chunk2 = PendingRemoteChunk(
            chunkStartSeconds: 3.0,
            chunkEndSeconds: 5.5,
            text: "Second chunk arrives.",
            words: [
                TimedWord(word: "Second", startTime: 0.2, endTime: 0.9),
                TimedWord(word: "chunk", startTime: 1.0, endTime: 1.6),
                TimedWord(word: "arrives.", startTime: 1.7, endTime: 2.4),
            ]
        )

        // Initially Nemotron 3 has only decoded 1.0 s (still inside 2.88 s lookahead).
        let timelineEarly = makeTimeline(durationSeconds: 1.0, activity: [(0.0, 1.0, 0, 0.9)])
        let pass1 = SpeakerAligner.resolveReadyChunks([chunk1, chunk2], timeline: timelineEarly)
        XCTAssertTrue(pass1.resolvedTurns.isEmpty)
        XCTAssertEqual(pass1.remainingPending.count, 2)
        XCTAssertEqual(pass1.tentativeTurns.map(\.isTentative), [true, true])
        XCTAssertEqual(pass1.tentativeTurns.map(\.speaker), [.pendingRemote, .pendingRemote])

        // Timeline advances to 3.2 s: chunk1 (ends at 2.5 s) resolves; chunk2 (ends at 5.5 s) remains pending.
        let timelineMid = makeTimeline(durationSeconds: 3.2, activity: [
            (0.0, 2.6, 0, 0.92),
            (2.8, 3.2, 1, 0.88),
        ])
        let pass2 = SpeakerAligner.resolveReadyChunks(pass1.remainingPending, timeline: timelineMid)
        XCTAssertEqual(pass2.resolvedTurns.count, 1)
        XCTAssertEqual(pass2.resolvedTurns[0].speaker, .remote(0))
        XCTAssertEqual(pass2.resolvedTurns[0].text, "First chunk here.")
        XCTAssertFalse(pass2.resolvedTurns[0].isTentative)
        XCTAssertEqual(pass2.remainingPending, [chunk2])

        // Timeline advances to 6.0 s: chunk2 resolves to speaker 1.
        let timelineFull = makeTimeline(durationSeconds: 6.0, activity: [
            (0.0, 2.6, 0, 0.92),
            (2.8, 5.8, 1, 0.90),
        ])
        let pass3 = SpeakerAligner.resolveReadyChunks(pass2.remainingPending, timeline: timelineFull)
        XCTAssertEqual(pass3.resolvedTurns.count, 1)
        XCTAssertEqual(pass3.resolvedTurns[0].speaker, .remote(1))
        XCTAssertEqual(pass3.resolvedTurns[0].text, "Second chunk arrives.")
        XCTAssertTrue(pass3.remainingPending.isEmpty)
    }

    func testResolveReadyChunksHandlesCohereTextOnlyAndForceFinalize() {
        let cohereChunk = PendingRemoteChunk(
            chunkStartSeconds: 1.0,
            chunkEndSeconds: 4.0,
            text: "Cohere text without word timings.",
            words: []
        )
        // Timeline stops slightly short at 3.95 s (e.g. final stream trim).
        let finalTimeline = makeTimeline(durationSeconds: 3.95, activity: [(1.0, 3.95, 2, 0.85)])

        let livePass = SpeakerAligner.resolveReadyChunks([cohereChunk], timeline: finalTimeline)
        XCTAssertTrue(livePass.resolvedTurns.isEmpty)
        XCTAssertEqual(livePass.remainingPending.count, 1)

        let forcedPass = SpeakerAligner.resolveReadyChunks([cohereChunk], timeline: finalTimeline, forceFinalize: true)
        XCTAssertEqual(forcedPass.resolvedTurns.count, 1)
        XCTAssertEqual(forcedPass.resolvedTurns[0].speaker, .remote(2))
        XCTAssertEqual(forcedPass.resolvedTurns[0].text, "Cohere text without word timings.")
        XCTAssertTrue(forcedPass.remainingPending.isEmpty)
    }

    // MARK: - Turn Coalescing

    func testMergeTurnsOrdersChronologicallyAndCoalescesSameSpeakerWithinFourSeconds() {
        let firstID = UUID()
        let turns: [AlignedTurn] = [
            // Out of order intentionally.
            AlignedTurn(speaker: .remote(0), startSeconds: 12.0, endSeconds: 15.0, text: "Sounds good."),
            AlignedTurn(id: firstID, speaker: .you, startSeconds: 0.0, endSeconds: 3.0, text: "Hey everyone."),
            AlignedTurn(speaker: .you, startSeconds: 6.5, endSeconds: 9.0, text: "Let's get started."), // gap 3.5 s <= 4.0 s -> merge
            AlignedTurn(speaker: .remote(0), startSeconds: 16.0, endSeconds: 18.0, text: "Ready here."), // gap 1.0 s <= 4.0 s -> merge
            AlignedTurn(speaker: .remote(0), startSeconds: 23.0, endSeconds: 25.0, text: "One more thing."), // gap 5.0 s > 4.0 s -> new turn
        ]

        let merged = SpeakerAligner.mergeTurns(turns, maxGapSeconds: 4.0)

        XCTAssertEqual(merged.count, 3)

        XCTAssertEqual(merged[0].id, firstID, "merging preserves the leading turn's stable ID")
        XCTAssertEqual(merged[0].speaker, .you)
        XCTAssertEqual(merged[0].startSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(merged[0].endSeconds, 9.0, accuracy: 0.001)
        XCTAssertEqual(merged[0].text, "Hey everyone. Let's get started.")

        XCTAssertEqual(merged[1].speaker, .remote(0))
        XCTAssertEqual(merged[1].startSeconds, 12.0, accuracy: 0.001)
        XCTAssertEqual(merged[1].endSeconds, 18.0, accuracy: 0.001)
        XCTAssertEqual(merged[1].text, "Sounds good. Ready here.")

        XCTAssertEqual(merged[2].speaker, .remote(0))
        XCTAssertEqual(merged[2].startSeconds, 23.0, accuracy: 0.001)
        XCTAssertEqual(merged[2].endSeconds, 25.0, accuracy: 0.001)
        XCTAssertEqual(merged[2].text, "One more thing.")
    }

    func testMergeTurnsDoesNotMergeAcrossInterveningSpeakerOrTentativeTurns() {
        let turns: [AlignedTurn] = [
            AlignedTurn(speaker: .you, startSeconds: 0.0, endSeconds: 2.0, text: "First part."),
            AlignedTurn(speaker: .remote(1), startSeconds: 2.5, endSeconds: 3.0, text: "Right."),
            AlignedTurn(speaker: .you, startSeconds: 3.5, endSeconds: 5.0, text: "Second part."),
            AlignedTurn(speaker: .remote(0), startSeconds: 6.0, endSeconds: 7.0, text: "Confirmed."),
            AlignedTurn(speaker: .remote(0), startSeconds: 7.5, endSeconds: 8.5, text: "Still pending.", isTentative: true),
        ]

        let merged = SpeakerAligner.mergeTurns(turns, maxGapSeconds: 4.0)
        XCTAssertEqual(merged.count, 5)
        XCTAssertEqual(merged.map(\.text), ["First part.", "Right.", "Second part.", "Confirmed.", "Still pending."])
    }

    // MARK: - Nemotron3DiarizationEngine Lifecycle Guards

    func testDiarizationEngineThrowsWhenNotLoaded() async {
        let engine = Nemotron3DiarizationEngine()
        let loaded = await engine.isLoaded
        XCTAssertFalse(loaded)

        do {
            _ = try await engine.appendRemoteAudio([Float](repeating: 0, count: 1600))
            XCTFail("appendRemoteAudio must throw when models are not loaded")
        } catch {
            // Expected Nemotron3Error.invalidState
        }

        do {
            _ = try await engine.finishSession()
            XCTFail("finishSession must throw when models are not loaded")
        } catch {
            // Expected Nemotron3Error.invalidState
        }

        let snapshot = await engine.currentTimelineSnapshot()
        XCTAssertEqual(snapshot.frameCount, 0)
        await engine.unload()
    }

    // MARK: - DictationPipeline External Busy & Meeting Hook Guards

    func testExternalBusyBlocksIdleUnloadAndQuickDictationStart() async throws {
        XCTAssertTrue(PipelineRules.canUnload(in: .idle, externalBusy: false))
        XCTAssertFalse(PipelineRules.canUnload(in: .idle, externalBusy: true))
        XCTAssertFalse(PipelineRules.canUnload(in: .error(DictationError(.other, "x")), externalBusy: true))

        let pipeline = DictationPipeline(tidier: NoOpTidier(), cleanupEnabled: false) { _ in }
        try await pipeline.prepare()
        await pipeline.setExternalBusy(true)

        let unloadedWhileBusy = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertFalse(unloadedWhileBusy)
        let stillLoaded = await pipeline.isLoaded
        XCTAssertTrue(stillLoaded)

        do {
            try await pipeline.start()
            XCTFail("start() must refuse while externalBusy is true")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .busy)
        }

        await pipeline.setExternalBusy(false)
        let unloadedAfterRelease = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertTrue(unloadedAfterRelease)
    }

    func testTranscribeForMeetingGuardsListeningStateAndUnloadedEngine() async {
        let pipeline = DictationPipeline(tidier: NoOpTidier(), cleanupEnabled: false) { _ in }
        await pipeline.setState(.listening)

        do {
            _ = try await pipeline.transcribeForMeeting([Float](repeating: 0.1, count: 8000))
            XCTFail("transcribeForMeeting must throw .busy while quick dictation is listening")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .busy)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // State must remain untouched (.listening).
        let stateDuringListening = await pipeline.currentState
        XCTAssertEqual(stateDuringListening, .listening)

        // When idle with a stub loader that leaves speechEngine == nil, throws .modelsNotReady cleanly.
        await pipeline.setState(.idle)
        do {
            _ = try await pipeline.transcribeForMeeting([Float](repeating: 0.1, count: 8000))
            XCTFail("transcribeForMeeting must throw .modelsNotReady when no real SpeechEngine is loaded")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .modelsNotReady)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        let stateAfter = await pipeline.currentState
        XCTAssertEqual(stateAfter, .idle)
    }
}
