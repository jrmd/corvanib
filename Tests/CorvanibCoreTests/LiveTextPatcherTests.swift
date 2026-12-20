import XCTest
@testable import CorvanibCore

final class LiveTextPatcherTests: XCTestCase {
    // MARK: - Helpers

    private func applyAXPatch(_ patch: LiveTextAXPatch, to previous: String) -> String {
        let mutable = NSMutableString(string: previous)
        mutable.replaceCharacters(in: NSRange(location: patch.location, length: patch.length), with: patch.replacement)
        XCTAssertEqual(mutable.length, patch.resultingUTF16Length)
        return mutable as String
    }

    private func applyKeystrokePatch(_ patch: LiveTextKeystrokePatch, to previous: String) -> String {
        var chars = Array(previous)
        chars.removeLast(patch.backspaceCount)
        return String(chars) + patch.insertedText
    }

    // MARK: - LiveTextAXPatch (Tier 1)

    func testAXPatchEmptyAndNoOp() {
        let empty = LiveTextPatcher.axPatch(from: "", to: "")
        XCTAssertTrue(empty.isNoOp)
        XCTAssertEqual(empty.location, 0)
        XCTAssertEqual(empty.length, 0)
        XCTAssertEqual(empty.replacement, "")
        XCTAssertEqual(empty.resultingUTF16Length, 0)

        let same = LiveTextPatcher.axPatch(from: "Hello world", to: "Hello world")
        XCTAssertTrue(same.isNoOp)
        XCTAssertEqual(same.location, 11)
        XCTAssertEqual(same.length, 0)
        XCTAssertEqual(same.replacement, "")
        XCTAssertEqual(same.resultingUTF16Length, 11)
        XCTAssertEqual(applyAXPatch(same, to: "Hello world"), "Hello world")
    }

    func testAXPatchAppendAndDelete() {
        let fromEmpty = LiveTextPatcher.axPatch(from: "", to: "Hello")
        XCTAssertEqual(fromEmpty, LiveTextAXPatch(location: 0, length: 0, replacement: "Hello", resultingUTF16Length: 5))
        XCTAssertEqual(applyAXPatch(fromEmpty, to: ""), "Hello")

        let append = LiveTextPatcher.axPatch(from: "Hello", to: "Hello world")
        XCTAssertEqual(append, LiveTextAXPatch(location: 5, length: 0, replacement: " world", resultingUTF16Length: 11))
        XCTAssertEqual(applyAXPatch(append, to: "Hello"), "Hello world")

        let shrink = LiveTextPatcher.axPatch(from: "Hello world", to: "Hello")
        XCTAssertEqual(shrink, LiveTextAXPatch(location: 5, length: 6, replacement: "", resultingUTF16Length: 5))
        XCTAssertEqual(applyAXPatch(shrink, to: "Hello world"), "Hello")

        let clear = LiveTextPatcher.axPatch(from: "Hello", to: "")
        XCTAssertEqual(clear, LiveTextAXPatch(location: 0, length: 5, replacement: "", resultingUTF16Length: 0))
        XCTAssertEqual(applyAXPatch(clear, to: "Hello"), "")
    }

    func testAXPatchMinimalMiddlePrefixSuffixAndFullRewrite() {
        // Middle edit: only "quick" -> "slow"
        let middle = LiveTextPatcher.axPatch(from: "The quick brown fox", to: "The slow brown fox")
        XCTAssertEqual(middle, LiveTextAXPatch(location: 4, length: 5, replacement: "slow", resultingUTF16Length: 18))
        XCTAssertEqual(applyAXPatch(middle, to: "The quick brown fox"), "The slow brown fox")

        // Suffix rework preserving common suffix ("esday.")
        let suffix = LiveTextPatcher.axPatch(from: "Send it Tuesday.", to: "Send it Wednesday.")
        XCTAssertEqual(suffix, LiveTextAXPatch(location: 8, length: 2, replacement: "Wedn", resultingUTF16Length: 18))
        XCTAssertEqual(applyAXPatch(suffix, to: "Send it Tuesday."), "Send it Wednesday.")

        // Suffix rework preserving only trailing punctuation "."
        let distinctSuffix = LiveTextPatcher.axPatch(from: "Send it noon.", to: "Send it March.")
        XCTAssertEqual(distinctSuffix, LiveTextAXPatch(location: 8, length: 4, replacement: "March", resultingUTF16Length: 14))
        XCTAssertEqual(applyAXPatch(distinctSuffix, to: "Send it noon."), "Send it March.")

        // Prefix rework ("um h" -> "H")
        let prefix = LiveTextPatcher.axPatch(from: "um hello world", to: "Hello world")
        XCTAssertEqual(prefix, LiveTextAXPatch(location: 0, length: 4, replacement: "H", resultingUTF16Length: 11))
        XCTAssertEqual(applyAXPatch(prefix, to: "um hello world"), "Hello world")

        // Full rewrite
        let full = LiveTextPatcher.axPatch(from: "abc", to: "xyz123")
        XCTAssertEqual(full, LiveTextAXPatch(location: 0, length: 3, replacement: "xyz123", resultingUTF16Length: 6))
        XCTAssertEqual(applyAXPatch(full, to: "abc"), "xyz123")
    }

