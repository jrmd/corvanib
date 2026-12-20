import XCTest
@testable import CorvanibCore

private actor SpyNoteTidyBackend: NoteMarkdownTidyBackend {
    var prewarmCalls: [String] = []
    var generateCalls: [(instructions: String, prompt: String)] = []
    var result: String = ""
    var failure: Error?

    func prewarm(instructions: String) async {
        prewarmCalls.append(instructions)
    }

    func generate(instructions: String, prompt: String) async throws -> String {
        generateCalls.append((instructions, prompt))
        if let failure { throw failure }
        return result
    }

    func setResult(_ value: String) { result = value }
    func setFailure(_ error: Error?) { failure = error }
}

final class NoteMarkdownTidierTests: XCTestCase {
    // MARK: Availability

    func testAvailabilityMappingAndUserFacingReasons() {
        let pairs: [(AppleFoundationModelsAvailability, NoteMarkdownTidierAvailability, Bool)] = [
            (.available, .available, true),
            (.appleIntelligenceNotEnabled, .appleIntelligenceNotEnabled, false),
            (.modelNotReady, .modelNotReady, false),
            (.deviceNotEligible, .deviceNotEligible, false),
            (.unsupportedOS, .unsupportedOS, false),
        ]

        for (apple, expected, isAvailable) in pairs {
            let mapped = NoteMarkdownTidierAvailability(apple)
            XCTAssertEqual(mapped, expected)
            XCTAssertEqual(mapped.isAvailable, isAvailable)
            XCTAssertFalse(mapped.userFacingReason.isEmpty)
        }
    }

    // MARK: Prompt construction

    func testPromptsSubstituteEnabledVocabularyAndAdaptToScope() {
        let empty = NoteMarkdownTidyPrompt.systemInstructions(scope: .fullNote, dictionary: [])
        XCTAssertFalse(empty.contains("{{VOCAB}}"))
        XCTAssertFalse(empty.contains("Spell these terms"))

        let vocab = [
            DictionaryEntry(heard: "corvanib", replacement: "Corvanib", enabled: true),
            DictionaryEntry(heard: "ignored", replacement: "Ignored", enabled: false),
        ]
        let full = NoteMarkdownTidyPrompt.systemInstructions(scope: .fullNote, dictionary: vocab)
        XCTAssertTrue(full.contains("Corvanib"))
        XCTAssertFalse(full.contains("Ignored"))

        let selection = NoteMarkdownTidyPrompt.systemInstructions(scope: .selection, dictionary: vocab)
        XCTAssertTrue(selection.contains("Do not add a top-level `#` document title"))

        let withTitle = NoteMarkdownTidyPrompt.userPrompt(for: "buy milk and eggs", scope: .fullNote, noteTitle: "Groceries")
        XCTAssertTrue(withTitle.contains("Note title (for context only, do not repeat as an H1): Groceries"))
        XCTAssertTrue(withTitle.contains("buy milk and eggs"))

        let untitled = NoteMarkdownTidyPrompt.userPrompt(for: "raw text", scope: .fullNote, noteTitle: NoteDocument.defaultUntitledTitle)
        XCTAssertFalse(untitled.contains("Note title"))

        let excerpt = NoteMarkdownTidyPrompt.userPrompt(for: "raw text", scope: .selection, noteTitle: "Ignored")
        XCTAssertFalse(excerpt.contains("Note title"))
        XCTAssertTrue(excerpt.contains("Tidy the following note excerpt"))
    }

    // MARK: Output sanitizer

    func testSanitizeOutputStripsThinkingPreamblesAndOuterMarkdownFences() {
        let fenced = """
        <think>I should turn this into a checklist.</think>
        Here is the formatted Markdown:

        ```markdown
        ## Action Items

        - [ ] Ship Quill
        - [x] Write tests
        ```
        """
        XCTAssertEqual(
            NoteMarkdownTidyPrompt.sanitizeOutput(fenced),
            "## Action Items\n\n- [ ] Ship Quill\n- [x] Write tests"
        )

        let mdShortFence = "```md\n- Point one  \n- Point two\t\n```"
        XCTAssertEqual(NoteMarkdownTidyPrompt.sanitizeOutput(mdShortFence), "- Point one\n- Point two")

        let bareFence = "```\nParagraph one.\n\nParagraph two.\n```"
        XCTAssertEqual(NoteMarkdownTidyPrompt.sanitizeOutput(bareFence), "Paragraph one.\n\nParagraph two.")
    }

