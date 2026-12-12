import AVFoundation
import XCTest
@testable import CorvanibCore

private struct StubTidier: TextTidying {
    var result: String?
    var failure: String?
    func prepare() async throws {}
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        if let failure { throw CoreError.message(failure) }
        return result ?? text
    }
}

private actor SpyTidier: TextTidying {
    var prepareCount = 0
    var downloadCount = 0
    var unloadCount = 0
    var tidyCount = 0
    var prepareFailure: String?
    var tidyResult: String?
    var isPrepared = false

    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        downloadCount += 1
        if let prepareFailure { throw CoreError.message(prepareFailure) }
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        prepareCount += 1
        if let prepareFailure { throw CoreError.message(prepareFailure) }
        isPrepared = true
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        guard isPrepared else { throw CoreError.message("Tidy model is not prepared.") }
        tidyCount += 1
        return tidyResult ?? text
    }

    func unload() async {
        unloadCount += 1
        isPrepared = false
    }

    func setPrepareFailure(_ message: String?) { prepareFailure = message }
    func setTidyResult(_ text: String?) { tidyResult = text }
}

private actor SpeechLoaderSpy {
    var loadedModels: [SpeechModel] = []
    func record(_ model: SpeechModel) { loadedModels.append(model) }
}

private final class CountingTidier: TextTidying, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var unloads: Int { lock.lock(); defer { lock.unlock() }; return count }
    func prepare() async throws {}
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
    func unload() async { lock.withLock { count += 1 } }
}

