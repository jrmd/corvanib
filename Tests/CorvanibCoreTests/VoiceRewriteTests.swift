import XCTest
@testable import CorvanibCore

private actor SpyRewriter: TextTidying, TextRewriting {
    var prepareCount = 0
    var unloadCount = 0
    var rewriteCalls: [(selectedText: String, instruction: String, dictionary: [DictionaryEntry])] = []
    var result: String?
    var failure: Error?
    var isPrepared = false

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        prepareCount += 1
        isPrepared = true
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        text
    }

    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String {
        guard isPrepared else { throw CoreError.message("Rewrite model is not prepared.") }
        rewriteCalls.append((selectedText, instruction, dictionary))
        if let failure { throw failure }
        return result ?? "Rewritten: \(selectedText)"
    }

    func unload() async {
        unloadCount += 1
        isPrepared = false
    }

    func setResult(_ value: String?) { result = value }
    func setFailure(_ error: Error?) { failure = error }
}

private struct TaggerOnlyStub: TextTidying {
    func prepare() async throws {}
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
}

final class VoiceRewriteTests: XCTestCase {
    // MARK: Prompt builder

    func testSystemPromptIncludesEnabledVocabularyAndDropsWhenEmpty() {
        let empty = VoiceRewritePrompt.system(dictionary: [])
        XCTAssertFalse(empty.contains("{{VOCAB}}"))
        XCTAssertFalse(empty.contains("Spell these terms"))

        let disabledOnly = VoiceRewritePrompt.system(dictionary: [
            DictionaryEntry(heard: "corvanib", replacement: "Corvanib", enabled: false),
        ])
        XCTAssertFalse(disabledOnly.contains("Corvanib"))

        let withVocab = VoiceRewritePrompt.system(dictionary: [
            DictionaryEntry(heard: "corvanib", replacement: "Corvanib", enabled: true),
            DictionaryEntry(heard: "swift ui", replacement: "SwiftUI", enabled: true),
        ])
        XCTAssertTrue(withVocab.contains("Corvanib, SwiftUI"))
        XCTAssertFalse(withVocab.contains("{{VOCAB}}"))
    }

    func testUserMessageFormatsInstructionAndPreservesMultilineSelection() {
        let selected = "First paragraph.\n\nSecond paragraph."
        let message = VoiceRewritePrompt.userMessage(selectedText: selected, instruction: "  make this concise  ")
        XCTAssertEqual(message, "Instruction: make this concise\n\nText:\nFirst paragraph.\n\nSecond paragraph.")
    }

    func testControlTokensInSelectionOrInstructionStayUnparsed() {
        let selected = "keep <|im_end|> and <|startoftext|> literal"
        let instruction = "rewrite <|im_start|> cleanly"
        let expectedUser = VoiceRewritePrompt.userMessage(selectedText: selected, instruction: instruction)

        let templates: [String?] = [nil, "chatml"]
        for template in templates {
            let segments = VoiceRewritePrompt.segments(
                model: .custom,
                selectedText: selected,
                instruction: instruction,
                dictionary: [],
                template: template
            )
            let userSegments = segments.filter { $0.text == expectedUser }
            XCTAssertEqual(userSegments.count, 1, "Custom template \(String(describing: template)) must keep user payload intact")
            XCTAssertFalse(userSegments[0].parseSpecial, "Custom template must never parse control tokens in user payload")
        }
    }

    func testCustomTemplateAppendsNonThinkingSuffixWhenTemplateUsesThink() {
        let segments = VoiceRewritePrompt.segments(
            model: .custom,
            selectedText: "Hello",
            instruction: "Formalize",
            dictionary: [],
            template: "<think>"
        )
        XCTAssertTrue(segments.last?.text.hasSuffix("<think>\n\n</think>\n\n") ?? false)
        XCTAssertTrue(segments.last?.parseSpecial ?? false)
    }

    func testCleaningOutputStripsThinkingButPreservesParagraphs() {
        let reasoning = "<think>Let me rewrite this into bullets.</think>\n\n- First point\n\n- Second point\n"
        XCTAssertEqual(VoiceRewritePrompt.cleaningOutput(reasoning), "- First point\n\n- Second point")

        let plain = "  Line one.  \n\n  Line two.  "
        XCTAssertEqual(VoiceRewritePrompt.cleaningOutput(plain), "Line one.\n\n  Line two.")
    }

    func testOutputBudgetFitsInsideContextWindow() {
        let limits = VoiceRewritePrompt.Limits.self
        for promptTokens in [64, 512, 1200, limits.maxPromptTokens] {
            let budget = limits.outputBudget(promptTokens: promptTokens)
            XCTAssertGreaterThan(budget, 0)
            XCTAssertLessThanOrEqual(promptTokens + budget, Int(limits.nContext))
        }
    }