    func testSanitizeOutputPreservesInnerCodeBlocksAndNonMarkdownFences() {
        let swiftBlock = """
        ```swift
        let x = 1
        ```
        """
        XCTAssertEqual(NoteMarkdownTidyPrompt.sanitizeOutput(swiftBlock), swiftBlock)

        let multipleBareBlocks = """
        ```
        first block
        ```

        Middle explanation.

        ```
        second block
        ```
        """
        XCTAssertEqual(NoteMarkdownTidyPrompt.sanitizeOutput(multipleBareBlocks), multipleBareBlocks)

        let outerExplicitWithInnerCode = """
        ```markdown
        ## Snippet

        ```swift
        print("hello")
        ```
        ```
        """
        XCTAssertEqual(
            NoteMarkdownTidyPrompt.sanitizeOutput(outerExplicitWithInnerCode),
            "## Snippet\n\n```swift\nprint(\"hello\")\n```"
        )
    }

    // MARK: Tidier orchestration

    func testTidyNoteAndSelectionInvokeBackendAndSanitizeResult() async throws {
        let spy = SpyNoteTidyBackend()
        await spy.setResult("```markdown\n## Summary\n\n- [ ] Call Sam\n```")
        let tidier = NoteMarkdownTidier(availabilityProvider: { .available }, backend: spy)

        let fullResult = try await tidier.tidyNote("um remember to call sam", title: "Follow-ups")
        XCTAssertEqual(fullResult, "## Summary\n\n- [ ] Call Sam")

        await spy.setResult("- Milk\n- Eggs\n- Bread")
        let selectionResult = try await tidier.tidySelection("milk eggs and bread")
        XCTAssertEqual(selectionResult, "- Milk\n- Eggs\n- Bread")

        let calls = await spy.generateCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].prompt.contains("Follow-ups"))
        XCTAssertTrue(calls[1].instructions.contains("Do not add a top-level `#` document title"))
    }

    func testTidyRejectsEmptyInputUnavailableStatesAndEmptyModelOutput() async {
        let spy = SpyNoteTidyBackend()
        let availableTidier = NoteMarkdownTidier(availabilityProvider: { .available }, backend: spy)

        do {
            _ = try await availableTidier.tidyNote("   \n\t ")
            XCTFail("Expected emptyInput")
        } catch let error as NoteMarkdownTidierError {
            XCTAssertEqual(error, .emptyInput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        await spy.setResult("   \n ")
        do {
            _ = try await availableTidier.tidySelection("hello world")
            XCTFail("Expected emptyOutput")
        } catch let error as NoteMarkdownTidierError {
            XCTAssertEqual(error, .emptyOutput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let unavailableStates: [NoteMarkdownTidierAvailability] = [
            .appleIntelligenceNotEnabled,
            .modelNotReady,
            .deviceNotEligible,
            .unsupportedOS,
        ]
        for state in unavailableStates {
            let localSpy = SpyNoteTidyBackend()
            let tidier = NoteMarkdownTidier(availabilityProvider: { state }, backend: localSpy)
            let reported = await tidier.availability()
            XCTAssertEqual(reported, state)
            await tidier.prewarm()
            let prewarms = await localSpy.prewarmCalls
            XCTAssertTrue(prewarms.isEmpty)

            do {
                _ = try await tidier.tidyNote("some dictated note")
                XCTFail("Expected unavailable(\(state))")
            } catch let error as NoteMarkdownTidierError {
                XCTAssertEqual(error, .unavailable(state))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            let calls = await localSpy.generateCalls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testPrewarmRunsWhenAvailable() async {
        let spy = SpyNoteTidyBackend()
        let tidier = NoteMarkdownTidier(availabilityProvider: { .available }, backend: spy)
        await tidier.prewarm()
        let prewarms = await spy.prewarmCalls
        XCTAssertEqual(prewarms.count, 1)
    }
}
