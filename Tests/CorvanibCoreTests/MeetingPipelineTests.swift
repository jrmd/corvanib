import XCTest
@testable import CorvanibCore

@available(macOS 14.2, *)
final class MeetingPipelineTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Deterministic Audio & Timeline Helpers

    private static let sampleRate = MeetingAudioConstants.sampleRate

    /// Generates a 16 kHz sine wave whose RMS and zero-crossing rate reliably trigger `StreamingChunker` speech VAD.
    private static func speechTone(
        frequencyHz: Double,
        durationSeconds: TimeInterval,
        amplitude: Float = 0.25
    ) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        guard count > 0 else { return [] }
        let step = 2.0 * Double.pi * frequencyHz / Double(sampleRate)
        return (0..<count).map { i in
            amplitude * Float(sin(Double(i) * step))
        }
    }

    private static func silence(durationSeconds: TimeInterval) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        return [Float](repeating: 0, count: max(0, count))
    }

    /// Estimates dominant sine frequency from zero-crossing rate of active samples so fake ASR can identify sliced audio.
    private static func dominantFrequencyHz(of samples: [Float]) -> Double {
        let active = samples.filter { abs($0) > 0.005 }
        guard active.count > 32 else { return 0 }
        var crossings = 0
        for i in 1..<active.count {
            if (active[i - 1] >= 0 && active[i] < 0) || (active[i - 1] < 0 && active[i] >= 0) {
                crossings += 1
            }
        }
        let zcr = Double(crossings) / Double(active.count - 1)
        return zcr * Double(sampleRate) / 2.0
    }

    private func makeStore() -> MeetingStore {
        let meetingsDir = tempRoot.appendingPathComponent("Meetings", isDirectory: true)
        let suite = "MeetingPipelineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return MeetingStore(defaultDirectory: meetingsDir, userDefaults: defaults)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    // MARK: - Tests

    func testInterleavedYouAndTwoRemoteSpeakersParakeetRetroactiveResolution() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let busyTracker = BusyTracker()

        // Diarizer simulates Nemotron 3's ~2.88 s lookahead lag so remote chunks appear tentative first,
        // then resolve retroactively once enough subsequent remote audio arrives.
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 2.5,
            activity: [
                (0.0, 2.5, 0, 0.90),
                (2.5, 5.2, 1, 0.92),
                (6.0, 9.0, 0, 0.88),
            ]
        )

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            setExternalBusy: { busy in await busyTracker.record(busy) },
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 320) < 60 {
                    return TimedTranscription(
                        text: "Welcome everyone to the review.",
                        words: [
                            TimedWord(word: "Welcome", startTime: 0.1, endTime: 0.6),
                            TimedWord(word: "everyone", startTime: 0.6, endTime: 1.2),
                            TimedWord(word: "to", startTime: 1.2, endTime: 1.5),
                            TimedWord(word: "the", startTime: 1.5, endTime: 1.8),
                            TimedWord(word: "review.", startTime: 1.8, endTime: 2.5),
                        ]
                    )
                } else if abs(freq - 520) < 70 {
                    // Multi-speaker remote chunk spanning speaker 0 (0.0–2.5 s) and speaker 1 (2.5–5.2 s).
                    return TimedTranscription(
                        text: "Thanks for hosting. Happy to share updates.",
                        words: [
                            TimedWord(word: "Thanks", startTime: 0.2, endTime: 0.8),
                            TimedWord(word: "for", startTime: 0.8, endTime: 1.3),
                            TimedWord(word: "hosting.", startTime: 1.3, endTime: 2.2),
                            TimedWord(word: "Happy", startTime: 2.7, endTime: 3.3),
                            TimedWord(word: "to", startTime: 3.3, endTime: 3.7),
                            TimedWord(word: "share", startTime: 3.7, endTime: 4.3),
                            TimedWord(word: "updates.", startTime: 4.3, endTime: 4.9),
                        ]
                    )
                } else {
                    return TimedTranscription(
                        text: "Let's wrap up.",
                        words: [
                            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.6),
                            TimedWord(word: "wrap", startTime: 0.6, endTime: 1.1),
                            TimedWord(word: "up.", startTime: 1.1, endTime: 1.8),
                        ]
                    )
                }
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        let initial = try await pipeline.start(title: "Weekly Review", diarizationModel: .nemotron3Fast32)
        XCTAssertEqual(initial.title, "Weekly Review")
        XCTAssertTrue(initial.turns.isEmpty)
        let busyWhileRecording = await busyTracker.current
        XCTAssertTrue(busyWhileRecording)

        // 1. Local user speaks on mic (t = 0.0...2.6 s) followed by 1.1 s pause -> commits `.you` immediately.
        capture.pushMic(Self.speechTone(frequencyHz: 320, durationSeconds: 2.6), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 2.6)

        let sawYouTurn = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you && !$0.isTentative }
        }
        XCTAssertTrue(sawYouTurn, "Mic chunk should appear immediately as a finalized .you turn")

        // 2. Remote chunk spans 0.0...5.0 s (continuous speech from 2 speakers) + 1.1 s pause (total 6.1 s).
        // With 2.5 s lookahead, diarizer covers only 3.6 s (< 5.0 s chunk end), so turn MUST appear tentative first!
        capture.pushRemote(Self.speechTone(frequencyHz: 520, durationSeconds: 5.0), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 5.0)

        let sawTentative = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.isTentative && $0.text.contains("Thanks for hosting.") }
        }
        XCTAssertTrue(sawTentative, "Remote chunk should render as tentative while diarizer lookahead catches up")

        // 3. Feed 2.5 s more remote silence so diarizer advances past 5.0 s and retroactively splits into 2 speakers!
        capture.pushRemote(Self.silence(durationSeconds: 2.5), startSeconds: 6.1)

        let resolvedRetroactively = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            let finalizedRemote = snap.turns.filter { !$0.isTentative && $0.speaker != .you }
            return finalizedRemote.count == 2
                && finalizedRemote[0].speaker == .remote(0)
                && finalizedRemote[1].speaker == .remote(1)
        }
        XCTAssertTrue(resolvedRetroactively, "Tentative chunk should retroactively split into Participant 1 and Participant 2")

        let liveSnap = await pipeline.currentSnapshot
        XCTAssertEqual(liveSnap?.participants.map(\.id), [.you, .remote(0), .remote(1)])
        XCTAssertFalse(liveSnap?.turns.contains(where: \.isTentative) ?? true)

        let saved = try await pipeline.stopAndSave()

        XCTAssertEqual(saved.title, "Weekly Review")
        XCTAssertEqual(saved.speechModel, SpeechModel.parakeetV3.shortName)
        XCTAssertEqual(saved.diarizerModel, DiarizationModel.nemotron3Fast32.shortName)
        XCTAssertEqual(saved.turns.count, 3)
        XCTAssertEqual(saved.turns.map(\.speaker), [.you, .remote(0), .remote(1)])
        XCTAssertEqual(saved.turns[0].text, "Welcome everyone to the review.")
        XCTAssertEqual(saved.turns[1].text, "Thanks for hosting.")
        XCTAssertEqual(saved.turns[2].text, "Happy to share updates.")
        XCTAssertNotNil(saved.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.fileURL!.path))

        // Verify externalBusy restored and scratch folder deleted automatically.
        let busyAfterStop = await busyTracker.current
        XCTAssertFalse(busyAfterStop)
        let finalState = await pipeline.currentState
        XCTAssertEqual(finalState, .idle)
        if let scratchDir = capture.lastScratchDirectory {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: scratchDir.path),
                "Temporary WAV scratch directory must be deleted on stopAndSave()"
            )
        } else {
            XCTFail("Expected capture to receive a session scratch directory")
        }
    }

    func testCoherePathSlicesRemoteAudioByDiarizerSegments() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()

        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 2.2, 0, 0.90),
                // Small 0.2 s gap inside speaker 0 should merge (< 0.4 s merge gap), then speaker 1 takes over.
                (2.4, 4.6, 1, 0.92),
            ]
        )

        let sliceCalls = SliceCallRecorder()
        let transcriber = ClosureMeetingTranscriber(
            speechModel: .cohereTranscribe2Nano,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                await sliceCalls.record(sampleCount: samples.count, freqHz: freq)
                if abs(freq - 300) < 80 {
                    return TimedTranscription(text: "First speaker on Cohere.", words: [])
                } else if abs(freq - 750) < 100 {
                    return TimedTranscription(text: "Second speaker on Cohere.", words: [])
                } else {
                    return TimedTranscription(text: "Unmatched \(Int(freq)) Hz", words: [])
                }
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Cohere Sync", diarizationModel: .nemotron3Fast32)

        // Single uninterrupted 4.6 s remote utterance containing 300 Hz (Speaker 0) then 750 Hz (Speaker 1).
        var combined = Self.speechTone(frequencyHz: 300, durationSeconds: 2.2)
        combined.append(contentsOf: Self.speechTone(frequencyHz: 300, durationSeconds: 0.2, amplitude: 0.08))
        combined.append(contentsOf: Self.speechTone(frequencyHz: 750, durationSeconds: 2.2))
        capture.pushRemote(combined, startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.2), startSeconds: 4.6)

        let resolvedTwo = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.count == 2
        }
        XCTAssertTrue(resolvedTwo, "Cohere remote chunk should split into two speaker-sliced turns")

        let saved = try await pipeline.stopAndSave()
        XCTAssertEqual(saved.speechModel, SpeechModel.cohereTranscribe2Nano.shortName)
        XCTAssertEqual(saved.turns.count, 2)
        XCTAssertEqual(saved.turns[0].speaker, .remote(0))
        XCTAssertEqual(saved.turns[0].text, "First speaker on Cohere.")
        XCTAssertEqual(saved.turns[1].speaker, .remote(1))
        XCTAssertEqual(saved.turns[1].text, "Second speaker on Cohere.")

        let callCount = await sliceCalls.count
        XCTAssertEqual(callCount, 2, "Cohere path should transcribe each diarizer speaker slice directly")
    }

    func testLiveRenameSpeakerAndUpdateTitlePersistIntoFinalMarkdownFile() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 3.0, 0, 0.90),
                (8.0, 11.0, 0, 0.90),
            ]
        )

        let dictionaryURL = tempRoot.appendingPathComponent("dict.json")
        let dictionary = await MainActor.run {
            let d = DictionaryStore(fileURL: dictionaryURL)
            d.add(DictionaryEntry(heard: "corva nib", replacement: "Corvanib"))
            return d
        }

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 350) < 60 {
                    return TimedTranscription(
                        text: "Checking corva nib status.",
                        words: [
                            TimedWord(word: "Checking", startTime: 0.1, endTime: 0.8),
                            TimedWord(word: "corva", startTime: 0.8, endTime: 1.4),
                            TimedWord(word: "nib", startTime: 1.4, endTime: 1.8),
                            TimedWord(word: "status.", startTime: 1.8, endTime: 2.5),
                        ]
                    )
                }
                return TimedTranscription(
                    text: "Sounds great on my end.",
                    words: [
                        TimedWord(word: "Sounds", startTime: 0.1, endTime: 0.7),
                        TimedWord(word: "great", startTime: 0.7, endTime: 1.3),
                        TimedWord(word: "on", startTime: 1.3, endTime: 1.6),
                        TimedWord(word: "my", startTime: 1.6, endTime: 1.9),
                        TimedWord(word: "end.", startTime: 1.9, endTime: 2.5),
                    ]
                )
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            dictionary: dictionary,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase,
            draftCheckpointInterval: 0.1
        )

        _ = try await pipeline.start(title: "Initial Draft Title")

        // First remote utterance -> Participant 1 appears and draft checkpoint writes to disk.
        capture.pushRemote(Self.speechTone(frequencyHz: 350, durationSeconds: 2.8), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.2), startSeconds: 2.8)

        let draftSaved = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.draftFileURL != nil && snap.turns.count == 1
        }
        XCTAssertTrue(draftSaved, "Periodic crash-safe draft checkpoint should save finalized turns")

        // Live rename speaker and live update title mid-meeting.
        await pipeline.renameSpeaker(.remote(0), to: "Alex")
        await pipeline.updateTitle("Sprint Planning")

        let liveAfterRename = await pipeline.currentSnapshot
        XCTAssertEqual(liveAfterRename?.title, "Sprint Planning")
        XCTAssertEqual(liveAfterRename?.participants.first(where: { $0.id == .remote(0) })?.name, "Alex")

        // Second utterance after >4 s gap so turns stay distinct, attributed to renamed speaker.
        capture.pushRemote(Self.silence(durationSeconds: 4.0), startSeconds: 4.0)
        capture.pushRemote(Self.speechTone(frequencyHz: 620, durationSeconds: 2.8), startSeconds: 8.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 10.8)

        let sawSecond = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.count == 2
        }
        XCTAssertTrue(sawSecond)

        let saved = try await pipeline.stopAndSave()
        let url = try XCTUnwrap(saved.fileURL)
        XCTAssertTrue(url.lastPathComponent.contains("Sprint Planning"), "Final file should rename to updated title")

        let rawMarkdown = try store.loadRawMarkdown(at: url)
        XCTAssertTrue(rawMarkdown.contains("title: \"Sprint Planning\""))
        XCTAssertTrue(rawMarkdown.contains("# Sprint Planning"))
        XCTAssertTrue(rawMarkdown.contains("name: \"Alex\""))
        XCTAssertTrue(rawMarkdown.contains("· Alex**"))
        XCTAssertFalse(rawMarkdown.contains("Participant 1"))
        XCTAssertTrue(rawMarkdown.contains("Checking Corvanib status."), "Dictionary replacement should apply to meeting turns")

        let reloaded = try store.load(at: url)
        XCTAssertEqual(reloaded.title, "Sprint Planning")
        XCTAssertEqual(reloaded.displayName(for: .remote(0)), "Alex")
        XCTAssertEqual(reloaded.turns.count, 2)
    }

    func testEchoedMicUtteranceDroppedWhenOverlappingDominantRemoteUtterance() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 3.0, 0, 0.90),
                (4.0, 7.0, 0, 0.90),
            ]
        )

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 440) < 60 {
                    // Remote speaker sentence (also echoed into mic at lower amplitude).
                    return TimedTranscription(
                        text: "Let's launch on Friday morning.",
                        words: [
                            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.6),
                            TimedWord(word: "launch", startTime: 0.6, endTime: 1.2),
                            TimedWord(word: "on", startTime: 1.2, endTime: 1.5),
                            TimedWord(word: "Friday", startTime: 1.5, endTime: 2.1),
                            TimedWord(word: "morning.", startTime: 2.1, endTime: 2.6),
                        ]
                    )
                }
                // Distinct genuine user speech at 680 Hz.
                return TimedTranscription(
                    text: "Sounds good, I'll prepare the notes.",
                    words: [
                        TimedWord(word: "Sounds", startTime: 0.1, endTime: 0.7),
                        TimedWord(word: "good,", startTime: 0.7, endTime: 1.2),
                        TimedWord(word: "I'll", startTime: 1.2, endTime: 1.5),
                        TimedWord(word: "prepare", startTime: 1.5, endTime: 2.0),
                        TimedWord(word: "the", startTime: 2.0, endTime: 2.2),
                        TimedWord(word: "notes.", startTime: 2.2, endTime: 2.6),
                    ]
                )
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Echo Test")

        // Case A: Remote speaks loudly (amp 0.35), mic picks up quieter echo (amp 0.10) at overlapping time.
        capture.pushRemote(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8, amplitude: 0.35), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)

        capture.pushMic(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8, amplitude: 0.10), startSeconds: 0.1)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 2.9)

        // Case B: Mic picks up quieter echo slightly BEFORE remote finishes (tests retroactive echo drop).
        capture.pushMic(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8, amplitude: 0.09), startSeconds: 4.1)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 6.9)
        capture.pushRemote(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8, amplitude: 0.35), startSeconds: 4.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 6.8)

        // Case C: User speaks a genuinely different utterance (680 Hz) -> MUST be kept!
        capture.pushMic(Self.speechTone(frequencyHz: 680, durationSeconds: 2.8, amplitude: 0.25), startSeconds: 9.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 11.8)

        let saved = try await pipeline.stopAndSave()

        let youTurns = saved.turns.filter { $0.speaker == .you }
        let remoteTurns = saved.turns.filter { $0.speaker == .remote(0) }

        XCTAssertEqual(youTurns.count, 1, "Both echoed mic utterances must be dropped while preserving genuine user speech")
        XCTAssertEqual(youTurns[0].text, "Sounds good, I'll prepare the notes.")
        XCTAssertFalse(remoteTurns.isEmpty, "Remote speaker turns must remain intact")
    }

    func testMixedUserWordPlusSpeakerBleedStrippedForwardAndRetroactively() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 3.0, 0, 0.90),
                (6.0, 9.0, 0, 0.90),
            ]
        )

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 320) < 40 {
                    // Remote turn 1
                    return TimedTranscription(
                        text: "Let's ship the API on Friday.",
                        words: [
                            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.5),
                            TimedWord(word: "ship", startTime: 0.5, endTime: 0.9),
                            TimedWord(word: "the", startTime: 0.9, endTime: 1.2),
                            TimedWord(word: "API", startTime: 1.2, endTime: 1.7),
                            TimedWord(word: "on", startTime: 1.7, endTime: 2.0),
                            TimedWord(word: "Friday.", startTime: 2.0, endTime: 2.6),
                        ]
                    )
                } else if abs(freq - 440) < 40 {
                    // Mic turn 1: user said "Okay" then remote bled into the same chunk (mic louder than remote!).
                    return TimedTranscription(text: "Okay, let's ship the API on Friday.", words: [])
                } else if abs(freq - 580) < 40 {
                    // Mic turn 2 (arrives BEFORE remote turn 2): tests retroactive in-place trimming.
                    return TimedTranscription(text: "Okay, we should update the release notes today.", words: [])
                } else {
                    // Remote turn 2 (720 Hz)
                    return TimedTranscription(
                        text: "We should update the release notes today.",
                        words: [
                            TimedWord(word: "We", startTime: 0.1, endTime: 0.4),
                            TimedWord(word: "should", startTime: 0.4, endTime: 0.8),
                            TimedWord(word: "update", startTime: 0.8, endTime: 1.2),
                            TimedWord(word: "the", startTime: 1.2, endTime: 1.5),
                            TimedWord(word: "release", startTime: 1.5, endTime: 1.9),
                            TimedWord(word: "notes", startTime: 1.9, endTime: 2.3),
                            TimedWord(word: "today.", startTime: 2.3, endTime: 2.7),
                        ]
                    )
                }
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Open Speaker Mixed Test")

        // 1. Forward case: remote arrives BEFORE mic (with mic amplitude > remote amplitude!).
        capture.pushRemote(Self.speechTone(frequencyHz: 320, durationSeconds: 2.8, amplitude: 0.14), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)
        let sawRemote1 = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .remote(0) && $0.text == "Let's ship the API on Friday." }
        }
        XCTAssertTrue(sawRemote1)

        capture.pushMic(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8, amplitude: 0.25), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)
        let sawForwardTrimmedYou = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you && $0.text == "Okay" }
        }
        XCTAssertTrue(sawForwardTrimmedYou, "Forward echo stripping should preserve 'Okay' even when micRMS > remoteRMS")

        // 2. Retroactive case: mic commits mixed utterance BEFORE remote ASR arrives.
        capture.pushMic(Self.speechTone(frequencyHz: 580, durationSeconds: 2.8, amplitude: 0.25), startSeconds: 6.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 8.8)

        let sawUntrimmedYou2 = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains {
                $0.speaker == .you && $0.text == "Okay, we should update the release notes today."
            }
        }
        XCTAssertTrue(sawUntrimmedYou2)
        let originalYou2 = await pipeline.currentSnapshot?.turns.first {
            $0.speaker == .you && $0.text == "Okay, we should update the release notes today."
        }
        let originalID = try XCTUnwrap(originalYou2?.id)
        let originalStart = try XCTUnwrap(originalYou2?.startSeconds)

        // Now remote arrives slightly later with the echoed sentence -> must trim `.you` turn in-place!
        capture.pushRemote(Self.silence(durationSeconds: 2.1), startSeconds: 3.9)
        capture.pushRemote(Self.speechTone(frequencyHz: 720, durationSeconds: 2.8, amplitude: 0.14), startSeconds: 6.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 8.8)

        let sawRetroTrimmedYou2 = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.id == originalID && $0.text == "Okay" }
        }
        XCTAssertTrue(sawRetroTrimmedYou2, "Retroactive echo stripping must trim .you turn in-place preserving its id")
        let trimmedYou2 = await pipeline.currentSnapshot?.turns.first { $0.id == originalID }
        XCTAssertEqual(trimmedYou2?.startSeconds, originalStart)

        let saved = try await pipeline.stopAndSave()
        let youTurns = saved.turns.filter { $0.speaker == .you }
        let remoteTurns = saved.turns.filter { $0.speaker == .remote(0) }

        XCTAssertEqual(youTurns.map(\.text), ["Okay", "Okay"])
        XCTAssertEqual(remoteTurns.map(\.text), [
            "Let's ship the API on Friday.",
            "We should update the release notes today.",
        ])
    }

    func testCrossChunkRetroactiveEchoTrimmingAcrossTwoRemoteChunks() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 3.0, 0, 0.90),
                (3.8, 6.8, 0, 0.90),
            ]
        )

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 420) < 40 {
                    return TimedTranscription(
                        text: "Sure, let's launch the new API on Friday afternoon.",
                        words: []
                    )
                } else if abs(freq - 620) < 40 {
                    return TimedTranscription(
                        text: "Let's launch the new",
                        words: [
                            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.7),
                            TimedWord(word: "launch", startTime: 0.7, endTime: 1.4),
                            TimedWord(word: "the", startTime: 1.4, endTime: 1.9),
                            TimedWord(word: "new", startTime: 1.9, endTime: 2.5),
                        ]
                    )
                } else {
                    return TimedTranscription(
                        text: "API on Friday afternoon.",
                        words: [
                            TimedWord(word: "API", startTime: 0.1, endTime: 0.7),
                            TimedWord(word: "on", startTime: 0.7, endTime: 1.2),
                            TimedWord(word: "Friday", startTime: 1.2, endTime: 1.9),
                            TimedWord(word: "afternoon.", startTime: 1.9, endTime: 2.6),
                        ]
                    )
                }
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Cross-Chunk Echo")

        // Mic captures the user word + a sentence spanning TWO separate remote chunks.
        capture.pushMic(Self.speechTone(frequencyHz: 420, durationSeconds: 5.5, amplitude: 0.22), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 5.5)
        let sawMic = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you }
        }
        XCTAssertTrue(sawMic)

        // Remote chunk 1 arrives, then remote chunk 2 arrives.
        capture.pushRemote(Self.speechTone(frequencyHz: 620, durationSeconds: 2.8, amplitude: 0.15), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)
        capture.pushRemote(Self.speechTone(frequencyHz: 820, durationSeconds: 2.8, amplitude: 0.15), startSeconds: 3.9)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 6.7)

        let trimmedToSure = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you && $0.text == "Sure" }
        }
        XCTAssertTrue(trimmedToSure, "Retroactive stripping must stitch consecutive remote chunks and trim .you to 'Sure'")

        let saved = try await pipeline.stopAndSave()
        let youTurns = saved.turns.filter { $0.speaker == .you }
        XCTAssertEqual(youTurns.map(\.text), ["Sure"])
    }

    func testCrossChunkRetroactiveEchoTrimmingFourPlusTwoWordSplit() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [
                (0.0, 3.0, 0, 0.90),
                (3.9, 6.9, 0, 0.90),
            ]
        )

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            transcribe: { samples in
                let freq = Self.dominantFrequencyHz(of: samples)
                if abs(freq - 420) < 40 {
                    return TimedTranscription(
                        text: "Okay, let's launch the new API Friday.",
                        words: []
                    )
                } else if abs(freq - 620) < 40 {
                    // Remote chunk 1: 4 words (strips first, leaving "Okay, API Friday.")
                    return TimedTranscription(
                        text: "Let's launch the new",
                        words: [
                            TimedWord(word: "Let's", startTime: 0.1, endTime: 0.7),
                            TimedWord(word: "launch", startTime: 0.7, endTime: 1.4),
                            TimedWord(word: "the", startTime: 1.4, endTime: 1.9),
                            TimedWord(word: "new", startTime: 1.9, endTime: 2.5),
                        ]
                    )
                } else {
                    // Remote chunk 2: only 2 words ("API Friday.") — MUST still strip against immutable original rawText!
                    return TimedTranscription(
                        text: "API Friday.",
                        words: [
                            TimedWord(word: "API", startTime: 0.1, endTime: 0.9),
                            TimedWord(word: "Friday.", startTime: 0.9, endTime: 2.2),
                        ]
                    )
                }
            }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Cross-Chunk 4+2 Split")

        // 1. Mic commits full mixed utterance first.
        capture.pushMic(Self.speechTone(frequencyHz: 420, durationSeconds: 5.5, amplitude: 0.22), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 5.5)
        let sawInitialMic = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains {
                $0.speaker == .you && $0.text == "Okay, let's launch the new API Friday."
            }
        }
        XCTAssertTrue(sawInitialMic)

        // 2. Remote chunk 1 (4 words) arrives -> partially trims .you to "Okay, API Friday."
        capture.pushRemote(Self.speechTone(frequencyHz: 620, durationSeconds: 2.8, amplitude: 0.15), startSeconds: 0.0)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)
        let sawPartialTrim = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you && $0.text == "Okay, API Friday." }
        }
        XCTAssertTrue(sawPartialTrim)

        // 3. Remote chunk 2 (2 words) arrives -> stitching with chunk 1 against original rawText trims .you all the way to "Okay"!
        capture.pushRemote(Self.speechTone(frequencyHz: 820, durationSeconds: 2.8, amplitude: 0.15), startSeconds: 3.9)
        capture.pushRemote(Self.silence(durationSeconds: 1.1), startSeconds: 6.7)
        let sawFullTrim = await waitUntil {
            guard let snap = await pipeline.currentSnapshot else { return false }
            return snap.turns.contains { $0.speaker == .you && $0.text == "Okay" }
        }
        XCTAssertTrue(sawFullTrim, "Immutable YouEchoRecord.rawText must let 4+2 word cross-chunk splits trim all the way to 'Okay'")

        let saved = try await pipeline.stopAndSave()
        let youTurns = saved.turns.filter { $0.speaker == .you }
        XCTAssertEqual(youTurns.map(\.text), ["Okay"])
    }

    func testScratchCleanupOnCancelAndOrphanedScratchRemovalAndAlerts() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let busyTracker = BusyTracker()
        let diarizer = ScriptedFakeDiarizer(lookaheadSeconds: 0.0, activity: [(0.0, 3.0, 0, 0.9)])

        // Pre-seed two orphaned scratch folders simulating an earlier crash.
        let orphan1 = scratchBase.appendingPathComponent("orphan-1", isDirectory: true)
        let orphan2 = scratchBase.appendingPathComponent("orphan-2", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orphan2, withIntermediateDirectories: true)
        try Data("wav".utf8).write(to: orphan1.appendingPathComponent("mic.wav"))

        let cleaned = MeetingPipeline.cleanupOrphanedScratch(in: scratchBase)
        XCTAssertEqual(cleaned, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan2.path))

        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            setExternalBusy: { busy in await busyTracker.record(busy) },
            transcribe: { _ in TimedTranscription(text: "Draft content to discard.", words: []) }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase,
            draftCheckpointInterval: 0.1
        )

        let alertStream = await pipeline.alerts
        let recordedAlerts = AlertRecorder()
        let alertTask = Task {
            for await alert in alertStream {
                await recordedAlerts.append(alert)
            }
        }
        defer { alertTask.cancel() }

        _ = try await pipeline.start(title: "Cancelled Meeting")

        // Trigger silent-tap alert, then clear it when non-zero remote audio arrives.
        capture.triggerSilentTap()
        let sawSilent = await waitUntil {
            await recordedAlerts.contains(.systemAudioSilent)
        }
        XCTAssertTrue(sawSilent)

        capture.pushMic(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)
        capture.pushRemote(Self.speechTone(frequencyHz: 440, durationSeconds: 0.5, amplitude: 0.2), startSeconds: 0.0)

        let sawDraft = await waitUntil {
            await pipeline.currentSnapshot?.draftFileURL != nil
        }
        XCTAssertTrue(sawDraft)
        let draftURL = await pipeline.currentSnapshot?.draftFileURL
        let scratchDir = capture.lastScratchDirectory
        XCTAssertNotNil(scratchDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratchDir!.path))

        await pipeline.pause()
        let pausedState = await pipeline.currentState
        XCTAssertEqual(pausedState, .paused)
        XCTAssertTrue(capture.paused)

        await pipeline.resume()
        let resumedState = await pipeline.currentState
        XCTAssertEqual(resumedState, .recording)
        XCTAssertFalse(capture.paused)

        await pipeline.setMicMuted(true)
        XCTAssertTrue(capture.micMuted)

        await pipeline.cancelAndDiscard()

        let stateAfterCancel = await pipeline.currentState
        XCTAssertEqual(stateAfterCancel, .idle)
        let busyAfterCancel = await busyTracker.current
        XCTAssertFalse(busyAfterCancel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchDir!.path), "Scratch folder must be removed on cancel")
        if let draftURL {
            XCTAssertFalse(FileManager.default.fileExists(atPath: draftURL.path), "Draft .md must be removed on cancel")
        }
    }

    func testStartFailureRestoresExternalBusyAndSetsErrorState() async {
        let store = makeStore()
        let busyTracker = BusyTracker()
        let failingCapture = FakeMeetingAudioCapture(startError: DictationError(.noMicrophone, "No microphone available."))
        let diarizer = ScriptedFakeDiarizer(lookaheadSeconds: 0.0, activity: [])
        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            setExternalBusy: { busy in await busyTracker.record(busy) },
            transcribe: { _ in TimedTranscription(text: "", words: []) }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { failingCapture },
            scratchBaseDirectory: tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        )

        do {
            _ = try await pipeline.start(title: "Should Fail")
            XCTFail("Expected start() to propagate capture start error")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .noMicrophone)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let busyAfterFailure = await busyTracker.current
        XCTAssertFalse(busyAfterFailure, "externalBusy must always be restored to false on start failure")
        let state = await pipeline.currentState
        if case .error = state {
            // Expected
        } else {
            XCTFail("Expected .error state after failed start, got \(state)")
        }
    }

    func testDiarizerManagementAndProductionInitializer() async throws {
        let store = makeStore()
        let diarizer = ScriptedFakeDiarizer(lookaheadSeconds: 0.0, activity: [])
        let transcriber = ClosureMeetingTranscriber(transcribe: { _ in TimedTranscription(text: "") })

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer
        )

        let initiallyLoaded = await pipeline.isDiarizerLoaded
        XCTAssertFalse(initiallyLoaded)

        let progressRecorder = ProgressRecorder()
        try await pipeline.prepareDiarizer(model: .nemotron3Fast32) { value in
            Task { await progressRecorder.record(value) }
        }
        let loadedAfterPrepare = await pipeline.isDiarizerLoaded
        let activeModel = await pipeline.activeDiarizationModel
        XCTAssertTrue(loadedAfterPrepare)
        XCTAssertEqual(activeModel, .nemotron3Fast32)

        await pipeline.unloadDiarizer()
        let loadedAfterUnload = await pipeline.isDiarizerLoaded
        let modelAfterUnload = await pipeline.activeDiarizationModel
        XCTAssertFalse(loadedAfterUnload)
        XCTAssertNil(modelAfterUnload)

        // Verify the production initializer accepting concrete DictationPipeline + Nemotron3DiarizationEngine compiles and wires cleanly.
        let dictation = DictationPipeline(cleanupEnabled: false)
        let prodPipeline = MeetingPipeline(
            dictationPipeline: dictation,
            store: store,
            dictionary: nil,
            diarizer: Nemotron3DiarizationEngine()
        )
        let prodState = await prodPipeline.currentState
        XCTAssertEqual(prodState, .idle)
        XCTAssertTrue(prodPipeline.dictationPipeline === dictation)
    }

    func testCancelDuringInFlightStopAndSaveThrowsCancellationWithoutSaving() async throws {
        let store = makeStore()
        let scratchBase = tempRoot.appendingPathComponent("Scratch", isDirectory: true)
        let capture = FakeMeetingAudioCapture()
        let busyTracker = BusyTracker()
        let diarizer = ScriptedFakeDiarizer(
            lookaheadSeconds: 0.0,
            activity: [(0.0, 3.0, 0, 0.90)],
            finishGate: AsyncGate()
        )
        let transcriber = ClosureMeetingTranscriber(
            speechModel: .parakeetV3,
            setExternalBusy: { busy in await busyTracker.record(busy) },
            transcribe: { _ in TimedTranscription(text: "Should not be saved.", words: []) }
        )

        let pipeline = MeetingPipeline(
            transcriber: transcriber,
            store: store,
            diarizer: diarizer,
            captureFactory: { capture },
            scratchBaseDirectory: scratchBase
        )

        _ = try await pipeline.start(title: "Cancelled While Stopping")
        capture.pushMic(Self.speechTone(frequencyHz: 440, durationSeconds: 2.8), startSeconds: 0.0)
        capture.pushMic(Self.silence(durationSeconds: 1.1), startSeconds: 2.8)

        let sawTurn = await waitUntil {
            (await pipeline.currentSnapshot?.turns.count ?? 0) == 1
        }
        XCTAssertTrue(sawTurn)

        let stopTask = Task {
            try await pipeline.stopAndSave()
        }

        // Wait until stopAndSave() suspends inside diarizer.finishSession().
        let enteredFinish = await waitUntil {
            await diarizer.didEnterFinish
        }
        XCTAssertTrue(enteredFinish)

        // Cancel the meeting while stopAndSave() is suspended, then release finishSession().
        await pipeline.cancelAndDiscard()
        await diarizer.releaseFinish()

        do {
            _ = try await stopTask.value
            XCTFail("stopAndSave() must throw CancellationError when cancelled while suspended")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let meetings = try store.listMeetings()
        XCTAssertTrue(meetings.isEmpty, "A cancelled meeting must never be saved to disk")
        let finalState = await pipeline.currentState
        XCTAssertEqual(finalState, .idle)
        let finalSnapshot = await pipeline.currentSnapshot
        XCTAssertNil(finalSnapshot)
        let busy = await busyTracker.current
        XCTAssertFalse(busy)
    }
}