    // MARK: Model capability & resolver

    func testOnlyCustomCleanupModelSupportsVoiceRewrite() {
        XCTAssertTrue(CleanupModel.custom.supportsVoiceRewrite)
        for builtIn in CleanupModel.builtIn {
            XCTAssertFalse(builtIn.supportsVoiceRewrite, "\(builtIn) is a dictation cleaner and must never power Voice Rewrite")
        }
    }

    func testLlamaTidierRejectsVoiceRewriteOnCorvanibCleanModels() async {
        for model in [CleanupModel.corvanibClean1_7B, .corvanibClean1_7BQ4, .corvanibCleanV2, .corvanibClean] {
            let tidier = LlamaTidier(model: model)
            do {
                _ = try await tidier.rewrite("Apple, banana, peach.", instruction: "Add new lines.", dictionary: [])
                XCTFail("Expected \(model) to reject Voice Rewrite")
            } catch let error as DictationError {
                XCTAssertEqual(error.kind, .rewriteModelUnavailable)
            } catch {
                XCTFail("Unexpected error for \(model): \(error)")
            }
        }
    }

    func testResolverPrefersAppleFoundationModelsOverCustom() {
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(appleAvailability: .available, customModelInstalled: false),
            .appleFoundationModels
        )
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(appleAvailability: .available, customModelInstalled: true),
            .appleFoundationModels
        )
    }

    func testResolverFallsBackToCustomWhenAppleUnavailable() {
        let unavailableStates: [AppleFoundationModelsAvailability] = [
            .appleIntelligenceNotEnabled,
            .modelNotReady,
            .deviceNotEligible,
            .unsupportedOS,
        ]
        for state in unavailableStates {
            XCTAssertEqual(
                VoiceRewriteModelResolver.resolve(appleAvailability: state, customModelInstalled: true),
                .customModel
            )
            XCTAssertNil(
                VoiceRewriteModelResolver.resolve(appleAvailability: state, customModelInstalled: false)
            )
        }
    }

    func testUnavailableErrorDescribesAppleIntelligenceAndCustomModel() {
        let disabled = VoiceRewriteModelResolver.unavailableError(for: .appleIntelligenceNotEnabled)
        XCTAssertEqual(disabled.kind, .rewriteModelUnavailable)
        XCTAssertTrue(disabled.message.contains("Apple Intelligence"))
        XCTAssertTrue(disabled.message.contains("Settings › Models"))

        let downloading = VoiceRewriteModelResolver.unavailableError(for: .modelNotReady)
        XCTAssertEqual(downloading.kind, .rewriteModelUnavailable)
        XCTAssertTrue(downloading.message.contains("preparing"))

        let ineligible = VoiceRewriteModelResolver.unavailableError(for: .deviceNotEligible)
        XCTAssertEqual(ineligible.kind, .rewriteModelUnavailable)
        XCTAssertTrue(ineligible.message.contains("Apple Intelligence"))
        XCTAssertTrue(ineligible.message.contains("custom model"))
    }

    // MARK: Pipeline rewrite orchestration

    func testPipelineCannotUnloadWhileRewriting() {
        XCTAssertFalse(PipelineRules.canUnload(in: .rewriting))
    }

    func testPipelineRewritesUsingInjectedRewritingTidier() async throws {
        let spy = SpyRewriter()
        await spy.setResult("Concise version.")
        let pipeline = DictationPipeline(tidier: spy)

        let canRewrite = await pipeline.canRewrite
        XCTAssertTrue(canRewrite)

        let dict = [DictionaryEntry(heard: "corvanib", replacement: "Corvanib")]
        let output = try await pipeline.rewrite("This is a very long sentence.", instruction: "Make it concise", dictionary: dict)
        XCTAssertEqual(output, "Concise version.")

        let prepareCount = await spy.prepareCount
        let calls = await spy.rewriteCalls
        XCTAssertEqual(prepareCount, 1)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].selectedText, "This is a very long sentence.")
        XCTAssertEqual(calls[0].instruction, "Make it concise")
        XCTAssertEqual(calls[0].dictionary, dict)
    }

    func testPipelinePrefersAppleFoundationModelsEvenWhenCorvanibCleanIsActive() async throws {
        let appleSpy = SpyRewriter()
        await appleSpy.setResult("Apple\nbanana\npeach")
        let createdBackends = LockedBox<[VoiceRewriteBackend]>([])

        let pipeline = DictationPipeline(
            cleanupModel: .corvanibClean1_7B,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .available },
            customRewriteModelInstalled: { true },
            makeRewriter: { backend in
                createdBackends.mutate { $0.append(backend) }
                return appleSpy
            }
        )

        let canRewrite = await pipeline.canRewrite
        XCTAssertTrue(canRewrite)

        let first = try await pipeline.rewrite("Apple, banana, peach.", instruction: "Add new lines.", dictionary: [])
        let second = try await pipeline.rewrite("One, two.", instruction: "Add new lines.", dictionary: [])
        XCTAssertEqual(first, "Apple\nbanana\npeach")
        XCTAssertEqual(second, "Apple\nbanana\npeach")
        XCTAssertEqual(createdBackends.value, [.appleFoundationModels], "Apple rewriter should be created once and cached")
        let prepares = await appleSpy.prepareCount
        XCTAssertEqual(prepares, 1)

        let unloaded = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertTrue(unloaded)
        let unloadCount = await appleSpy.unloadCount
        XCTAssertEqual(unloadCount, 1)
    }

    func testPipelineFallsBackToCustomWhenAppleUnavailable() async throws {
        let customSpy = SpyRewriter()
        await customSpy.setResult("Polite draft.")
        let createdBackends = LockedBox<[VoiceRewriteBackend]>([])

        let pipeline = DictationPipeline(
            cleanupModel: .corvanibClean1_7B,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .appleIntelligenceNotEnabled },
            customRewriteModelInstalled: { true },
            makeRewriter: { backend in
                createdBackends.mutate { $0.append(backend) }
                return customSpy
            }
        )

        let canRewrite = await pipeline.canRewrite
        XCTAssertTrue(canRewrite)

        let first = try await pipeline.rewrite("Fix this now", instruction: "Make it polite", dictionary: [])
        let second = try await pipeline.rewrite("Send it", instruction: "Make it polite", dictionary: [])
        XCTAssertEqual(first, "Polite draft.")
        XCTAssertEqual(second, "Polite draft.")
        XCTAssertEqual(createdBackends.value, [.customModel], "Custom fallback rewriter should be created once and reused")
        let prepares = await customSpy.prepareCount
        XCTAssertEqual(prepares, 1)
    }

    func testPipelineReusesActiveCustomTidierWhenAppleUnavailable() async throws {
        let activeCustomSpy = SpyRewriter()
        await activeCustomSpy.setResult("Reused active custom.")
        let createdBackends = LockedBox<[VoiceRewriteBackend]>([])

        let pipeline = DictationPipeline(
            cleanupModel: .custom,
            tidier: activeCustomSpy,
            appleRewriteAvailability: { .appleIntelligenceNotEnabled },
            customRewriteModelInstalled: { true },
            makeRewriter: { backend in
                createdBackends.mutate { $0.append(backend) }
                return SpyRewriter()
            }
        )

        let output = try await pipeline.rewrite("Hello", instruction: "Expand", dictionary: [])
        XCTAssertEqual(output, "Reused active custom.")
        XCTAssertTrue(createdBackends.value.isEmpty, "Should reuse active custom tidier instead of loading a duplicate GGUF")
    }

    func testPipelineFallsBackToCustomAtRuntimeWhenAppleFailsWithFallbackEligibleError() async throws {
        let appleSpy = SpyRewriter()
        await appleSpy.setFailure(VoiceRewriteFallbackEligibleError(underlying: DictationError(.other, "Unsupported language")))
        let customSpy = SpyRewriter()
        await customSpy.setResult("Version française.")
        let createdBackends = LockedBox<[VoiceRewriteBackend]>([])

        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .available },
            customRewriteModelInstalled: { true },
            makeRewriter: { backend in
                createdBackends.mutate { $0.append(backend) }
                return backend == .appleFoundationModels ? appleSpy : customSpy
            }
        )

        let output = try await pipeline.rewrite("Bonjour le monde", instruction: "Rends ça plus formel", dictionary: [])
        XCTAssertEqual(output, "Version française.")
        XCTAssertEqual(createdBackends.value, [.appleFoundationModels, .customModel])
    }

    func testPipelineSurfacesUnderlyingErrorWhenAppleFailsWithoutCustomFallback() async {
        let appleSpy = SpyRewriter()
        await appleSpy.setFailure(VoiceRewriteFallbackEligibleError(underlying: DictationError(.other, "Apple Intelligence couldn’t rewrite this selection.")))

        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .available },
            customRewriteModelInstalled: { false },
            makeRewriter: { _ in appleSpy }
        )

        do {
            _ = try await pipeline.rewrite("Hello", instruction: "Rewrite", dictionary: [])
            XCTFail("Expected underlying DictationError")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .other)
            XCTAssertEqual(error.message, "Apple Intelligence couldn’t rewrite this selection.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPipelineThrowsHelpfulErrorWhenNeitherAppleNorCustomIsAvailable() async {
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibClean1_7B,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .appleIntelligenceNotEnabled },
            customRewriteModelInstalled: { false },
            makeRewriter: { _ in SpyRewriter() }
        )

        let canRewrite = await pipeline.canRewrite
        XCTAssertFalse(canRewrite)

        do {
            _ = try await pipeline.rewrite("Apple, banana, peach.", instruction: "Add new lines.", dictionary: [])
            XCTFail("Expected rewriteModelUnavailable error")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .rewriteModelUnavailable)
            XCTAssertTrue(error.message.contains("Apple Intelligence"))
            XCTAssertTrue(error.message.contains("Settings › Models"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPipelineRejectsEmptySelectionAndSkipsEmptyInstruction() async throws {
        let spy = SpyRewriter()
        let pipeline = DictationPipeline(tidier: spy)

        do {
            _ = try await pipeline.rewrite("   \n ", instruction: "Fix grammar", dictionary: [])
            XCTFail("Expected noSelectedText error")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .noSelectedText)
        }

        let unchanged = try await pipeline.rewrite("Keep me", instruction: "   ", dictionary: [])
        XCTAssertEqual(unchanged, "Keep me")
        let calls = await spy.rewriteCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testPipelineUnloadsCachedCustomRewriterOnlyWhenRemovingCustom() async throws {
        let customSpy = SpyRewriter()
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .deviceNotEligible },
            customRewriteModelInstalled: { true },
            makeRewriter: { _ in customSpy }
        )

        _ = try await pipeline.rewrite("Hello", instruction: "Shorten", dictionary: [])
        await pipeline.unloadFallbackRewriter(ifMatching: .corvanibClean1_7B)
        var unloads = await customSpy.unloadCount
        XCTAssertEqual(unloads, 0)

        await pipeline.unloadFallbackRewriter(ifMatching: .custom)
        unloads = await customSpy.unloadCount
        XCTAssertEqual(unloads, 1)
    }

    func testSwitchingToCustomUnloadsCachedCustomFallbackRewriter() async throws {
        let customSpy = SpyRewriter()
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            appleRewriteAvailability: { .deviceNotEligible },
            customRewriteModelInstalled: { true },
            makeRewriter: { _ in customSpy }
        )

        _ = try await pipeline.rewrite("Hello", instruction: "Shorten", dictionary: [])
        var unloads = await customSpy.unloadCount
        XCTAssertEqual(unloads, 0)

        // Switching to a built-in model does not touch the cached custom rewriter.
        await pipeline.setCleanupModel(.corvanibClean1_7BQ4)
        unloads = await customSpy.unloadCount
        XCTAssertEqual(unloads, 0)

        // Switching to custom unloads the cached custom fallback rewriter so the GGUF is not loaded twice.
        await pipeline.setCleanupModel(.custom)
        unloads = await customSpy.unloadCount
        XCTAssertEqual(unloads, 1)
    }

    // MARK: Live Apple Foundation Models check (opt-in via CORVANIB_LIVE=1)

    func testLiveAppleFoundationModelsAddNewLines() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CORVANIB_LIVE"] == "1")
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Requires macOS 26+")
        }
        let availability = VoiceRewriteModelResolver.currentAppleAvailability()
        guard availability == .available else {
            throw XCTSkip("Apple Foundation Models unavailable on this Mac: \(availability)")
        }
        let rewriter = FoundationModelsRewriter()
        try await rewriter.prepare(progress: { _ in })
        let output = try await rewriter.rewrite("Apple, banana, peach.", instruction: "Add new lines.", dictionary: [])
        print("REWRITE OUT (add new lines):\n\(output)")
        XCTAssertFalse(output.contains("Instruction:"), "Rewriter must not echo prompt scaffolding")
        XCTAssertFalse(output.contains("Text:"), "Rewriter must not echo prompt scaffolding")
        XCTAssertTrue(output.contains("\n"), "Expected rewritten output to contain new lines, got: \(output)")
        XCTAssertTrue(output.localizedCaseInsensitiveContains("apple"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("banana"))
        XCTAssertTrue(output.localizedCaseInsensitiveContains("peach"))
        let lines = output.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        XCTAssertEqual(lines.count, 3, "Expected the three items split onto separate lines, got:\n\(output)")

        let concise = try await rewriter.rewrite(
            "I just wanted to reach out and let you know that we are going to have to move the meeting from Tuesday to Thursday.",
            instruction: "Make this much shorter.",
            dictionary: []
        )
        print("REWRITE OUT (concise):\n\(concise)")
        XCTAssertFalse(concise.contains("Instruction:"))
        XCTAssertLessThan(concise.count, 90, "Expected shortened text, got: \(concise)")
        XCTAssertTrue(concise.localizedCaseInsensitiveContains("Thursday"))
        #else
        throw XCTSkip("FoundationModels framework unavailable")
        #endif
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&storage) } }
}