    func testAXPatchUnicodeSurrogatePairsZWJEmojiAndCombiningMarks() {
        // Single-scalar surrogate-pair emoji (2 UTF-16 units)
        let emoji = LiveTextPatcher.axPatch(from: "Hi 😀 there", to: "Hi 😎 there")
        XCTAssertEqual(emoji.location, 3)
        XCTAssertEqual(emoji.length, 2)
        XCTAssertEqual(emoji.replacement, "😎")
        XCTAssertEqual(emoji.resultingUTF16Length, 11)
        XCTAssertEqual(applyAXPatch(emoji, to: "Hi 😀 there"), "Hi 😎 there")

        // Multi-scalar ZWJ family emoji (11 UTF-16 units) never split
        let zwjSource = "Go 👨‍👩‍👧‍👦 now"
        let zwjTarget = "Go 👋 now"
        let zwj = LiveTextPatcher.axPatch(from: zwjSource, to: zwjTarget)
        XCTAssertEqual(zwj.location, 3)
        XCTAssertEqual(zwj.length, ("👨‍👩‍👧‍👦" as NSString).length)
        XCTAssertEqual(zwj.replacement, "👋")
        XCTAssertEqual(applyAXPatch(zwj, to: zwjSource), zwjTarget)

        // NFC vs NFD canonical equivalence with different UTF-16 lengths must stay UTF-16 exact
        let nfc = "caf\u{00E9} au lait"
        let nfd = "cafe\u{0301} au lait"
        let normPatch = LiveTextPatcher.axPatch(from: nfc, to: nfd)
        XCTAssertEqual(normPatch.location, 3)
        XCTAssertEqual(normPatch.length, 1)
        XCTAssertEqual(normPatch.replacement, "e\u{0301}")
        XCTAssertEqual(normPatch.resultingUTF16Length, (nfd as NSString).length)
        XCTAssertEqual(applyAXPatch(normPatch, to: nfc), nfd)
    }

    func testAXPatchRealisticStreamingSequenceRoundTrips() {
        let steps = [
            "um",
            "um send",
            "um send it tuesday",
            "Send it Tuesday.",
            "Send it Tuesday, actually no Wednesday",
            "Send it Wednesday.",
            "Send it Wednesday.\n\nThanks,\nAlice"
        ]
        var current = ""
        for next in steps {
            let patch = LiveTextPatcher.axPatch(from: current, to: next)
            current = applyAXPatch(patch, to: current)
            XCTAssertEqual(current, next)
        }
    }

    // MARK: - LiveTextKeystrokePatch (Tier 2)

    func testKeystrokePatchNoOpAndAppend() {
        let empty = LiveTextPatcher.keystrokePatch(from: "", to: "")
        XCTAssertTrue(empty.isNoOp)
        XCTAssertFalse(empty.exceededSafetyCap)
        XCTAssertEqual(empty.sanitizedFullText, "")

        let same = LiveTextPatcher.keystrokePatch(from: "Hello", to: "Hello")
        XCTAssertTrue(same.isNoOp)
        XCTAssertFalse(same.exceededSafetyCap)
        XCTAssertEqual(same.sanitizedFullText, "Hello")

        let append = LiveTextPatcher.keystrokePatch(from: "Hello", to: "Hello world")
        XCTAssertEqual(append.backspaceCount, 0)
        XCTAssertEqual(append.insertedText, " world")
        XCTAssertEqual(append.sanitizedFullText, "Hello world")
        XCTAssertFalse(append.exceededSafetyCap)
        XCTAssertEqual(applyKeystrokePatch(append, to: "Hello"), "Hello world")
    }

    func testKeystrokePatchSuffixReworkAndSingleScalarEmoji() {
        let rework = LiveTextPatcher.keystrokePatch(from: "Send it Tuesday", to: "Send it Wednesday")
        XCTAssertEqual(rework.backspaceCount, 7)
        XCTAssertEqual(rework.insertedText, "Wednesday")
        XCTAssertEqual(rework.sanitizedFullText, "Send it Wednesday")
        XCTAssertFalse(rework.exceededSafetyCap)
        XCTAssertEqual(applyKeystrokePatch(rework, to: "Send it Tuesday"), "Send it Wednesday")

        // Single-scalar emoji (1 backspace across both AppKit and Chromium) is safe
        let emoji = LiveTextPatcher.keystrokePatch(from: "Hi 😀", to: "Hi 😎")
        XCTAssertEqual(emoji.backspaceCount, 1)
        XCTAssertEqual(emoji.insertedText, "😎")
        XCTAssertFalse(emoji.exceededSafetyCap)
        XCTAssertEqual(applyKeystrokePatch(emoji, to: "Hi 😀"), "Hi 😎")
    }

    func testKeystrokePatchNewlineSanitization() {
        XCTAssertEqual(LiveTextPatcher.sanitizeForLiveKeystrokes("Hello\nworld"), "Hello world")
        XCTAssertEqual(LiveTextPatcher.sanitizeForLiveKeystrokes("Hello\r\n\r\nworld"), "Hello world")
        XCTAssertEqual(LiveTextPatcher.sanitizeForLiveKeystrokes("Hello \n world"), "Hello world")
        XCTAssertEqual(LiveTextPatcher.sanitizeForLiveKeystrokes(" Hello\nworld "), " Hello world ")
        XCTAssertEqual(LiveTextPatcher.sanitizeForLiveKeystrokes("Line one\u{2028}Line two\u{2029}Three"), "Line one Line two Three")

        let sanitized = LiveTextPatcher.keystrokePatch(from: "Hello", to: "Hello\nworld", sanitizeNewlines: true)
        XCTAssertEqual(sanitized.backspaceCount, 0)
        XCTAssertEqual(sanitized.insertedText, " world")
        XCTAssertEqual(sanitized.sanitizedFullText, "Hello world")
        XCTAssertFalse(sanitized.exceededSafetyCap)

        let unsanitized = LiveTextPatcher.keystrokePatch(from: "Hello", to: "Hello\nworld", sanitizeNewlines: false)
        XCTAssertEqual(unsanitized.backspaceCount, 0)
        XCTAssertEqual(unsanitized.insertedText, "\nworld")
        XCTAssertEqual(unsanitized.sanitizedFullText, "Hello\nworld")
        XCTAssertFalse(unsanitized.exceededSafetyCap)
    }

    func testKeystrokePatchMaxBackspacesSafetyCap() {
        let base = "prefix " + String(repeating: "a", count: 10)
        let target = "prefix " + String(repeating: "b", count: 10)

        let atCap = LiveTextPatcher.keystrokePatch(from: base, to: target, maxBackspaces: 10)
        XCTAssertFalse(atCap.exceededSafetyCap)
        XCTAssertEqual(atCap.backspaceCount, 10)
        XCTAssertEqual(atCap.insertedText, String(repeating: "b", count: 10))
        XCTAssertEqual(applyKeystrokePatch(atCap, to: base), target)

        let overCap = LiveTextPatcher.keystrokePatch(from: base, to: target, maxBackspaces: 9)
        XCTAssertTrue(overCap.exceededSafetyCap)
        XCTAssertTrue(overCap.isNoOp)
        XCTAssertEqual(overCap.backspaceCount, 0)
        XCTAssertEqual(overCap.insertedText, "")
        XCTAssertEqual(overCap.sanitizedFullText, base)
    }

