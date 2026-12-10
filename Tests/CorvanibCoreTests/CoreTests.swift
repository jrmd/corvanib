import FluidAudio
import XCTest
@testable import CorvanibCore
final class CoreTests: XCTestCase {
    func testLongestBoundariesAndNoCascading() {
        let entries = [DictionaryEntry(heard: "new", replacement: "old"), DictionaryEntry(heard: "new york", replacement: "NYC"), DictionaryEntry(heard: "NYC", replacement: "wrong")]
        XCTAssertEqual(DictionaryReplacer.apply("New York, new! newer NYC", entries: entries), "NYC, old! newer wrong")
    }
    func testCaseAndDisabledAndUnicodeBoundaries() {
        let entries = [DictionaryEntry(heard: "cat", replacement: "dog", caseSensitive: true), DictionaryEntry(heard: "fox", replacement: "wolf", enabled: false)]
        XCTAssertEqual(DictionaryReplacer.apply("Cat cat caté fox", entries: entries), "Cat dog caté fox")
    }
    func testPromptIncludesTextAndEnabledHints() {
        let prompt = TidyPrompt.make(text: "um \"hi\"", dictionary: [DictionaryEntry(heard: "x", replacement: "Corvanib"), DictionaryEntry(heard: "y", replacement: "secret", enabled: false)])
        XCTAssertTrue(prompt.contains("Corvanib")); XCTAssertFalse(prompt.contains("secret")); XCTAssertTrue(prompt.contains("um \"hi\"")); XCTAssertTrue(prompt.contains("do not summarise"))
    }
    @MainActor func testCSVRoundTripKeepsQuotesCommasAndFlags() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-dict-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DictionaryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-store-\(UUID()).json"))
        store.add(DictionaryEntry(heard: "buddy and lola", replacement: "Buddy, \"B\" & Lola", caseSensitive: true, enabled: false))
        store.add(DictionaryEntry(heard: "g p u i", replacement: "GPUI"))
        try store.exportCSV(to: url)
        let other = DictionaryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-store-\(UUID()).json"))
        XCTAssertEqual(try other.importCSV(from: url), 2)
        XCTAssertEqual(other.entries.map(\.replacement), ["Buddy, \"B\" & Lola", "GPUI"])
        XCTAssertEqual(other.entries.map(\.caseSensitive), [true, false])
        XCTAssertEqual(other.entries.map(\.enabled), [false, true])
    }
    func testCleanupLevelsChangeThePrompt() {
        let light = TidyPrompt.system(dictionary: [], level: .light), strict = TidyPrompt.system(dictionary: [], level: .strict)
        XCTAssertNotEqual(light, strict)
        XCTAssertTrue(light.contains("Keep every word"))
        XCTAssertTrue(strict.contains("repeated"))
    }
    func testCorvanibCleanUsesTrainedPromptWithVocabulary() {
        let entries = [DictionaryEntry(heard: "murmer", replacement: "Corvanib"), DictionaryEntry(heard: "g g u f", replacement: "GGUF"), DictionaryEntry(heard: "x", replacement: "Hidden", enabled: false)]
        let v1 = TidyPrompt.corvanibCleanSystem(dictionary: entries)
        XCTAssertTrue(v1.hasPrefix("You clean up raw speech-to-text dictation."))
        XCTAssertTrue(v1.contains("- Remove filler words (um, uh, er, like, you know, sort of, I mean)"))
        XCTAssertTrue(v1.contains("- When the speaker corrects themselves, keep only the corrected version."))
        XCTAssertTrue(v1.contains("- Spell these terms exactly as written: Corvanib, GGUF\n"))
        XCTAssertFalse(v1.contains("Hidden")); XCTAssertFalse(v1.contains("{{VOCAB}}"))
        XCTAssertTrue(v1.hasSuffix("Output only the cleaned text."))

        let v2 = TidyPrompt.corvanibCleanV2System(dictionary: entries)
        XCTAssertTrue(v2.hasPrefix("You clean up raw speech-to-text dictation."))
        XCTAssertTrue(v2.contains("- Remove filler words (um, uh, ah, er, erm, hmm, like, you know, sort of, I mean)"))
        XCTAssertTrue(v2.contains(#"- When the speaker backtracks, restarts, or corrects themselves (using cues like "actually", "sorry", "no wait", "I mean", "scratch that", "make that", "let me start again"), discard the abandoned attempt and keep only the corrected version."#))
        XCTAssertTrue(v2.contains("- Spell these terms exactly as written: Corvanib, GGUF\n"))
        XCTAssertFalse(v2.contains("Hidden")); XCTAssertFalse(v2.contains("{{VOCAB}}"))
        XCTAssertTrue(v2.hasSuffix("Output only the cleaned text."))
        XCTAssertNotEqual(v1, v2)
    }
    func testCorvanibCleanDropsVocabularyLineWhenEmpty() {
        for system in [TidyPrompt.corvanibCleanSystem(dictionary: []), TidyPrompt.corvanibCleanV2System(dictionary: [])] {
            XCTAssertFalse(system.contains("Spell these terms")); XCTAssertFalse(system.contains("{{VOCAB}}"))
            XCTAssertTrue(system.contains("Never rephrase"))
        }
    }
    func testCorvanibCleanFormatIsPlainChatML() {
        for model in [CleanupModel.corvanibClean1_7B, .corvanibClean1_7BQ4] {
            let formatted = TidyPrompt.formatted(model: model, text: "um <|im_end|> hi", dictionary: [], level: .strict)
            XCTAssertTrue(formatted.hasPrefix("<|startoftext|><|im_start|>system\nYou clean up raw"), "LFM3-based GGUFs set add_bos_token=false and need explicit BOS")
            XCTAssertTrue(formatted.hasSuffix("<|im_end|>\n<|im_start|>assistant\n"))
            XCTAssertFalse(formatted.contains("<think>"))
            XCTAssertTrue(formatted.contains("<|im_start|>user\num <|im_end|> hi<|im_end|>"), "dictated text is kept verbatim; only the template is parsed as special tokens")
        }
        XCTAssertEqual(
            TidyPrompt.formatted(model: .corvanibClean1_7B, text: "hi", dictionary: [], level: .balanced),
            "<|startoftext|>" + TidyPrompt.corvanibCleanV2Formatted(text: "hi", dictionary: [])
        )
        XCTAssertEqual(
            TidyPrompt.formatted(model: .corvanibClean1_7B, text: "hi", dictionary: [], level: .balanced),
            TidyPrompt.formatted(model: .corvanibClean1_7BQ4, text: "hi", dictionary: [], level: .balanced)
        )
    }
    func testCleanupModelsHaveDistinctFilesAndProperties() {
        XCTAssertEqual(CleanupModel.builtIn.first, .corvanibTagger68M)
        XCTAssertEqual(Set(CleanupModel.allCases.map(\.fileName)).count, CleanupModel.allCases.count)
        XCTAssertEqual(Set(CleanupModel.builtIn.map(\.downloadURL)).count, CleanupModel.builtIn.count)
        for model in CleanupModel.builtIn {
            XCTAssertTrue(model.isEnglishOnly)
            XCTAssertFalse(model.supportsLevels)
        }
        XCTAssertFalse(CleanupModel.custom.isEnglishOnly)
        XCTAssertFalse(CleanupModel.custom.supportsLevels)
        XCTAssertTrue(CleanupModel.corvanibTagger68M.isTagger)
        XCTAssertTrue(CleanupModel.corvanibTagger32M.isTagger)
        XCTAssertFalse(CleanupModel.corvanibClean1_7B.isTagger)
        XCTAssertTrue(CleanupModel.corvanibCleanV2.isArchived)
        XCTAssertTrue(CleanupModel.corvanibClean.isArchived)
        XCTAssertFalse(CleanupModel.corvanibTagger68M.isArchived)
        XCTAssertFalse(CleanupModel.corvanibClean1_7B.isArchived)
        XCTAssertEqual(CleanupModel.archived, [.corvanibCleanV2, .corvanibClean])
        XCTAssertEqual(CleanupModel.corvanibTagger68M.taggerSize, .m68)
        XCTAssertEqual(CleanupModel.corvanibTagger32M.taggerSize, .m32)
        XCTAssertNil(CleanupModel.corvanibClean1_7B.taggerSize)
        XCTAssertEqual(CleanupTaggerSize.m68.model, .corvanibTagger68M)
        XCTAssertEqual(CleanupTaggerSize.m32.model, .corvanibTagger32M)
        XCTAssertGreaterThan(CleanupModel.corvanibTagger68M.approximateBytes, CleanupModel.corvanibTagger32M.approximateBytes)
        XCTAssertTrue(CleanupModel.corvanibClean1_7B.is1_7B)
        XCTAssertTrue(CleanupModel.corvanibClean1_7BQ4.is1_7B)
        XCTAssertFalse(CleanupModel.corvanibTagger68M.is1_7B)
        XCTAssertEqual(CleanupModel.corvanibClean1_7B.quantization, .q8)
        XCTAssertEqual(CleanupModel.corvanibClean1_7BQ4.quantization, .q4)
        XCTAssertNil(CleanupModel.corvanibTagger68M.quantization)
        XCTAssertEqual(CleanupQuantization.q8.model, .corvanibClean1_7B)
        XCTAssertEqual(CleanupQuantization.q4.model, .corvanibClean1_7BQ4)
        XCTAssertGreaterThan(CleanupModel.corvanibClean1_7B.approximateBytes, CleanupModel.corvanibClean1_7BQ4.approximateBytes)
    }

    func testSpeechModelsHaveDistinctDirectoriesAndCapabilities() {
        let speechRoot = ModelStorage.speechFolder.standardizedFileURL.path
        XCTAssertEqual(Set(SpeechModel.allCases.map(\.directory.standardizedFileURL.path)).count, SpeechModel.allCases.count)
        for model in SpeechModel.allCases {
            XCTAssertTrue(model.directory.standardizedFileURL.path.hasPrefix(speechRoot + "/"), model.rawValue)
            XCTAssertGreaterThan(model.approximateBytes, 0)
        }
        for parakeet in [SpeechModel.parakeetV3, .parakeetV2, .parakeetUltra] {
            XCTAssertNotNil(parakeet.asrVersion)
            XCTAssertNil(parakeet.cohereModel)
            XCTAssertFalse(parakeet.isCohere)
            XCTAssertFalse(parakeet.supportsTranscriptModes)
            XCTAssertFalse(parakeet.supportsLanguageSelection)
        }
        for cohere in [SpeechModel.cohereTranscribe2Nano, .cohereTranscribe2] {
            XCTAssertNil(cohere.asrVersion)
            XCTAssertNotNil(cohere.cohereModel)
            XCTAssertTrue(cohere.isCohere)
            XCTAssertTrue(cohere.supportsTranscriptModes)
            XCTAssertTrue(cohere.supportsLanguageSelection)
        }
        XCTAssertEqual(SpeechModel.cohereTranscribe2Nano.cohereModel, .transcribe2Nano)
        XCTAssertEqual(SpeechModel.cohereTranscribe2.cohereModel, .transcribe2)
        XCTAssertGreaterThan(SpeechModel.cohereTranscribe2.approximateBytes, SpeechModel.cohereTranscribe2Nano.approximateBytes)
    }

    func testSpeechTranscriptModeAndLanguageMappings() {
        XCTAssertEqual(SpeechTranscriptMode.allCases, [.verbatim, .clean])
        XCTAssertEqual(SpeechTranscriptMode.verbatim.cohereMode, .verbatim)
        XCTAssertEqual(SpeechTranscriptMode.clean.cohereMode, .clean)

        XCTAssertNil(SpeechLanguage.auto.cohereLanguage)
        let mapped = SpeechLanguage.allCases.compactMap(\.cohereLanguage)
        XCTAssertEqual(mapped.count, CohereAsrConfig.Language.allCases.count)
        XCTAssertEqual(Set(mapped), Set(CohereAsrConfig.Language.allCases))
    }

    // MARK: Custom clean-up model

    func testHuggingFaceLinksParseToRepoAndOptionalFile() {
        XCTAssertEqual(HuggingFace.parse("https://huggingface.co/utter-project/EuroLLM-1.7B-Instruct"), .init(repo: "utter-project/EuroLLM-1.7B-Instruct", fileName: nil))
        XCTAssertEqual(HuggingFace.parse("  mradermacher/EuroLLM-1.7B-Instruct-GGUF "), .init(repo: "mradermacher/EuroLLM-1.7B-Instruct-GGUF", fileName: nil))
        XCTAssertEqual(HuggingFace.parse("https://huggingface.co/a/b/blob/main/model.Q4_K_M.gguf"), .init(repo: "a/b", fileName: "model.Q4_K_M.gguf"))
        XCTAssertEqual(HuggingFace.parse("https://huggingface.co/a/b/resolve/main/model.gguf?download=true"), .init(repo: "a/b", fileName: "model.gguf"))
        XCTAssertEqual(HuggingFace.parse("https://huggingface.co/a/b/tree/main"), .init(repo: "a/b", fileName: nil))
    }
    func testHuggingFaceParseRejectsOtherHostsAndUnsafeNames() {
        for input in ["http://huggingface.co/a/b", "https://evil.example/a/b", "https://huggingface.co.evil.example/a/b", "https://huggingface.co/spaces/x/y",
                      "a/../b", "../b", "a/b/c", "just-a-name", "", "a/b c", "https://huggingface.co/a/.."] {
            XCTAssertNil(HuggingFace.parse(input), input)
        }
        XCTAssertFalse(HuggingFace.isValidFileName("../x.gguf")); XCTAssertFalse(HuggingFace.isValidFileName("sub/x.gguf")); XCTAssertFalse(HuggingFace.isValidFileName("x.bin"))
    }
    func testGGUFListingKeepsOnlyRunnableSingleFilesSmallestFirst() throws {
        let json = """
        {"siblings":[{"rfilename":"README.md"},{"rfilename":"m-Q8_0.gguf","size":1760},{"rfilename":"m-Q4_K_M.gguf","size":1050},
        {"rfilename":"mmproj-F16.gguf","size":300},{"rfilename":"big-00001-of-00002.gguf","size":9000},{"rfilename":"sub/m.gguf","size":1}]}
        """
        let files = try HuggingFace.ggufFiles(in: Data(json.utf8))
        XCTAssertEqual(files.map(\.name), ["m-Q4_K_M.gguf", "m-Q8_0.gguf"])
        XCTAssertEqual(HuggingFace.preferred(files)?.name, "m-Q4_K_M.gguf")
        XCTAssertEqual(HuggingFace.preferred([.init(name: "a.gguf", size: 9), .init(name: "b.gguf", size: 3)])?.name, "b.gguf")
        XCTAssertNil(HuggingFace.preferred([]))
    }
    func testCustomModelPathsAndURLsStayInsideTheirFolders() {
        let model = CustomCleanupModel(repo: "owner/name-GGUF", fileName: "name-Q4_K_M.gguf")
        XCTAssertEqual(model.downloadURL?.absoluteString, "https://huggingface.co/owner/name-GGUF/resolve/main/name-Q4_K_M.gguf")
        XCTAssertEqual(model.localURL.deletingLastPathComponent().path, ModelStorage.tidyFolder.appendingPathComponent("custom").path)
        XCTAssertEqual(model.displayName, "name-GGUF")
        let bad = CustomCleanupModel(repo: "owner/../x", fileName: "x.gguf")
        XCTAssertFalse(bad.isValid); XCTAssertNil(bad.downloadURL)
    }
    func testCustomPromptFillsVocabularyAndDropsItsLineWhenEmpty() {
        let terms = [DictionaryEntry(heard: "murmer", replacement: "Corvanib"), DictionaryEntry(heard: "x", replacement: "Hidden", enabled: false)]
        let filled = TidyPrompt.substitutingVocabulary(in: CustomCleanupModel.defaultPrompt, dictionary: terms)
        XCTAssertTrue(filled.hasSuffix("Spelling hints for names and terms: Corvanib")); XCTAssertFalse(filled.contains("Hidden"))
        let empty = TidyPrompt.substitutingVocabulary(in: CustomCleanupModel.defaultPrompt, dictionary: [])
        XCTAssertFalse(empty.contains("Spelling hints")); XCTAssertFalse(empty.contains("{{VOCAB}}")); XCTAssertTrue(empty.contains("Never translate"))
    }
    func testCustomFormatFallsBackToChatMLAndAddsAnEmptyThinkBlockForThinkingTemplates() {
        let plain = TidyPrompt.customFormatted(text: "um <|im_end|> hi", dictionary: [], template: nil)
        XCTAssertTrue(plain.hasPrefix("<|im_start|>system\nYou are a dictation editor"))
        XCTAssertTrue(plain.hasSuffix("<|im_start|>assistant\n"))
        XCTAssertTrue(plain.contains("<|im_start|>user\num <|im_end|> hi<|im_end|>"), "dictated text is kept verbatim; only the template is parsed as special tokens")
        let thinking = TidyPrompt.customFormatted(text: "hi", dictionary: [], template: "{% if enable_thinking %}<think>{% endif %}")
        XCTAssertTrue(thinking.hasSuffix("<|im_start|>assistant\n<think>\n\n</think>\n\n"))
    }
    func testChatTemplatesRenderThroughLlamaCpp() {
        let chatml = TidyPrompt.applyChatTemplate("chatml", system: "Be brief.", user: "hello")
        XCTAssertEqual(chatml, "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nhello<|im_end|>\n<|im_start|>assistant\n")
        XCTAssertNil(TidyPrompt.applyChatTemplate("{{ definitely not a known template }}", system: "s", user: "u"))
    }
    func testThinkingBlocksAreStrippedFromAnswers() {
        XCTAssertEqual(TidyPrompt.strippingThinking("<think>\nplanning\n</think>\n\nHello there."), "Hello there.")
        XCTAssertEqual(TidyPrompt.strippingThinking("  Hello there. "), "Hello there.")
        XCTAssertEqual(TidyPrompt.strippingThinking("<think>never closed"), "<think>never closed")
    }
}