final class PipelineTests: XCTestCase {
    func testRecordingLimitsMatchFluidAudio() {
        XCTAssertEqual(PipelineRules.minimumSamples, 4_800, "0.3 s at 16 kHz, the shortest audio FluidAudio accepts")
        XCTAssertEqual(PipelineRules.maximumSamples, 5 * 60 * 16_000)
        XCTAssertEqual(Double(PipelineRules.maximumSamples) / Double(PipelineRules.sampleRate), 300)
    }
    func testMaximumDurationMatchesSampleLimit() {
        XCTAssertEqual(DictationPipeline.maximumDuration, 300)
        XCTAssertEqual(DictationPipeline.maximumDuration * Double(PipelineRules.sampleRate), Double(PipelineRules.maximumSamples))
    }
    func testTimerCountsUpBeforeTheWarning() {
        for (elapsed, text) in [(0.0, "0:00"), (4.9, "0:04"), (65, "1:05"), (269.9, "4:29")] {
            let c = ListeningCountdown(elapsed: elapsed)
            XCTAssertFalse(c.isWarning, "\(elapsed)")
            XCTAssertEqual(c.formatted, text)
        }
    }
    func testWarningStartsAtThirtySecondsRemaining() {
        let c = ListeningCountdown(elapsed: 270)
        XCTAssertTrue(c.isWarning)
        XCTAssertEqual(c.remainingSeconds, 30)
        XCTAssertEqual(c.formatted, "-0:30")
        XCTAssertEqual(ListeningCountdown(elapsed: 270, limit: 300, warningThreshold: 20).formatted, "4:30")
    }
    func testFinalSecondsCountDown() {
        XCTAssertEqual(ListeningCountdown(elapsed: 271).formatted, "-0:29")
        XCTAssertEqual(ListeningCountdown(elapsed: 290.5).formatted, "-0:10")
        XCTAssertEqual(ListeningCountdown(elapsed: 299.2).remainingSeconds, 1)
    }
    func testCountdownClampsAtZero() {
        for elapsed in [300.0, 301, 10_000] {
            let c = ListeningCountdown(elapsed: elapsed)
            XCTAssertTrue(c.isWarning)
            XCTAssertEqual(c.remainingSeconds, 0)
            XCTAssertEqual(c.formatted, "-0:00")
        }
        XCTAssertEqual(ListeningCountdown(elapsed: -5).formatted, "0:00")
    }
    func testWarningFollowsThePipelineLimit() {
        let limit = Double(PipelineRules.maximumSamples) / Double(PipelineRules.sampleRate)
        XCTAssertFalse(ListeningCountdown(elapsed: limit - 31).isWarning)
        XCTAssertTrue(ListeningCountdown(elapsed: limit - 30).isWarning)
    }
    func testShortAudioIsNotTranscribable() {
        XCTAssertFalse(PipelineRules.isTranscribable(0))
        XCTAssertFalse(PipelineRules.isTranscribable(PipelineRules.minimumSamples - 1))
        XCTAssertTrue(PipelineRules.isTranscribable(PipelineRules.minimumSamples))
        XCTAssertTrue(PipelineRules.isTranscribable(PipelineRules.minimumSamples + 1))
    }
    func testCaptureStopsAcceptingAtTheCap() {
        XCTAssertTrue(PipelineRules.accepts(0))
        XCTAssertTrue(PipelineRules.accepts(PipelineRules.maximumSamples - 1))
        XCTAssertFalse(PipelineRules.accepts(PipelineRules.maximumSamples))
        XCTAssertFalse(PipelineRules.accepts(PipelineRules.maximumSamples + 1))
    }
    func testOvertakenStartIsNotCurrent() {
        XCTAssertTrue(PipelineRules.isCurrent(start: 3, current: 3))
        XCTAssertFalse(PipelineRules.isCurrent(start: 3, current: 4), "a stop or cancel bumped the token while start() waited")
    }
    func testResultKeepsTheOldInitializerAndReportsCleanupDuration() {
        let plain = DictationResult(raw: "a", final: "a")
        XCTAssertNil(plain.cleanupFailure); XCTAssertNil(plain.cleanupDuration)
        let timed = DictationResult(raw: "a", final: "b", cleanupFailure: "boom", cleanupDuration: 0.25)
        XCTAssertEqual(timed.cleanupFailure, "boom"); XCTAssertEqual(timed.cleanupDuration, 0.25)
    }
    func testTidyFallsBackToTheTranscriptWhenCleanupFails() async throws {
        let tidied = try await DictationPipeline.tidy("hello there", using: StubTidier(failure: "model exploded"), dictionary: [], level: .balanced)
        XCTAssertEqual(tidied.text, "hello there")
        XCTAssertEqual(tidied.failure, "model exploded")
        XCTAssertGreaterThanOrEqual(tidied.duration, 0)
    }
    func testTidyReturnsTheCleanedText() async throws {
        let tidied = try await DictationPipeline.tidy("um hello", using: StubTidier(result: "Hello."), dictionary: [], level: .balanced)
        XCTAssertEqual(tidied.text, "Hello."); XCTAssertNil(tidied.failure)
        XCTAssertGreaterThanOrEqual(tidied.duration, 0)
    }
    func testStopWithNothingRecordingIsANoOp() async throws {
        let pipeline = DictationPipeline(tidier: StubTidier())
        let result = try await pipeline.stop()
        XCTAssertEqual(result.raw, ""); XCTAssertEqual(result.final, "")
        XCTAssertNil(result.cleanupDuration)
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
    }
    func testRepeatedStopStaysANoOp() async throws {
        let pipeline = DictationPipeline(tidier: StubTidier())
        _ = try await pipeline.stop()
        let second = try await pipeline.stop()
        XCTAssertEqual(second.final, "")
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
    }
    func testCancelReturnsToIdle() async throws {
        let pipeline = DictationPipeline(tidier: StubTidier())
        await pipeline.cancel()
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
        let result = try await pipeline.stop()
        XCTAssertEqual(result.final, "")
    }
    func testCancelFromListeningReturnsToIdle() async {
        let pipeline = DictationPipeline(tidier: StubTidier())
        await pipeline.setState(.listening)
        await pipeline.cancel()
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
    }
    func testStopWhileWaitingForMicrophoneReturnsToIdle() async throws {
        let pipeline = DictationPipeline(tidier: StubTidier())
        await pipeline.setState(.listening)
        let result = try await pipeline.stop()
        XCTAssertEqual(result.final, "")
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
    }
    func testStartWithoutModelsThrowsModelsNotReady() async {
        let pipeline = DictationPipeline(tidier: StubTidier())
        do { try await pipeline.start(); XCTFail("start() must need a prepared model") }
        catch let error as DictationError {
            XCTAssertEqual(error.kind, .modelsNotReady)
            XCTAssertTrue(error.message.contains("Prepare models"))
        } catch { XCTFail("start() must throw a DictationError, got \(error)") }
        let state = await latestState(of: pipeline)
        XCTAssertEqual(state, .idle)
    }
    func testInitAppliesNonDefaultSpeechModelWithoutStartupRace() async throws {
        let tidier = SpyTidier()
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, speechModel: .parakeetUltra, cleanupEnabled: false, cleanupLevel: .strict) { model in
            await speech.record(model)
        }
        try await pipeline.prepare()
        let loaded = await speech.loadedModels
        XCTAssertEqual(loaded, [.parakeetUltra])
        let prepared = await tidier.prepareCount
        XCTAssertEqual(prepared, 0, "clean-up is disabled so the tidier must not be prepared")
    }
    func testCohereDownloadProgressMappingScalesAndClamps() {
        XCTAssertEqual(PipelineRules.cohereDownloadFraction(-0.1), 0, accuracy: 0.0001)
        XCTAssertEqual(PipelineRules.cohereDownloadFraction(0), 0, accuracy: 0.0001)
        XCTAssertEqual(PipelineRules.cohereDownloadFraction(0.25), 0.475, accuracy: 0.0001)
        XCTAssertEqual(PipelineRules.cohereDownloadFraction(0.5), 0.95, accuracy: 0.0001)
        XCTAssertEqual(PipelineRules.cohereDownloadFraction(1.0), 0.95, accuracy: 0.0001)
    }
    func testCohereOptionsChangeWithoutUnloadingSpeechModel() async throws {
        let tidier = SpyTidier()
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, speechModel: .cohereTranscribe2Nano, cleanupEnabled: false, transcriptMode: .verbatim, speechLanguage: .auto) { model in
            await speech.record(model)
        }
        try await pipeline.prepare()
        await pipeline.setTranscriptMode(.clean)
        await pipeline.setSpeechLanguage(.japanese)
        let stillLoaded = await pipeline.isSpeechLoaded
        XCTAssertTrue(stillLoaded, "changing Cohere transcript mode or language takes effect per call and must not unload the model")
        try await pipeline.prepare()
        let loaded = await speech.loadedModels
        XCTAssertEqual(loaded, [.cohereTranscribe2Nano])
    }
    func testPrepareSkipsCleanupWhenDisabledAndUnloadsWhenTurnedOff() async throws {
        let tidier = SpyTidier()
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, cleanupEnabled: false) { model in
            await speech.record(model)
        }
        try await pipeline.prepare()
        var prepareCount = await tidier.prepareCount
        var unloadCount = await tidier.unloadCount
        var speechLoads = await speech.loadedModels.count
        XCTAssertEqual(prepareCount, 0)
        XCTAssertEqual(unloadCount, 0)
        XCTAssertEqual(speechLoads, 1)

        // Turning clean-up on and preparing loads only the clean-up model without reloading speech.
        await pipeline.setCleanupEnabled(true)
        try await pipeline.prepare()
        prepareCount = await tidier.prepareCount
        speechLoads = await speech.loadedModels.count
        XCTAssertEqual(prepareCount, 1)
        XCTAssertEqual(speechLoads, 1)

        // Turning clean-up off unloads the clean-up model to free GPU memory.
        await pipeline.setCleanupEnabled(false)
        unloadCount = await tidier.unloadCount
        XCTAssertEqual(unloadCount, 1)
    }
    func testTidyPreparedLoadsCleanupOnDemandAndFallsBackOnPrepareFailure() async throws {
        let tidier = SpyTidier()
        await tidier.setTidyResult("Hello.")
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, cleanupEnabled: false) { model in
            await speech.record(model)
        }
        try await pipeline.prepare()
        await pipeline.setCleanupEnabled(true)

        let tidied = try await pipeline.tidyPrepared("um hello", dictionary: [], level: .balanced)
        XCTAssertEqual(tidied.text, "Hello.")
        XCTAssertNil(tidied.failure)
        let prepareCount = await tidier.prepareCount
        let tidyCount = await tidier.tidyCount
        XCTAssertEqual(prepareCount, 1)
        XCTAssertEqual(tidyCount, 1)

        // If clean-up was unloaded and preparing fails, tidyPrepared falls back to the raw transcript.
        await pipeline.setCleanupEnabled(false)
        await pipeline.setCleanupEnabled(true)
        await tidier.setPrepareFailure("offline")
        let fallback = try await pipeline.tidyPrepared("raw transcript", dictionary: [], level: .balanced)
        XCTAssertEqual(fallback.text, "raw transcript")
        XCTAssertEqual(fallback.failure, "offline")
    }
    func testUnloadIfIdleFreesTheModelsWhenIdle() async throws {
        let tidier = SpyTidier()
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, cleanupEnabled: true) { model in
            await speech.record(model)
        }
        try await pipeline.prepare()
        let unloaded = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertTrue(unloaded)
        let unloads = await tidier.unloadCount
        XCTAssertEqual(unloads, 1)
        let loaded = await pipeline.isLoaded
        XCTAssertFalse(loaded)
        // Next prepare() must reload both speech and clean-up models rather than treating them as still ready.
        try await pipeline.prepare()
        let speechLoads = await speech.loadedModels.count
        let tidierPrepares = await tidier.prepareCount
        XCTAssertEqual(speechLoads, 2)
        XCTAssertEqual(tidierPrepares, 2)
    }
    func testUnloadIfIdleAlsoWorksAfterAnError() async {
        let tidier = CountingTidier()
        let pipeline = DictationPipeline(tidier: tidier)
        await pipeline.setState(.error(DictationError(.other, "boom")))
        let unloaded = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertTrue(unloaded)
        XCTAssertEqual(tidier.unloads, 1)
    }
    func testUnloadIfIdleRefusesWhileBusy() async {
        for state in [DictationState.preparing, .listening, .transcribing, .tidying] {
            let tidier = CountingTidier()
            let pipeline = DictationPipeline(tidier: tidier)
            await pipeline.setState(state)
            let unloaded = await pipeline.unloadIfIdle(reason: "test")
            XCTAssertFalse(unloaded, "\(state) must keep its models")
            XCTAssertEqual(tidier.unloads, 0)
        }
    }
    func testOnlyIdleAndErrorStatesMayUnload() {
        XCTAssertTrue(PipelineRules.canUnload(in: .idle))
        XCTAssertTrue(PipelineRules.canUnload(in: .error(DictationError(.other, "x"))))
        for state in [DictationState.preparing, .listening, .transcribing, .tidying] { XCTAssertFalse(PipelineRules.canUnload(in: state)) }
    }
    func testStartAfterUnloadAsksForPrepare() async {
        let pipeline = DictationPipeline(tidier: CountingTidier())
        await pipeline.unloadIfIdle(reason: "test")
        do { try await pipeline.start(); XCTFail("start() must need the models reloaded") }
        catch let error as DictationError { XCTAssertEqual(error.kind, .modelsNotReady) }
        catch { XCTFail("unexpected \(error)") }
    }
    func testIdleUnloadTimeoutOptions() {
        XCTAssertEqual(IdleUnloadTimeout.allCases.map(\.rawValue), [0, 15, 30, 60], "raw values are idle minutes and are persisted")
        XCTAssertEqual(IdleUnloadTimeout.default, .never)
        XCTAssertNil(IdleUnloadTimeout.never.interval)
        XCTAssertEqual(IdleUnloadTimeout.fifteenMinutes.interval, .seconds(900))
        XCTAssertEqual(IdleUnloadTimeout.oneHour.interval, .seconds(3600))
        XCTAssertNil(IdleUnloadTimeout(rawValue: 7))
    }
    func testDownloadCleanupModelDownloadsWithoutLoadingWhenCleanupDisabled() async throws {
        let tidier = SpyTidier()
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, cleanupEnabled: false) { model in
            await speech.record(model)
        }
        try await pipeline.downloadCleanupModel()
        let downloads = await tidier.downloadCount
        let prepares = await tidier.prepareCount
        let unloads = await tidier.unloadCount
        let speechLoads = await speech.loadedModels.count
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(prepares, 0, "download-only with clean-up off must not load the model into GPU memory")
        XCTAssertEqual(unloads, 0)
        XCTAssertEqual(speechLoads, 0)
    }
    func testPrepareProgressCarriesTypedTargetAndStage() {
        let progress = PrepareProgress(phase: "Downloading Corvanib Clean 1.7B (Q8)", fractionCompleted: 0.5, target: .cleanup(.corvanibClean1_7B), stage: .downloading)
        XCTAssertEqual(progress.target, .cleanup(.corvanibClean1_7B))
        XCTAssertEqual(progress.stage, .downloading)
        XCTAssertEqual(progress.description, "Downloading Corvanib Clean 1.7B (Q8) — 50%")
    }
    func testAudioDownmixerMixesMultiChannelInputIntoMono() throws {
        // Mono passes through untouched.
        let monoFmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let monoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: 4))
        monoBuf.frameLength = 4
        monoBuf.floatChannelData![0][0] = 0.75
        XCTAssertTrue(AudioDownmixer.mixToMono(monoBuf) === monoBuf)

        // Stereo with mic on channel 2 (channel 0 silent) preserves signal instead of dropping it.
        let stereoFmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let stereoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoFmt, frameCapacity: 4))
        stereoBuf.frameLength = 4
        for i in 0..<4 {
            stereoBuf.floatChannelData![0][i] = 0
            stereoBuf.floatChannelData![1][i] = 0.8
        }
        let mixed = try XCTUnwrap(AudioDownmixer.mixToMono(stereoBuf))
        XCTAssertEqual(mixed.format.channelCount, 1)
        XCTAssertEqual(mixed.frameLength, 4)
        XCTAssertEqual(mixed.floatChannelData![0][0], 0.4, accuracy: 0.0001)

        // Equal full-scale stereo averages without clipping.
        for i in 0..<4 {
            stereoBuf.floatChannelData![0][i] = 1.0
            stereoBuf.floatChannelData![1][i] = 1.0
        }
        let clippedCheck = try XCTUnwrap(AudioDownmixer.mixToMono(stereoBuf))
        XCTAssertEqual(clippedCheck.floatChannelData![0][0], 1.0, accuracy: 0.0001)
    }
    func testPrepareLoadsSpeechAndCleanupInParallelAndShortCircuitsWhenAlreadyPrepared() async throws {
        actor OverlapProbe {
            private var inFlight = 0
            private(set) var maxConcurrent = 0
            func enter() {
                inFlight += 1
                if inFlight > maxConcurrent { maxConcurrent = inFlight }
            }
            func leave() { inFlight -= 1 }
        }
        actor SlowTidier: TextTidying {
            let probe: OverlapProbe
            private(set) var prepareCount = 0
            init(probe: OverlapProbe) { self.probe = probe }
            func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
                prepareCount += 1
                await probe.enter()
                try await Task.sleep(for: .milliseconds(80))
                await probe.leave()
            }
            func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
        }

        let probe = OverlapProbe()
        let tidier = SlowTidier(probe: probe)
        let speech = SpeechLoaderSpy()
        let pipeline = DictationPipeline(tidier: tidier, cleanupEnabled: true) { model in
            await speech.record(model)
            await probe.enter()
            try await Task.sleep(for: .milliseconds(80))
            await probe.leave()
        }

        let initiallyPrepared = await pipeline.isPrepared
        XCTAssertFalse(initiallyPrepared)

        try await pipeline.prepare()
        let maxConcurrent = await probe.maxConcurrent
        XCTAssertEqual(maxConcurrent, 2, "speech and clean-up preparation should overlap when both are ready locally")
        let preparedNow = await pipeline.isPrepared
        XCTAssertTrue(preparedNow)

        // Calling prepare() again while already prepared must short-circuit without reloading.
        try await pipeline.prepare()
        let speechLoads = await speech.loadedModels.count
        let tidierPrepares = await tidier.prepareCount
        XCTAssertEqual(speechLoads, 1)
        XCTAssertEqual(tidierPrepares, 1)
    }
    private func latestState(of pipeline: DictationPipeline) async -> DictationState? {
        let stream = await pipeline.state
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