    func testKeystrokePatchRefusesToBackspaceAcrossNewlinesOrMultiScalarGraphemes() {
        // Backspacing across a newline in previousText is blocked
        let acrossNewline = LiveTextPatcher.keystrokePatch(from: "Line1\nLine2", to: "Line1 updated", sanitizeNewlines: true)
        XCTAssertTrue(acrossNewline.exceededSafetyCap)
        XCTAssertTrue(acrossNewline.isNoOp)
        XCTAssertEqual(acrossNewline.sanitizedFullText, "Line1\nLine2")

        // Pure append after a newline in previousText is still safe (0 backspaces)
        let appendAfterNewline = LiveTextPatcher.keystrokePatch(from: "Line1\nLine2", to: "Line1\nLine2 more", sanitizeNewlines: false)
        XCTAssertFalse(appendAfterNewline.exceededSafetyCap)
        XCTAssertEqual(appendAfterNewline.backspaceCount, 0)
        XCTAssertEqual(appendAfterNewline.insertedText, " more")

        // Backspacing across multi-scalar ZWJ emoji, flag emoji, skin-tone emoji, and NFD combining mark is blocked
        let hazardousCases: [(String, String)] = [
            ("Hi 👨‍👩‍👧‍👦", "Hi 👋"),
            ("Go 🇺🇸", "Go 🇬🇧"),
            ("Nice 👍🏽", "Nice 👍"),
            ("cafe\u{0301}", "cafes"),
        ]
        for (prev, next) in hazardousCases {
            let patch = LiveTextPatcher.keystrokePatch(from: prev, to: next)
            XCTAssertTrue(patch.exceededSafetyCap, "Expected safety cap for \(prev) -> \(next)")
            XCTAssertTrue(patch.isNoOp)
            XCTAssertEqual(patch.sanitizedFullText, prev)
        }

        // Pure append after a ZWJ emoji is safe (0 backspaces)
        let appendAfterZWJ = LiveTextPatcher.keystrokePatch(from: "Hi 👨‍👩‍👧‍👦", to: "Hi 👨‍👩‍👧‍👦 there")
        XCTAssertFalse(appendAfterZWJ.exceededSafetyCap)
        XCTAssertEqual(appendAfterZWJ.backspaceCount, 0)
        XCTAssertEqual(appendAfterZWJ.insertedText, " there")
    }

    // MARK: - LiveStreamPolicy

    func testTerminalBundleBlocklist() {
        let blocked = [
            "com.apple.Terminal",
            "COM.APPLE.TERMINAL",
            " com.googlecode.iterm2 ",
            "com.mitchellh.ghostty",
            "dev.warp.Warp-Stable",
            "dev.warp.Warp-Preview",
            "net.kovidgoyal.kitty",
            "com.github.wez.wezterm",
            "org.alacritty",
            "co.zeit.hyper",
            "org.tabby",
            "com.raphaelamorim.rio",
            "org.contourterminal.Contour",
        ]
        for id in blocked {
            XCTAssertTrue(LiveStreamPolicy.isBlockedTerminal(bundleIdentifier: id), "Expected blocked: \(id)")
        }

        let allowed: [String?] = [
            nil,
            "",
            "   ",
            "com.apple.Notes",
            "com.apple.mail",
            "com.tinyspeck.slackmacgap",
            "com.microsoft.VSCode",
            "com.google.Chrome",
            "notion.id",
        ]
        for id in allowed {
            XCTAssertFalse(LiveStreamPolicy.isBlockedTerminal(bundleIdentifier: id), "Expected allowed: \(String(describing: id))")
        }
    }

    // MARK: - LiveTranscriptRefiner (Live Dictionary + Language-Gated Tagger)

    func testRefinerAppliesSpellingEntriesAndSkipsSnippetsLive() async {
        let dictionary = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib", kind: .spelling),
            DictionaryEntry(heard: "my sig", replacement: "Best,\nAlice\n{{date}}", kind: .snippet),
        ]
        let refiner = LiveTranscriptRefiner(
            dictionary: dictionary,
            fuzzyDictionaryMatching: false,
            cleanupEnabled: false,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: false,
            speechModel: .parakeetV3
        )