// MARK: - Test Doubles

private actor AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor ProgressRecorder {
    private(set) var values: [Double] = []
    func record(_ value: Double) { values.append(value) }
}

private actor BusyTracker {
    private(set) var current = false
    func record(_ busy: Bool) { current = busy }
}

private actor SliceCallRecorder {
    private(set) var calls: [(sampleCount: Int, freqHz: Double)] = []
    var count: Int { calls.count }
    func record(sampleCount: Int, freqHz: Double) {
        calls.append((sampleCount, freqHz))
    }
}

private actor AlertRecorder {
    private var alerts: [MeetingAlert] = []
    func append(_ alert: MeetingAlert) { alerts.append(alert) }
    func contains(_ target: MeetingAlert) -> Bool { alerts.contains(target) }
}

/// Deterministic in-memory diarizer supporting configurable lookahead lag for testing retroactive resolution.
private actor ScriptedFakeDiarizer: MeetingDiarizing {
    struct Span: Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let speaker: Int
        let probability: Float
    }

    private let lookaheadSeconds: TimeInterval
    private let spans: [Span]
    private let numSpeakers: Int
    private let frameSeconds: Double
    private let finishGate: AsyncGate?
    private var loaded = false
    private var totalRemoteSamples = 0
    private var timeline: DiarizationTimeline
    private(set) var didEnterFinish = false

    init(
        lookaheadSeconds: TimeInterval,
        activity: [(start: TimeInterval, end: TimeInterval, speaker: Int, probability: Float)],
        numSpeakers: Int = 8,
        frameSeconds: Double = 0.01,
        finishGate: AsyncGate? = nil
    ) {
        self.lookaheadSeconds = max(0, lookaheadSeconds)
        self.spans = activity.map { Span(start: $0.start, end: $0.end, speaker: $0.speaker, probability: $0.probability) }
        self.numSpeakers = numSpeakers
        self.frameSeconds = frameSeconds
        self.finishGate = finishGate
        self.timeline = DiarizationTimeline(numSpeakers: numSpeakers, frameSeconds: frameSeconds)
    }

    func releaseFinish() async {
        await finishGate?.release()
    }

    var isLoaded: Bool { loaded }

    func prepare(model: DiarizationModel, progress: (@Sendable (Double) -> Void)?) async throws {
        progress?(1.0)
        loaded = true
    }

    func startSession() async {
        totalRemoteSamples = 0
        timeline = DiarizationTimeline(numSpeakers: numSpeakers, frameSeconds: frameSeconds)
    }

    @discardableResult
    func appendRemoteAudio(_ samples: [Float]) async throws -> TimeInterval {
        totalRemoteSamples += samples.count
        let receivedSeconds = Double(totalRemoteSamples) / Double(MeetingAudioConstants.sampleRate)
        let targetCovered = max(0, receivedSeconds - lookaheadSeconds)
        advanceTimeline(toSeconds: targetCovered)
        return timeline.coveredDurationSeconds
    }

    func finishSession() async throws -> DiarizationTimeline {
        didEnterFinish = true
        if let finishGate {
            await finishGate.wait()
        }
        let receivedSeconds = Double(totalRemoteSamples) / Double(MeetingAudioConstants.sampleRate)
        advanceTimeline(toSeconds: receivedSeconds)
        return timeline
    }

    func currentTimelineSnapshot() async -> DiarizationTimeline {
        timeline
    }

    func unload() async {
        loaded = false
        totalRemoteSamples = 0
        timeline = DiarizationTimeline(numSpeakers: numSpeakers, frameSeconds: frameSeconds)
    }

    private func advanceTimeline(toSeconds targetSeconds: TimeInterval) {
        let targetFrames = Int((targetSeconds / frameSeconds).rounded(.down))
        let existingFrames = timeline.frameCount
        guard targetFrames > existingFrames else { return }
        let deltaFrames = targetFrames - existingFrames
        var probs = [Float](repeating: 0, count: deltaFrames * numSpeakers)
        for offset in 0..<deltaFrames {
            let frameIndex = existingFrames + offset
            let tMid = (Double(frameIndex) + 0.5) * frameSeconds
            for span in spans where tMid >= span.start && tMid < span.end {
                if span.speaker >= 0 && span.speaker < numSpeakers {
                    probs[offset * numSpeakers + span.speaker] = span.probability
                }
            }
        }
        timeline.append(probabilities: probs, frameCount: deltaFrames)
    }
}

