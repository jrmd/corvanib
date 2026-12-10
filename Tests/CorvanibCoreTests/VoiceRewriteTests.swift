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

        let cases: [(CleanupModel, String?)] = [
            (.corvanibClean1_7B, nil),
            (.corvanibClean1_7BQ4, nil),
            (.corvanibCleanV2, nil),
            (.corvanibClean, nil),
            (.custom, nil),
            (.custom, "chatml"),
        ]
        for (model, template) in cases {
            let segments = VoiceRewritePrompt.segments(
                model: model,
                selectedText: selected,
                instruction: instruction,
                dictionary: [],
                template: template
            )
            let userSegments = segments.filter { $0.text == expectedUser }
            XCTAssertEqual(userSegments.count, 1, "Model \(model) must keep user payload intact")
            XCTAssertFalse(userSegments[0].parseSpecial, "Model \(model) must never parse control tokens in user payload")
        }
    }

    func test1_7BPromptStartsWithExplicitBOSToken() {
        for model in [CleanupModel.corvanibClean1_7B, .corvanibClean1_7BQ4] {
            let formatted = VoiceRewritePrompt.formatted(model: model, selectedText: "hi", instruction: "shout", dictionary: [])
            XCTAssertTrue(formatted.hasPrefix("<|startoftext|><|im_start|>system\n"))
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

        let plain = "  Line one.\n\nLine two.  "
        XCTAssertEqual(VoiceRewritePrompt.cleaningOutput(plain), "Line one.\n\nLine two.")
    }

    func testOutputBudgetFitsInsideContextWindow() {
        let limits = VoiceRewritePrompt.Limits.self
        for promptTokens in [64, 512, 1200, limits.maxPromptTokens] {
            let budget = limits.outputBudget(promptTokens: promptTokens)
            XCTAssertGreaterThan(budget, 0)
            XCTAssertLessThanOrEqual(promptTokens + budget, Int(limits.nContext))
        }
    }

    // MARK: Model resolver

    func testResolverPrefersActiveGGUFWhenInstalled() {
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibClean1_7BQ4, isInstalled: { $0 == .corvanibClean1_7BQ4 || $0 == .corvanibClean1_7B }),
            .corvanibClean1_7BQ4
        )
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .custom, isInstalled: { $0 == .custom || $0 == .corvanibClean1_7B }),
            .custom
        )
    }

    func testResolverFallsBackFromTaggerInPriorityOrder() {
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibTagger68M, isInstalled: { $0 == .corvanibTagger68M || $0 == .corvanibClean1_7B || $0 == .corvanibClean1_7BQ4 }),
            .corvanibClean1_7B
        )
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibTagger68M, isInstalled: { $0 == .corvanibTagger68M || $0 == .corvanibClean1_7BQ4 || $0 == .custom }),
            .corvanibClean1_7BQ4
        )
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibTagger32M, isInstalled: { $0 == .corvanibTagger32M || $0 == .custom }),
            .custom
        )
        XCTAssertEqual(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibTagger68M, isInstalled: { $0 == .corvanibTagger68M || $0 == .corvanibCleanV2 }),
            .corvanibCleanV2
        )
    }

    func testResolverReturnsNilWhenOnlyTaggersAreInstalled() {
        XCTAssertNil(
            VoiceRewriteModelResolver.resolve(activeModel: .corvanibTagger68M, isInstalled: { $0.isTagger })
        )
        XCTAssertEqual(VoiceRewriteModelResolver.unavailableError.kind, .rewriteModelUnavailable)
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

    func testPipelineFallsBackFromTaggerToInstalledGGUFAndCachesEngine() async throws {
        let fallbackSpy = SpyRewriter()
        await fallbackSpy.setResult("Polite draft.")
        let createdModels = LockedBox<[CleanupModel]>([])

        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            rewriteModelInstalled: { $0 == .corvanibTagger68M || $0 == .corvanibClean1_7BQ4 },
            makeRewriter: { model in
                createdModels.mutate { $0.append(model) }
                return fallbackSpy
            }
        )

        let canRewrite = await pipeline.canRewrite
        XCTAssertTrue(canRewrite)

        let first = try await pipeline.rewrite("Fix this now", instruction: "Make it polite", dictionary: [])
        let second = try await pipeline.rewrite("Send it", instruction: "Make it polite", dictionary: [])
        XCTAssertEqual(first, "Polite draft.")
        XCTAssertEqual(second, "Polite draft.")
        XCTAssertEqual(createdModels.value, [.corvanibClean1_7BQ4], "Fallback rewriter should be created once and reused")
        let prepares = await fallbackSpy.prepareCount
        XCTAssertEqual(prepares, 1)

        // Unloading on idle frees the cached fallback rewriter too.
        let unloaded = await pipeline.unloadIfIdle(reason: "test")
        XCTAssertTrue(unloaded)
        let unloadCount = await fallbackSpy.unloadCount
        XCTAssertEqual(unloadCount, 1)
    }

    func testPipelineThrowsHelpfulErrorWhenNoLLMIsInstalled() async {
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            rewriteModelInstalled: { $0 == .corvanibTagger68M },
            makeRewriter: { _ in SpyRewriter() }
        )

        let canRewrite = await pipeline.canRewrite
        XCTAssertFalse(canRewrite)

        do {
            _ = try await pipeline.rewrite("Hello world", instruction: "Make it shorter", dictionary: [])
            XCTFail("Expected rewriteModelUnavailable error")
        } catch let error as DictationError {
            XCTAssertEqual(error.kind, .rewriteModelUnavailable)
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

    func testPipelineUnloadsFallbackMatchingRemovedModelOnly() async throws {
        let spy = SpyRewriter()
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            rewriteModelInstalled: { $0 == .corvanibClean1_7B },
            makeRewriter: { _ in spy }
        )

        _ = try await pipeline.rewrite("Hello", instruction: "Shorten", dictionary: [])
        await pipeline.unloadFallbackRewriter(ifMatching: .corvanibClean1_7BQ4)
        var unloads = await spy.unloadCount
        XCTAssertEqual(unloads, 0)

        await pipeline.unloadFallbackRewriter(ifMatching: .corvanibClean1_7B)
        unloads = await spy.unloadCount
        XCTAssertEqual(unloads, 1)
    }

    func testSwitchingFromTaggerToDifferentGGUFUnloadsFallbackRewriter() async throws {
        let spy = SpyRewriter()
        let pipeline = DictationPipeline(
            cleanupModel: .corvanibTagger68M,
            tidier: TaggerOnlyStub(),
            rewriteModelInstalled: { $0 == .corvanibClean1_7B || $0 == .corvanibClean1_7BQ4 },
            makeRewriter: { _ in spy }
        )

        _ = try await pipeline.rewrite("Hello", instruction: "Shorten", dictionary: [])
        var unloads = await spy.unloadCount
        XCTAssertEqual(unloads, 0)

        // Switching to a different GGUF model frees the previously cached fallback GGUF from GPU memory.
        await pipeline.setCleanupModel(.corvanibClean1_7BQ4)
        unloads = await spy.unloadCount
        XCTAssertEqual(unloads, 1)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&storage) } }
}