        let update = await refiner.refine(committed: "hello corva nib", volatile: "my sig")
        XCTAssertEqual(update?.fullText, "hello Corvanib my sig")
        XCTAssertEqual(update?.committed, "hello Corvanib")
        XCTAssertEqual(update?.volatile, "my sig")
        XCTAssertEqual(update?.isFinal, false)
    }

    func testRefinerWaitsForAutoLanguageWordThresholdAndRespectsNonEnglish() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let tidy: LiveTranscriptRefiner.TidyHandler = { text, _, _ in
            counter.increment()
            return "TIDIED: \(text)"
        }
        let detector: LanguageRouter.Detector = { text in
            if text.contains("bonjour") {
                return [("fr", 0.98), ("en", 0.01)]
            }
            return [("en", 0.96), ("fr", 0.02)]
        }

        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: true,
            speechModel: .parakeetV3,
            speechLanguage: .auto,
            autoRouteCleanupByLanguage: true,
            minimumAutoWords: 4,
            languageDetector: detector,
            tidyHandler: tidy
        )

        // Fewer than 4 words in .auto: skip Tagger, still emit raw words immediately
        let short = await refiner.refine(committed: "", volatile: "um send it")
        XCTAssertEqual(short?.fullText, "um send it")
        XCTAssertEqual(counter.count, 0)

        // 4+ non-English words in .auto: skip English-only Tagger
        let french = await refiner.refine(committed: "", volatile: "bonjour tout le monde ici")
        XCTAssertEqual(french?.fullText, "bonjour tout le monde ici")
        XCTAssertEqual(counter.count, 0)

        // 4+ confirmed English words in .auto: run live Tagger!
        let english = await refiner.refine(committed: "", volatile: "um send it on Wednesday morning")
        XCTAssertEqual(english?.fullText, "TIDIED: um send it on Wednesday morning")
        XCTAssertEqual(counter.count, 1)
    }

    func testRefinerRunsImmediatelyOnParakeetV2AndSkipsForLlamaOrUnprepared() async {
        let tidy: LiveTranscriptRefiner.TidyHandler = { text, _, _ in "CLEAN(\(text))" }

        // Parakeet v2 is English-only -> eligible even on 2 words
        let v2Refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger32M,
            tidierPrepared: true,
            speechModel: .parakeetV2,
            speechLanguage: .auto,
            autoRouteCleanupByLanguage: true,
            tidyHandler: tidy
        )
        let v2Update = await v2Refiner.refine(committed: "", volatile: "um hello")
        XCTAssertEqual(v2Update?.fullText, "CLEAN(um hello)")

        // Llama 1.7B is NOT a tagger -> never run live mid-speech
        let llamaRefiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibClean1_7B,
            tidierPrepared: true,
            speechModel: .parakeetV2,
            tidyHandler: tidy
        )
        let llamaUpdate = await llamaRefiner.refine(committed: "", volatile: "um hello world today")
        XCTAssertEqual(llamaUpdate?.fullText, "um hello world today")

        // Unprepared tagger -> never stall mid-speech
        let unpreparedRefiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: false,
            speechModel: .parakeetV2,
            tidyHandler: tidy
        )
        let unpreparedUpdate = await unpreparedRefiner.refine(committed: "", volatile: "um hello world today")
        XCTAssertEqual(unpreparedUpdate?.fullText, "um hello world today")
    }

    func testRefinerFallsBackToRawWhenTidierThrows() async {
        struct Boom: Error {}
        let refiner = LiveTranscriptRefiner(
            dictionary: [DictionaryEntry(heard: "corva nib", replacement: "Corvanib", kind: .spelling)],
            fuzzyDictionaryMatching: false,
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: true,
            speechModel: .parakeetV2,
            tidyHandler: { _, _, _ in throw Boom() }
        )

        let update = await refiner.refine(committed: "", volatile: "hello corva nib")
        XCTAssertEqual(update?.fullText, "hello Corvanib")
    }

    func testPipelineLiveInFieldStreamingSettingsAndStreamInitialState() async {
        let pipeline = DictationPipeline(streamingEnabled: false)
        let initialDuration = await pipeline.activeMaximumDuration
        XCTAssertEqual(initialDuration, DictationPipeline.maximumDuration)

        await pipeline.setLiveInFieldStreaming(true)
        let streamingDuration = await pipeline.activeMaximumDuration
        XCTAssertEqual(streamingDuration, DictationPipeline.streamingMaximumDuration)

        let stream = await pipeline.liveTranscriptStream
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .empty)
    }

    // MARK: - LiveRollingTranscriptionSession (Low-Latency Rolling Tail)

    /// Synthesizes a 300 Hz speech-like tone (RMS ~0.10, ZCR ~0.0375 at 16 kHz) that reliably trips `StreamingChunker` VAD.
    private func makeSpeechSamples(durationSeconds: Double, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(durationSeconds * Double(sampleRate))
        return (0..<count).map { i in
            0.14 * sinf(2.0 * .pi * 300.0 * Float(i) / Float(sampleRate))
        }
    }

    private func makeSilenceSamples(durationSeconds: Double, sampleRate: Int = 16_000) -> [Float] {
        [Float](repeating: 0, count: Int(durationSeconds * Double(sampleRate)))
    }

    func testLiveRollingConfigPresetsStayWithinSingleChunkCeiling() {
        for model in SpeechModel.allCases {
            let cfg = LiveRollingConfig.forSpeechModel(model)
            XCTAssertLessThanOrEqual(cfg.chunkerConfig.maxChunkDuration, 14.0, "Max chunk for \(model) must fit Parakeet 15s single-chunk fast path")
            XCTAssertGreaterThanOrEqual(cfg.minimumHypothesisSamples, PipelineRules.minimumSamples)
        }
        XCTAssertEqual(LiveRollingConfig.forSpeechModel(.parakeetV3), .parakeet)
        XCTAssertEqual(LiveRollingConfig.forSpeechModel(.parakeetV2), .parakeet)
        XCTAssertEqual(LiveRollingConfig.forSpeechModel(.parakeetUltra), .parakeet)
        XCTAssertEqual(LiveRollingConfig.forSpeechModel(.cohereTranscribe2Nano), .cohereNano)
        XCTAssertEqual(LiveRollingConfig.forSpeechModel(.cohereTranscribe2), .cohere2B)
    }

    func testRollingSessionSkipsLeadingSilenceAndEmitsFirstWordsAt035s() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var decodeSampleCounts: [Int] = []
            var updates: [LiveTranscriptUpdate] = []
            func recordDecode(_ count: Int) -> Int {
                lock.withLock {
                    decodeSampleCounts.append(count)
                    return decodeSampleCounts.count
                }
            }
            func recordUpdate(_ update: LiveTranscriptUpdate) {
                lock.withLock { updates.append(update) }
            }
            func snapshot() -> (decodes: [Int], updates: [LiveTranscriptUpdate]) {
                lock.withLock { (decodeSampleCounts, updates) }
            }
        }

        let recorder = Recorder()
        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: false,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: false,
            speechModel: .parakeetV3
        )
        let session = LiveRollingTranscriptionSession(
            config: .parakeet,
            refiner: refiner,
            transcribe: { samples in
                let call = recorder.recordDecode(samples.count)
                return call == 1 ? "Hello" : "Hello world"
            },
            onUpdate: { update in
                recorder.recordUpdate(update)
            }
        )

        // 1.0s of pure leading silence should trigger ZERO decodes
        session.enqueue(makeSilenceSamples(durationSeconds: 1.0))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(recorder.snapshot().decodes.count, 0)

        // 0.35s of speech should immediately trigger the first live hypothesis!
        session.enqueue(makeSpeechSamples(durationSeconds: 0.35))
        let deadline = ContinuousClock.now + .seconds(2)
        while recorder.snapshot().updates.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterFirst = recorder.snapshot()
        XCTAssertEqual(afterFirst.decodes.count, 1)
        XCTAssertEqual(afterFirst.updates.first?.fullText, "Hello")
        XCTAssertEqual(afterFirst.updates.first?.volatile, "Hello")
        XCTAssertEqual(afterFirst.updates.first?.committed, "")

        // Another 0.35s of speech should trigger rolling hypothesis #2
        session.enqueue(makeSpeechSamples(durationSeconds: 0.35))
        let deadline2 = ContinuousClock.now + .seconds(2)
        while recorder.snapshot().updates.count < 2 && ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(recorder.snapshot().updates.last?.fullText, "Hello world")

        let finalResult = try await session.finishWithChunks()
        XCTAssertEqual(finalResult.text, "Hello world")
        XCTAssertEqual(finalResult.chunks.count, 1)
    }

    func testRollingSessionPauseFlushAndSilenceIdleCutoff() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var decodes = 0
            func bump() -> Int { lock.withLock { decodes += 1; return decodes } }
            var value: Int { lock.withLock { decodes } }
        }

        let counter = Counter()
        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: false,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: false,
            speechModel: .parakeetV3
        )
        let session = LiveRollingTranscriptionSession(
            config: .parakeet,
            refiner: refiner,
            transcribe: { _ in
                let n = counter.bump()
                return "pass \(n)"
            },
            onUpdate: { _ in }
        )

        // 0.35s speech -> decode #1
        session.enqueue(makeSpeechSamples(durationSeconds: 0.35))
        let d1 = ContinuousClock.now + .seconds(2)
        while counter.value < 1 && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.value, 1)

        // 0.10s more speech (below 0.35s step) + 0.25s pause (> 0.20s pause flush + 20ms frame alignment) -> triggers immediate pause flush (decode #2)!
        session.enqueue(makeSpeechSamples(durationSeconds: 0.10))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.25))
        let d2 = ContinuousClock.now + .seconds(2)
        while counter.value < 2 && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(counter.value, 2)

        // Additional 0.60s of silence (still < 2.0s longPauseDuration commit) must NOT trigger redundant decodes
        session.enqueue(makeSilenceSamples(durationSeconds: 0.60))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(counter.value, 2)

        session.cancel()
    }

    func testRollingSessionCommitsChunkOnPauseAndContinuesRollingNextChunk() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var updates: [LiveTranscriptUpdate] = []
            func append(_ u: LiveTranscriptUpdate) { lock.withLock { updates.append(u) } }
            var snapshot: [LiveTranscriptUpdate] { lock.withLock { updates } }
        }

        let recorder = Recorder()
        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: false,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: false,
            speechModel: .parakeetV3
        )
        let fastChunkerConfig = StreamingChunker.Config(
            minChunkDuration: 0.6,
            pauseDuration: 0.3,
            longPauseDuration: 0.8,
            softSplitStartDuration: 4.0,
            softPauseDuration: 0.2,
            maxChunkDuration: 6.0
        )
        let config = LiveRollingConfig(
            chunkerConfig: fastChunkerConfig,
            minimumHypothesisSamples: 5_600,
            minimumHypothesisSpeechSamples: 2_560,
            hypothesisStepSamples: 5_600,
            pauseFlushSilenceSamples: 3_200,
            minimumPauseFlushDeltaSamples: 1_600
        )
        let session = LiveRollingTranscriptionSession(
            config: config,
            refiner: refiner,
            transcribe: { samples in
                // Distinguish chunk 0 (~0.8s) vs chunk 1 (~0.5s)
                samples.count >= 11_000 ? "First sentence." : "Second sentence."
            },
            onUpdate: { recorder.append($0) }
        )

        // Feed chunk 0: 0.7s speech + 0.35s pause -> commits chunk 0!
        session.enqueue(makeSpeechSamples(durationSeconds: 0.7))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.35))
        let d1 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot.contains(where: { $0.committed == "First sentence." }) && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.snapshot.contains(where: { $0.committed == "First sentence." }))

        // Feed chunk 1: 0.4s speech -> rolling hypothesis combines committed + volatile!
        session.enqueue(makeSpeechSamples(durationSeconds: 0.4))
        let d2 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot.contains(where: { $0.fullText == "First sentence. Second sentence." }) && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let combined = recorder.snapshot.last
        XCTAssertEqual(combined?.committed, "First sentence.")
        XCTAssertEqual(combined?.volatile, "Second sentence.")
        XCTAssertEqual(combined?.fullText, "First sentence. Second sentence.")

        let result = try await session.finishWithChunks()
        XCTAssertEqual(result.chunks.count, 2)
        XCTAssertEqual(result.text, "First sentence. Second sentence.")
    }

    func testKeystrokePatchTailContinuationSurvivesEarlyRetroactiveEdits() {
        // Exact Cohere scenario: early comma added >48 chars back on chunk commit + new words arriving at tail
        let rendered = "So I was testing this out in Discord and it seems to be working pretty well so far."
        let commitWithEarlyComma = "So, I was testing this out in Discord and it seems to be working pretty well so far."

        // Strict mode flags cap exceeded
        let strict = LiveTextPatcher.keystrokePatch(from: rendered, to: commitWithEarlyComma, maxBackspaces: 48, allowTailContinuation: false)
        XCTAssertTrue(strict.exceededSafetyCap)

        // Tail-continuation mode absorbs the out-of-range prefix change cleanly as a no-op without stalling
        let onCommit = LiveTextPatcher.keystrokePatch(from: rendered, to: commitWithEarlyComma, maxBackspaces: 48, allowTailContinuation: true)
        XCTAssertFalse(onCommit.exceededSafetyCap)
        XCTAssertEqual(onCommit.backspaceCount, 0)
        XCTAssertEqual(onCommit.insertedText, "")
        XCTAssertEqual(onCommit.sanitizedFullText, rendered)

        // Next words arrive after the pause: continues streaming seamlessly with 0 backspaces!
        let nextTick = commitWithEarlyComma + " Now let's keep talking."
        let continued = LiveTextPatcher.keystrokePatch(from: onCommit.sanitizedFullText, to: nextTick, maxBackspaces: 48, allowTailContinuation: true)
        XCTAssertFalse(continued.exceededSafetyCap)
        XCTAssertEqual(continued.backspaceCount, 0)
        XCTAssertEqual(continued.insertedText, " Now let's keep talking.")
        XCTAssertEqual(applyKeystrokePatch(continued, to: onCommit.sanitizedFullText), continued.sanitizedFullText)

        // Simultaneous early prefix diff + tail word rework ("talking." -> "streaming.")
        let reworkedTick = commitWithEarlyComma + " Now let's keep streaming."
        let reworked = LiveTextPatcher.keystrokePatch(from: continued.sanitizedFullText, to: reworkedTick, maxBackspaces: 48, allowTailContinuation: true)
        XCTAssertFalse(reworked.exceededSafetyCap)
        XCTAssertEqual(reworked.backspaceCount, 8)
        XCTAssertEqual(reworked.insertedText, "streaming.")
        XCTAssertEqual(applyKeystrokePatch(reworked, to: continued.sanitizedFullText), reworked.sanitizedFullText)
        XCTAssertTrue(reworked.sanitizedFullText.hasSuffix("Now let's keep streaming."))

        // Completely unrelated text with no shared anchor still safely returns exceededSafetyCap = true
        let unrelated = LiveTextPatcher.keystrokePatch(
            from: rendered,
            to: "Completely different paragraph with zero overlapping phrasing anywhere.",
            maxBackspaces: 48,
            allowTailContinuation: true
        )
        XCTAssertTrue(unrelated.exceededSafetyCap)
        XCTAssertTrue(unrelated.isNoOp)
    }

    func testKeystrokePatchTailContinuationRespectsLockedNewlineAndZWJBoundary() {
        // Locked ZWJ emoji + early edit before it, while new words arrive after it
        let prev = "um 👨‍👩‍👧‍👦 hello world today"
        let next = "Hello 👨‍👩‍👧‍👦 hello world today and tomorrow"
        let patch = LiveTextPatcher.keystrokePatch(from: prev, to: next, maxBackspaces: 48, allowTailContinuation: true)
        XCTAssertFalse(patch.exceededSafetyCap)
        XCTAssertEqual(patch.backspaceCount, 0)
        XCTAssertEqual(patch.insertedText, " and tomorrow")
        XCTAssertEqual(patch.sanitizedFullText, "um 👨‍👩‍👧‍👦 hello world today and tomorrow")
    }

    func testRollingSessionContinuesStreamingAcrossLong5To10SecondPausesAndFreezesCommittedChunks() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var updates: [LiveTranscriptUpdate] = []
            var tidiedInputs: [String] = []
            func appendUpdate(_ u: LiveTranscriptUpdate) { lock.withLock { updates.append(u) } }
            func recordTidy(_ s: String) { lock.withLock { tidiedInputs.append(s) } }
            func snapshot() -> (updates: [LiveTranscriptUpdate], tidied: [String]) {
                lock.withLock { (updates, tidiedInputs) }
            }
        }

        let recorder = Recorder()
        let detector: LanguageRouter.Detector = { _ in [("en", 0.98)] }
        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: true,
            speechModel: .cohereTranscribe2Nano,
            speechLanguage: .auto,
            autoRouteCleanupByLanguage: true,
            minimumAutoWords: 4,
            languageDetector: detector,
            tidyHandler: { text, _, _ in
                recorder.recordTidy(text)
                return text.replacingOccurrences(of: "um ", with: "")
            }
        )

        final class Phase: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func set(_ v: Int) { lock.withLock { value = v } }
            var current: Int { lock.withLock { value } }
        }
        let phase = Phase()

        let tightWindowConfig = LiveRollingConfig(
            chunkerConfig: LiveRollingConfig.cohereNano.chunkerConfig,
            minimumHypothesisSamples: LiveRollingConfig.cohereNano.minimumHypothesisSamples,
            minimumHypothesisSpeechSamples: LiveRollingConfig.cohereNano.minimumHypothesisSpeechSamples,
            hypothesisStepSamples: LiveRollingConfig.cohereNano.hypothesisStepSamples,
            pauseFlushSilenceSamples: LiveRollingConfig.cohereNano.pauseFlushSilenceSamples,
            minimumPauseFlushDeltaSamples: LiveRollingConfig.cohereNano.minimumPauseFlushDeltaSamples,
            liveTaggerWindowMaxChars: 60,
            liveTaggerWindowHardMaxChars: 120
        )
        let session = LiveRollingTranscriptionSession(
            config: tightWindowConfig,
            refiner: refiner,
            transcribe: { _ in
                switch phase.current {
                case 0: return "um this is the first spoken chunk here."
                case 1: return "um second chunk after a long pause."
                default: return "um third chunk after another long pause."
                }
            },
            onUpdate: { recorder.appendUpdate($0) }
        )

        // Chunk 0: speak 4.2s, then pause 6.0s (commits chunk 0 + extended idle silence)
        phase.set(0)
        session.enqueue(makeSpeechSamples(durationSeconds: 4.2))
        session.enqueue(makeSilenceSamples(durationSeconds: 6.0))
        let d1 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot().updates.contains(where: { $0.committed == "this is the first spoken chunk here." }) && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.snapshot().updates.contains(where: { $0.committed == "this is the first spoken chunk here." }))

        // Chunk 1: speak 4.2s after 6s pause, then pause 7.0s (commits chunk 1 + extended idle silence)
        phase.set(1)
        session.enqueue(makeSpeechSamples(durationSeconds: 4.2))
        session.enqueue(makeSilenceSamples(durationSeconds: 7.0))
        let d2 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot().updates.contains(where: { $0.committed.contains("second chunk after a long pause.") }) && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.snapshot().updates.contains(where: { $0.committed == "this is the first spoken chunk here. second chunk after a long pause." }))

        // Chunk 2: speak 1.2s after 7s pause -> live hypothesis STILL streams cleanly!
        phase.set(2)
        session.enqueue(makeSpeechSamples(durationSeconds: 1.2))
        let d3 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot().updates.contains(where: { $0.volatile == "third chunk after another long pause." }) && ContinuousClock.now < d3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = recorder.snapshot()
        XCTAssertEqual(
            snap.updates.last?.fullText,
            "this is the first spoken chunk here. second chunk after a long pause. third chunk after another long pause."
        )
        // Verify Tagger only ran within the rolling window (chunk 0 froze past the 60-char budget before chunk 2 arrived)
        XCTAssertFalse(snap.tidied.contains(where: { $0.contains("first spoken chunk") && $0.contains("third chunk") }))

        let finalResult = try await session.finishWithChunks()
        XCTAssertEqual(finalResult.chunks.count, 3)
    }

    func testRollingSessionBacktracksAcrossCommittedChunkBoundaries() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var updates: [LiveTranscriptUpdate] = []
            func append(_ u: LiveTranscriptUpdate) { lock.withLock { updates.append(u) } }
            var snapshot: [LiveTranscriptUpdate] { lock.withLock { updates } }
        }
        final class Phase: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func set(_ v: Int) { lock.withLock { value = v } }
            var current: Int { lock.withLock { value } }
        }

        let recorder = Recorder()
        let phase = Phase()
        let detector: LanguageRouter.Detector = { _ in [("en", 0.98)] }
        let refiner = LiveTranscriptRefiner(
            dictionary: [],
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            tidierPrepared: true,
            speechModel: .cohereTranscribe2Nano,
            speechLanguage: .english,
            autoRouteCleanupByLanguage: true,
            languageDetector: detector,
            seamAwareTidyHandler: { text, _, _, _ in
                // Simulate Tagger deleting the sentence immediately before "Um, not scratch that."
                let out = text.replacingOccurrences(
                    of: #"(?i)\s*we need to be able to tweak\.?\s+um,?\s+not scratch that\.?"#,
                    with: "",
                    options: .regularExpression
                )
                return out.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        )

        let fastChunkerConfig = StreamingChunker.Config(
            minChunkDuration: 0.6,
            pauseDuration: 0.3,
            longPauseDuration: 0.8,
            softSplitStartDuration: 4.0,
            softPauseDuration: 0.2,
            maxChunkDuration: 6.0
        )
        let config = LiveRollingConfig(
            chunkerConfig: fastChunkerConfig,
            minimumHypothesisSamples: 5_600,
            minimumHypothesisSpeechSamples: 2_560,
            hypothesisStepSamples: 5_600,
            pauseFlushSilenceSamples: 3_200,
            minimumPauseFlushDeltaSamples: 1_600,
            liveTaggerWindowMaxChars: 80,
            liveTaggerWindowHardMaxChars: 200
        )
        let session = LiveRollingTranscriptionSession(
            config: config,
            refiner: refiner,
            transcribe: { _ in
                switch phase.current {
                case 0: return "We need to be able to do things like power off."
                case 1: return "We need to be able to tweak."
                case 2: return "Um, not scratch that."
                default: return "We need to be able to caffeinate."
                }
            },
            onUpdate: { recorder.append($0) }
        )

        // Chunk 0
        phase.set(0)
        session.enqueue(makeSpeechSamples(durationSeconds: 0.7))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.4))
        let d0 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot.contains(where: { $0.fullText.contains("power off.") }) && ContinuousClock.now < d0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.snapshot.contains(where: { $0.fullText.contains("power off.") }))

        // Chunk 1 (abandoned sentence)
        phase.set(1)
        session.enqueue(makeSpeechSamples(durationSeconds: 0.7))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.4))
        let d1 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot.contains(where: { $0.fullText.contains("tweak.") }) && ContinuousClock.now < d1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(recorder.snapshot.contains(where: { $0.fullText.contains("tweak.") }))

        // Chunk 2 (backtrack cue deletes chunk 1 live!)
        phase.set(2)
        session.enqueue(makeSpeechSamples(durationSeconds: 0.7))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.4))
        let d2 = ContinuousClock.now + .seconds(2)
        while !(recorder.snapshot.last.map { $0.volatile.isEmpty && !$0.fullText.contains("tweak") && !$0.fullText.contains("scratch that") } ?? false) && ContinuousClock.now < d2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterBacktrack = recorder.snapshot.last
        XCTAssertNotNil(afterBacktrack)
        XCTAssertFalse(afterBacktrack?.fullText.contains("tweak") ?? true, "Expected backtrack to delete chunk 1 live, got: \(afterBacktrack?.fullText ?? "")")
        XCTAssertFalse(afterBacktrack?.fullText.contains("scratch that") ?? true, "Expected backtrack cue to be removed live, got: \(afterBacktrack?.fullText ?? "")")

        // Chunk 3 (continuation triggers window eviction; deleted text must never be resurrected!)
        phase.set(3)
        session.enqueue(makeSpeechSamples(durationSeconds: 0.7))
        session.enqueue(makeSilenceSamples(durationSeconds: 0.4))
        let d3 = ContinuousClock.now + .seconds(2)
        while !recorder.snapshot.contains(where: { $0.volatile.isEmpty && $0.fullText.contains("caffeinate.") }) && ContinuousClock.now < d3 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let updates = recorder.snapshot
        let last = updates.last
        XCTAssertNotNil(last)
        XCTAssertFalse(last?.fullText.contains("tweak") ?? true)
        XCTAssertFalse(last?.fullText.contains("scratch that") ?? true)
        XCTAssertTrue(last?.fullText.contains("power off") ?? false)
        XCTAssertTrue(last?.fullText.contains("caffeinate.") ?? false)

        // Verify committed + volatile always reconstructs fullText (for Quill live editor compatibility)
        for u in updates {
            let reconstructed: String
            if !u.committed.isEmpty && !u.volatile.isEmpty {
                reconstructed = u.committed + " " + u.volatile
            } else if !u.committed.isEmpty {
                reconstructed = u.committed
            } else {
                reconstructed = u.volatile
            }
            XCTAssertEqual(reconstructed, u.fullText, "committed + volatile diverged from fullText: \(u)")
        }

        _ = try await session.finishWithChunks()
    }

    func testKeystrokePatchBacktrackCapAllowsShorteningAndPreservesEarlyCommaContinuation() {
        // 1. 75-char backtrack shortening succeeds with expanded backtrack cap
        let prefix = "We need to be able to do things like power off the system. "
        let abandoned = "We need to be able to tweak. Um, not scratch that. We need to be able to..."
        let renderedBacktrack = prefix + abandoned // abandoned is 75 chars
        let backtrackTarget = prefix
        let backtrackPatch = LiveTextPatcher.keystrokePatch(
            from: renderedBacktrack,
            to: backtrackTarget,
            maxBackspaces: 48,
            allowTailContinuation: true,
            maxBacktrackBackspaces: 160
        )
        XCTAssertFalse(backtrackPatch.exceededSafetyCap)
        XCTAssertEqual(backtrackPatch.backspaceCount, abandoned.count)
        XCTAssertEqual(backtrackPatch.insertedText, "")
        XCTAssertEqual(applyKeystrokePatch(backtrackPatch, to: renderedBacktrack), backtrackTarget)

        // 2. 70-char tail replacement with no shared tail anchor succeeds with expanded backtrack cap
        let oldTail = String(repeating: "a", count: 70)
        let newTail = String(repeating: "b", count: 70)
        let replacePatch = LiveTextPatcher.keystrokePatch(
            from: prefix + oldTail,
            to: prefix + newTail,
            maxBackspaces: 48,
            allowTailContinuation: true,
            maxBacktrackBackspaces: 160
        )
        XCTAssertFalse(replacePatch.exceededSafetyCap)
        XCTAssertEqual(replacePatch.backspaceCount, 70)
        XCTAssertEqual(replacePatch.insertedText, newTail)
        XCTAssertEqual(applyKeystrokePatch(replacePatch, to: prefix + oldTail), prefix + newTail)

        // 3. Early comma insertion AND early comma deletion >48 chars back still use 0-backspace tail continuation
        let withoutComma = "So I was testing this out in Discord and it seems to be working pretty well so far."
        let withComma = "So, I was testing this out in Discord and it seems to be working pretty well so far."

        let insertComma = LiveTextPatcher.keystrokePatch(
            from: withoutComma,
            to: withComma,
            maxBackspaces: 48,
            allowTailContinuation: true,
            maxBacktrackBackspaces: 160
        )
        XCTAssertFalse(insertComma.exceededSafetyCap)
        XCTAssertEqual(insertComma.backspaceCount, 0)
        XCTAssertEqual(insertComma.insertedText, "")
        XCTAssertEqual(insertComma.sanitizedFullText, withoutComma)

        let deleteComma = LiveTextPatcher.keystrokePatch(
            from: withComma,
            to: withoutComma,
            maxBackspaces: 48,
            allowTailContinuation: true,
            maxBacktrackBackspaces: 160
        )
        XCTAssertFalse(deleteComma.exceededSafetyCap)
        XCTAssertEqual(deleteComma.backspaceCount, 0)
        XCTAssertEqual(deleteComma.insertedText, "")
        XCTAssertEqual(deleteComma.sanitizedFullText, withComma)

        // 4. Backtrack across a newline or multi-scalar ZWJ emoji is still blocked
        let newlineBacktrack = LiveTextPatcher.keystrokePatch(
            from: "First line\n" + abandoned,
            to: "First line ",
            maxBackspaces: 48,
            allowTailContinuation: false,
            maxBacktrackBackspaces: 160
        )
        XCTAssertTrue(newlineBacktrack.exceededSafetyCap)

        let zwjBacktrack = LiveTextPatcher.keystrokePatch(
            from: "Start 👨‍👩‍👧‍👦 " + abandoned,
            to: "Start ",
            maxBackspaces: 48,
            allowTailContinuation: false,
            maxBacktrackBackspaces: 160
        )
        XCTAssertTrue(zwjBacktrack.exceededSafetyCap)
    }

    func testIsAcceptableFinalTailDivergence() {
        // Pure punctuation/casing difference (even >20 chars across a long transcript) is acceptable
        let unpunct = String(repeating: "hello world ", count: 30) + "done"
        let punct = String(repeating: "Hello, world! ", count: 30) + "Done."
        XCTAssertTrue(abs(punct.count - unpunct.count) > 20)
        XCTAssertTrue(LiveTextPatcher.isAcceptableFinalTailDivergence(resultingText: unpunct, authoritativeFinal: punct))

        // Small 1-word filler drop within limits is acceptable
        XCTAssertTrue(LiveTextPatcher.isAcceptableFinalTailDivergence(
            resultingText: "we should um ship this tomorrow",
            authoritativeFinal: "We should ship this tomorrow."
        ))

        // Dropped 100-char backtrack is NOT acceptable
        let withAbandoned = "We need power off. We need to be able to tweak. Um, not scratch that. We need to be able to edit. Nope, scratch that. We need caffeinate."
        let backtracked = "We need power off. We need caffeinate."
        XCTAssertFalse(LiveTextPatcher.isAcceptableFinalTailDivergence(
            resultingText: withAbandoned,
            authoritativeFinal: backtracked
        ))

        // Same-length 5-word clause replacement is NOT acceptable
        XCTAssertFalse(LiveTextPatcher.isAcceptableFinalTailDivergence(
            resultingText: "alpha bravo charlie delta echo end",
            authoritativeFinal: "one two three four five end"
        ))
    }
}
