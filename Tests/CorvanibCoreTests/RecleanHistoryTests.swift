import XCTest
@testable import CorvanibCore

private actor RecleanSpyTidier: TextTidying {
    let label: String
    var prepareCount = 0
    var tidyCount = 0
    var unloadCount = 0
    var receivedInputs: [String] = []
    var failure: String?

    init(label: String, failure: String? = nil) {
        self.label = label
        self.failure = failure
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        prepareCount += 1
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        tidyCount += 1
        receivedInputs.append(text)
        if let failure { throw CoreError.message(failure) }
        return "[\(label)] \(text)"
    }

    func unload() async {
        unloadCount += 1
    }
}

final class RecleanHistoryTests: XCTestCase {
    // MARK: - DictationHistoryEntry Metadata & In-Place Mutations

    func testEntryTracksCleanupMetadataAndDefaultsSafely() {
        let cleaned = DictationHistoryEntry(
            text: "Hello, world.",
            raw: "um hello world",
            cleanupModel: .corvanibTagger68M
        )
        XCTAssertEqual(cleaned.cleanupModel, .corvanibTagger68M)
        XCTAssertFalse(cleaned.isRaw)
        XCTAssertTrue(cleaned.hasDistinctRaw)
        XCTAssertEqual(cleaned.rawTranscript, "um hello world")
        XCTAssertNil(cleaned.cleanupSkippedReason)

        let rawOnly = DictationHistoryEntry(text: "hello world")
        XCTAssertNil(rawOnly.cleanupModel)
        XCTAssertTrue(rawOnly.isRaw)
        XCTAssertFalse(rawOnly.hasDistinctRaw)
        XCTAssertEqual(rawOnly.rawTranscript, "hello world")

        let skipped = DictationHistoryEntry(
            text: "Bonjour tout le monde.",
            raw: "Bonjour tout le monde.",
            cleanupModel: nil,
            isRaw: true,
            cleanupSkippedReason: "French detected — skipped English-only Clean Tagger (68M) (dictionary applied)"
        )
        XCTAssertTrue(skipped.isRaw)
        XCTAssertNotNil(skipped.cleanupSkippedReason)
    }

    func testHistoryUpdateReplacesInPlacePreservingIDRawAndDate() {
        var history = DictationHistory(limit: 5)
        let originalDate = Date(timeIntervalSince1970: 1_700_000_000)
        let first = history.record("Hello world.", raw: "um hello world", at: originalDate, cleanupModel: .corvanibTagger68M)
        let second = history.record("Second entry.", raw: "second entry", cleanupModel: .corvanibTagger68M)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)