/// Deterministic hardware-free capture test double that also creates a real `MeetingAudioSpool` in `scratchDirectory`.
@available(macOS 14.2, *)
private final class FakeMeetingAudioCapture: MeetingAudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?

    private var onMicChunk: MeetingAudioCapture.ChunkHandler?
    private var onRemoteChunk: MeetingAudioCapture.ChunkHandler?
    private var onLevels: MeetingAudioCapture.LevelsHandler?
    private var onSilentTap: MeetingAudioCapture.SilentTapHandler?
    private var spool: MeetingAudioSpool?
    private var _scratchDirectory: URL?
    private var _elapsedSeconds: TimeInterval = 0
    private var _paused = false
    private var _micMuted = false

    init(startError: Error? = nil) {
        self.startError = startError
    }

    var lastScratchDirectory: URL? { lock.withLock { _scratchDirectory } }
    var elapsedSeconds: TimeInterval { lock.withLock { _elapsedSeconds } }
    var paused: Bool { lock.withLock { _paused } }
    var micMuted: Bool { lock.withLock { _micMuted } }

    func start(
        preferredMicUID: String?,
        voiceIsolation: Bool,
        scratchDirectory: URL?,
        onMicChunk: @escaping MeetingAudioCapture.ChunkHandler,
        onRemoteChunk: @escaping MeetingAudioCapture.ChunkHandler,
        onLevels: MeetingAudioCapture.LevelsHandler?,
        onSilentTap: MeetingAudioCapture.SilentTapHandler?
    ) async throws {
        if let startError {
            throw startError
        }
        let createdSpool = try scratchDirectory.map { try MeetingAudioSpool(directory: $0) }
        lock.withLock {
            self.onMicChunk = onMicChunk
            self.onRemoteChunk = onRemoteChunk
            self.onLevels = onLevels
            self.onSilentTap = onSilentTap
            self.spool = createdSpool
            self._scratchDirectory = scratchDirectory
            self._elapsedSeconds = 0
            self._paused = false
            self._micMuted = false
        }
    }

    func pushMic(_ samples: [Float], startSeconds: TimeInterval) {
        let rms = WhisperGainNormalizer.rms(of: samples)
        let chunk = MeetingAudioChunk(samples: samples, startSeconds: startSeconds, rms: rms)
        let (handler, activeSpool, levelsHandler) = lock.withLock { () -> (MeetingAudioCapture.ChunkHandler?, MeetingAudioSpool?, MeetingAudioCapture.LevelsHandler?) in
            _elapsedSeconds = max(_elapsedSeconds, chunk.endSeconds)
            return (onMicChunk, spool, onLevels)
        }
        activeSpool?.appendMic(samples)
        handler?(chunk)
        levelsHandler?(MeetingAudioLevels(mic: min(1, rms * 5), remote: 0))
    }

    func pushRemote(_ samples: [Float], startSeconds: TimeInterval) {
        let rms = WhisperGainNormalizer.rms(of: samples)
        let chunk = MeetingAudioChunk(samples: samples, startSeconds: startSeconds, rms: rms)
        let (handler, activeSpool, levelsHandler) = lock.withLock { () -> (MeetingAudioCapture.ChunkHandler?, MeetingAudioSpool?, MeetingAudioCapture.LevelsHandler?) in
            _elapsedSeconds = max(_elapsedSeconds, chunk.endSeconds)
            return (onRemoteChunk, spool, onLevels)
        }
        activeSpool?.appendRemote(samples)
        handler?(chunk)
        levelsHandler?(MeetingAudioLevels(mic: 0, remote: min(1, rms * 5)))
    }

    func triggerSilentTap() {
        let handler = lock.withLock { onSilentTap }
        handler?()
    }

    func pause() {
        lock.withLock { _paused = true }
    }

    func resume() {
        lock.withLock { _paused = false }
    }

    func setMicMuted(_ muted: Bool) {
        lock.withLock { _micMuted = muted }
    }

    @discardableResult
    func stop() async -> TimeInterval {
        let (elapsed, activeSpool) = lock.withLock { () -> (TimeInterval, MeetingAudioSpool?) in
            onMicChunk = nil
            onRemoteChunk = nil
            onLevels = nil
            onSilentTap = nil
            return (_elapsedSeconds, spool)
        }
        activeSpool?.finish()
        return elapsed
    }

    func deleteScratch() throws {
        let activeSpool = lock.withLock { spool }
        try activeSpool?.deleteScratch()
    }
}