        let updated = history.update(
            id: first!.id,
            text: "Hello, world!",
            cleanupModel: .corvanibClean1_7B,
            isRaw: false
        )
        XCTAssertEqual(updated?.id, first?.id)
        XCTAssertEqual(updated?.text, "Hello, world!")
        XCTAssertEqual(updated?.raw, "um hello world")
        XCTAssertEqual(updated?.date, originalDate)
        XCTAssertEqual(updated?.cleanupModel, .corvanibClean1_7B)
        XCTAssertEqual(updated?.isRaw, false)
        // Entry order is preserved (second stays at index 0, first stays at index 1).
        XCTAssertEqual(history.entries[0].id, second?.id)
        XCTAssertEqual(history.entries[1].text, "Hello, world!")
    }

    func testHistoryUpdatePreservesOriginalTextAsRawWhenRawWasNil() {
        var history = DictationHistory(limit: 5)
        let rawEntry = history.record("um original raw dictation")!
        XCTAssertNil(rawEntry.raw)
        XCTAssertTrue(rawEntry.isRaw)

        let recleaned = history.update(
            id: rawEntry.id,
            text: "Original raw dictation.",
            cleanupModel: .corvanibClean1_7B,
            isRaw: false
        )!
        XCTAssertEqual(recleaned.raw, "um original raw dictation")
        XCTAssertTrue(recleaned.hasDistinctRaw)
        XCTAssertEqual(recleaned.cleanupModel, .corvanibClean1_7B)
        XCTAssertFalse(recleaned.isRaw)
    }

    func testHistoryUpdateRejectsBlankTextOrUnknownID() {
        var history = DictationHistory(limit: 5)
        let entry = history.record("Hello.", raw: "hello", cleanupModel: .corvanibTagger68M)!
        XCTAssertNil(history.update(id: entry.id, text: "   \n ", cleanupModel: .corvanibClean1_7B, isRaw: false))
        XCTAssertNil(history.update(id: UUID(), text: "Other", cleanupModel: .corvanibClean1_7B, isRaw: false))
        XCTAssertEqual(history.entries[0].text, "Hello.")
    }

    func testRevertToRawKeepsRawTranscriptForLaterReclean() {
        var history = DictationHistory(limit: 5)
        let entry = history.record(
            "Hello, world.",
            raw: "uh hello world",
            cleanupModel: .corvanibTagger68M
        )!

        let reverted = history.revertToRaw(id: entry.id)!
        XCTAssertEqual(reverted.id, entry.id)
        XCTAssertEqual(reverted.text, "uh hello world")
        XCTAssertEqual(reverted.raw, "uh hello world")
        XCTAssertNil(reverted.cleanupModel)
        XCTAssertTrue(reverted.isRaw)
        XCTAssertFalse(reverted.hasDistinctRaw)

        // Still re-cleanable afterwards.
        let recleaned = history.update(
            id: reverted.id,
            text: "Hello, world!",
            cleanupModel: .corvanibClean1_7B,
            isRaw: false
        )!
        XCTAssertEqual(recleaned.text, "Hello, world!")
        XCTAssertEqual(recleaned.raw, "uh hello world")
        XCTAssertTrue(recleaned.hasDistinctRaw)
    }

    // MARK: - Installed Alternatives Ordering

    func testInstalledAlternativesPromotesLLMWhenUsingTaggerAndViceVersa() {
        let installed: Set<CleanupModel> = [.corvanibTagger68M, .corvanibTagger32M, .corvanibClean1_7B, .custom]
        let fromTagger = CleanupModel.installedAlternatives(
            excluding: .corvanibTagger68M,
            isInstalled: { installed.contains($0) },
            hasCustom: { true }
        )
        XCTAssertEqual(fromTagger, [.corvanibClean1_7B, .custom, .corvanibTagger32M])

        let from17B = CleanupModel.installedAlternatives(
            excluding: .corvanibClean1_7B,
            isInstalled: { installed.contains($0) },
            hasCustom: { true }
        )
        XCTAssertEqual(from17B, [.corvanibTagger68M, .corvanibTagger32M, .custom])
    }

    func testInstalledAlternativesForRawPutsPreferredPrimaryFirstAndExcludesUnconfiguredCustom() {
        let installed: Set<CleanupModel> = [.corvanibTagger68M, .corvanibClean1_7BQ4, .custom]
        let fromRaw = CleanupModel.installedAlternatives(
            excluding: nil,
            preferredPrimary: .corvanibClean1_7BQ4,
            isInstalled: { installed.contains($0) },
            hasCustom: { false }
        )
        XCTAssertEqual(fromRaw, [.corvanibClean1_7BQ4, .corvanibTagger68M])
    }

    // MARK: - DictationPipeline.reclean(rawText:using:)

    func testRecleanUsesAlternativeModelAppliesDictionaryAndPreservesPrimary() async throws {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let llm = RecleanSpyTidier(label: "1.7B")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("reclean-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = await MainActor.run {
            let s = DictionaryStore(fileURL: tempDir.appendingPathComponent("dictionary.json"))
            s.entries = [DictionaryEntry(heard: "corvanibe", replacement: "Corvanib")]
            return s
        }

        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            dictionary: store,
            cleanupEnabled: true,
            tidierFactory: { model in
                model == .corvanibClean1_7B ? llm : RecleanSpyTidier(label: model.rawValue)
            }
        )

        let result = try await pipeline.reclean(rawText: "um hello corvanibe", using: .corvanibClean1_7B)
        XCTAssertEqual(result.raw, "um hello corvanibe")
        XCTAssertEqual(result.final, "[1.7B] um hello Corvanib")
        XCTAssertNil(result.cleanupFailure)
        XCTAssertNotNil(result.cleanupDuration)
        XCTAssertEqual(result.cleanupModelUsed, CleanupModel.corvanibClean1_7B)

        let primaryCalls = await primary.tidyCount
        let llmCalls = await llm.tidyCount
        let llmPrepares = await llm.prepareCount
        XCTAssertEqual(primaryCalls, 0)
        XCTAssertEqual(llmCalls, 1)
        XCTAssertEqual(llmPrepares, 1)

        // Calling reclean again with the same alternative model reuses the warm auxiliary tidier.
        _ = try await pipeline.reclean(rawText: "second pass", using: .corvanibClean1_7B)
        let llmPreparesAfterSecond = await llm.prepareCount
        let llmCallsAfterSecond = await llm.tidyCount
        XCTAssertEqual(llmPreparesAfterSecond, 1)
        XCTAssertEqual(llmCallsAfterSecond, 2)

        // Unloading frees both primary and auxiliary tidiers cleanly.
        await pipeline.unloadCleanup()
        let llmUnloads = await llm.unloadCount
        let primaryUnloads = await primary.unloadCount
        XCTAssertEqual(llmUnloads, 1)
        XCTAssertEqual(primaryUnloads, 1)
    }

    func testRecleanSwitchesAuxiliaryModelAndUnloadsPreviousOne() async throws {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let llm = RecleanSpyTidier(label: "1.7B")
        let custom = RecleanSpyTidier(label: "CUSTOM")

        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            tidierFactory: { model in
                switch model {
                case .corvanibClean1_7B: llm
                case .custom: custom
                default: RecleanSpyTidier(label: model.rawValue)
                }
            }
        )

        _ = try await pipeline.reclean(rawText: "first text", using: .corvanibClean1_7B)
        var llmUnloads = await llm.unloadCount
        XCTAssertEqual(llmUnloads, 0)

        let second = try await pipeline.reclean(rawText: "second text", using: .custom)
        XCTAssertEqual(second.final, "[CUSTOM] second text")
        XCTAssertEqual(second.cleanupModelUsed, .custom)
        llmUnloads = await llm.unloadCount
        XCTAssertEqual(llmUnloads, 1, "switching auxiliary model must unload the previous one so GPU memory stays bounded")
    }

    func testRecleanBlankTextIsANoOp() async throws {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let pipeline = DictationPipeline(routingTidier: primary, cleanupModel: .corvanibTagger68M)

        let result = try await pipeline.reclean(rawText: "   \n ", using: .corvanibTagger68M)
        XCTAssertEqual(result.raw, "   \n ")
        XCTAssertEqual(result.final, "   \n ")
        XCTAssertNil(result.cleanupModelUsed)
        let calls = await primary.tidyCount
        XCTAssertEqual(calls, 0)
    }

    func testRecleanRejectsWhenPipelineIsBusy() async {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let pipeline = DictationPipeline(routingTidier: primary, cleanupModel: .corvanibTagger68M)
        await pipeline.setState(.listening)

        do {
            _ = try await pipeline.reclean(rawText: "hello", using: .corvanibTagger68M)
            XCTFail("reclean must throw busy while listening")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .busy)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testRecleanFallsBackCleanlyWhenTidierFails() async throws {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let broken = RecleanSpyTidier(label: "1.7B", failure: "out of memory")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            tidierFactory: { _ in broken }
        )

        let result = try await pipeline.reclean(rawText: "keep this safe", using: .corvanibClean1_7B)
        XCTAssertEqual(result.raw, "keep this safe")
        XCTAssertEqual(result.final, "keep this safe")
        XCTAssertEqual(result.cleanupFailure, "out of memory")
        XCTAssertNil(result.cleanupModelUsed)

        let stream = await pipeline.state
        var iterator = stream.makeAsyncIterator()
        let latest = await iterator.next()
        XCTAssertEqual(latest, .idle)
    }

    func testRecleanWithActivePrimaryReusesPrimaryTidierAndUnloadIfIdleFreesAuxiliary() async throws {
        let primary = RecleanSpyTidier(label: "TAGGER")
        let llm = RecleanSpyTidier(label: "1.7B")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: true,
            tidierFactory: { _ in llm }
        )

        let primaryResult = try await pipeline.reclean(rawText: "um hello", using: .corvanibTagger68M)
        XCTAssertEqual(primaryResult.final, "[TAGGER] um hello")
        XCTAssertEqual(primaryResult.cleanupModelUsed, .corvanibTagger68M)
        let primaryCalls = await primary.tidyCount
        let llmCallsBefore = await llm.tidyCount
        XCTAssertEqual(primaryCalls, 1)
        XCTAssertEqual(llmCallsBefore, 0)

        let auxResult = try await pipeline.reclean(rawText: "um hello", using: .corvanibClean1_7B)
        XCTAssertEqual(auxResult.final, "[1.7B] um hello")
        let unloaded = await pipeline.unloadIfIdle(reason: "idle")
        XCTAssertTrue(unloaded)
        let llmUnloads = await llm.unloadCount
        XCTAssertEqual(llmUnloads, 1)
    }

    func testReenablingCleanupUnloadsDuplicateAuxiliaryCopyOfPrimaryModel() async throws {
        // Use a swappable-like setup via auxiliary cache when cleanupEnabled is false:
        // reclean with a model that becomes the active primary, then re-enable cleanup.
        let primary = RecleanSpyTidier(label: "PRIMARY")
        let aux = RecleanSpyTidier(label: "AUX")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: false,
            tidierFactory: { _ in aux }
        )

        // With cleanupEnabled == false, recleaning with an auxiliary model caches it.
        _ = try await pipeline.reclean(rawText: "hello", using: .corvanibClean1_7B)
        // Simulate caching cleanupModel in auxiliaryTidier directly via tidyWithAuxiliary,
        // as happens in production (swappableTidier == true) when recleaning with cleanupModel while cleanupEnabled == false.
        _ = try await pipeline.tidyWithAuxiliary("hello", using: .corvanibTagger68M, dictionary: [], level: .balanced)
        let unloadsBefore = await aux.unloadCount

        await pipeline.setCleanupEnabled(true)
        let unloadsAfter = await aux.unloadCount
        XCTAssertEqual(unloadsAfter, unloadsBefore + 1, "re-enabling cleanup must unload any auxiliary copy of cleanupModel to avoid duplicate residency")
    }

    func testRecleanRespectsFuzzyDictionaryMatchingSetting() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-reclean-fuzzy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = await MainActor.run { () -> DictionaryStore in
            let s = DictionaryStore(fileURL: tempDir.appendingPathComponent("dictionary.json"))
            s.add(DictionaryEntry(heard: "", replacement: "Kubernetes", enabled: true))
            return s
        }
        let primary = RecleanSpyTidier(label: "TAGGER")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            dictionary: store
        )

        // Default fuzzyDictionaryMatching == true fixes phonetic near-match before tidying.
        let fuzzyOn = try await pipeline.reclean(rawText: "deploy to kubernetees", using: .corvanibTagger68M)
        XCTAssertEqual(fuzzyOn.final, "[TAGGER] deploy to Kubernetes")

        // Disabling fuzzyDictionaryMatching leaves non-exact mishearing untouched on reclean.
        await pipeline.setFuzzyDictionaryMatching(false)
        let fuzzyOff = try await pipeline.reclean(rawText: "deploy to kubernetees", using: .corvanibTagger68M)
        XCTAssertEqual(fuzzyOff.final, "[TAGGER] deploy to kubernetees")
    }
}
