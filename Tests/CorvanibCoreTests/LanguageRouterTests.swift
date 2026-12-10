import XCTest
@testable import CorvanibCore

private actor RoutingSpyTidier: TextTidying {
    var prepareCount = 0
    var tidyCount = 0
    var unloadCount = 0
    var lastInput: String?
    var lastDictionary: [DictionaryEntry] = []
    var resultPrefix: String
    var failure: String?

    init(resultPrefix: String = "CLEANED:", failure: String? = nil) {
        self.resultPrefix = resultPrefix
        self.failure = failure
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        prepareCount += 1
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        tidyCount += 1
        lastInput = text
        lastDictionary = dictionary
        if let failure { throw CoreError.message(failure) }
        return "\(resultPrefix) \(text)"
    }

    func unload() async {
        unloadCount += 1
    }
}

final class LanguageRouterTests: XCTestCase {
    // MARK: - Real NaturalLanguage Detection

    func testEnglishSentencesRouteToPrimaryModel() {
        let samples = [
            "Um so we need to send the invoice to Acme by Thursday afternoon please.",
            "Let's deploy the Kubernetes cluster with PostgreSQL and SwiftUI previews today.",
            "Can you remind me to pick up oat milk and book the dentist appointment tomorrow?"
        ]
        for sample in samples {
            let outcome = LanguageRouter.route(text: sample, activeModel: .corvanibTagger68M)
            XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M), "Expected English routing for: \(sample)")
            XCTAssertNil(outcome.skippedReason)
            XCTAssertNil(outcome.detectedNonEnglishLanguage)
        }
    }

    func testShortEnglishPhrasesAreNeverMisclassifiedAsNonEnglish() {
        let shortPhrases = [
            "",
            "   ",
            "ok",
            "yes",
            "no thanks",
            "hello world",
            "sounds good",
            "see you soon",
            "12345 67890",
            "merci", // too short for Latin detection without explicit language
            "bonjour" // single Latin word stays safe
        ]
        for phrase in shortPhrases {
            let outcome = LanguageRouter.route(text: phrase, activeModel: .corvanibTagger68M)
            XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M), "Short phrase should not trigger skip: \(phrase)")
        }
    }

    func testNonEnglishLatinSentencesSkipEnglishOnlyCleanup() {
        let samples: [(text: String, expectedCode: String)] = [
            ("Bonjour tout le monde, nous devons envoyer la facture demain matin avant midi.", "fr"),
            ("Guten Morgen zusammen, wir müssen das Treffen leider auf morgen Nachmittag verschieben.", "de"),
            ("Hola a todos, necesitamos revisar el informe financiero antes de la reunión de mañana.", "es"),
            ("Ciao a tutti, dobbiamo preparare la presentazione per il cliente entro venerdì mattina.", "it")
        ]
        for (sample, expectedCode) in samples {
            let outcome = LanguageRouter.route(text: sample, activeModel: .corvanibTagger68M)
            guard case .skippedNonEnglish(let detected, let activeModel) = outcome else {
                XCTFail("Expected skippedNonEnglish for \(expectedCode), got \(outcome)")
                continue
            }
            XCTAssertEqual(activeModel, .corvanibTagger68M)
            XCTAssertEqual(detected.code, expectedCode)
            XCTAssertFalse(detected.isExplicit)
            XCTAssertFalse(detected.isEnglish)
            XCTAssertNotNil(outcome.skippedReason)
            XCTAssertTrue(outcome.skippedReason?.contains("Clean Tagger (68M)") == true)
        }
    }

    func testNonLatinScriptsAreDetectedEvenWhenShort() {
        let samples = [
            "こんにちは",
            "你好世界今天",
            "안녕하세요 반갑습니다",
            "مرحبا بكم جميعا",
            "Καλημέρα σε όλους",
            "Привет как дела"
        ]
        for sample in samples {
            let outcome = LanguageRouter.route(text: sample, activeModel: .corvanibClean1_7B)
            guard case .skippedNonEnglish(let detected, let activeModel) = outcome else {
                XCTFail("Expected non-Latin skip for \(sample), got \(outcome)")
                continue
            }
            XCTAssertEqual(activeModel, .corvanibClean1_7B)
            XCTAssertFalse(detected.isEnglish)
            XCTAssertNotNil(outcome.skippedReason)
        }
    }

    func testEnglishSentenceWithSingleNonLatinSymbolStaysEnglish() {
        let sample = "We should check whether α is greater than zero before shipping the next release."
        let outcome = LanguageRouter.route(text: sample, activeModel: .corvanibTagger68M)
        XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M))
    }

    // MARK: - Explicit SpeechLanguage & Cohere Rules

    func testExplicitNonEnglishSpeechLanguageOnCohereSkipsEvenShortText() {
        let outcome = LanguageRouter.route(
            text: "bonjour",
            activeModel: .corvanibTagger68M,
            speechModel: .cohereTranscribe2Nano,
            speechLanguage: .french,
            cohereTranscriptMode: .verbatim
        )
        XCTAssertEqual(
            outcome,
            .skippedNonEnglish(
                detectedLanguage: DetectedLanguage(code: "fr", confidence: 1.0, isExplicit: true),
                activeModel: .corvanibTagger68M
            )
        )
    }

    func testExplicitEnglishSpeechLanguageOnCohereKeepsPrimaryCleanup() {
        let outcome = LanguageRouter.route(
            text: "Bonjour tout le monde, nous devons envoyer la facture demain matin.",
            activeModel: .corvanibTagger68M,
            speechModel: .cohereTranscribe2,
            speechLanguage: .english
        )
        XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M))
    }

    func testExplicitSpeechLanguageIsIgnoredWhenActiveSpeechModelDoesNotSupportLanguageSelection() {
        // Parakeet v3 hides the language picker, so a leftover `.french` value must not block English dictations.
        let outcome = LanguageRouter.route(
            text: "Please send the updated quarterly report to the engineering team before five.",
            activeModel: .corvanibTagger68M,
            speechModel: .parakeetV3,
            speechLanguage: .french
        )
        XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M))
    }

    func testCohereCleanModeProducesHandledByCohereOutcome() {
        let outcome = LanguageRouter.route(
            text: "Bonjour tout le monde, nous devons envoyer la facture demain matin avant midi.",
            activeModel: .corvanibTagger68M,
            speechModel: .cohereTranscribe2,
            speechLanguage: .auto,
            cohereTranscriptMode: .clean
        )
        guard case .handledByCohereCleanMode(let detected, let speech) = outcome else {
            return XCTFail("Expected handledByCohereCleanMode, got \(outcome)")
        }
        XCTAssertEqual(detected.code, "fr")
        XCTAssertEqual(speech, .cohereTranscribe2)
        XCTAssertTrue(outcome.isCohereHandled)
        XCTAssertEqual(outcome.skippedReason, "French detected — cleaned by Cohere 2.0")
    }

    func testEffectiveCohereTranscriptModeSwitchesToCleanForExplicitNonEnglish() {
        let promoted = LanguageRouter.effectiveCohereTranscriptMode(
            configured: .verbatim,
            speechModel: .cohereTranscribe2Nano,
            speechLanguage: .german,
            cleanupEnabled: true,
            cleanupModel: .corvanibTagger68M,
            autoRouteByLanguage: true,
            customFallbackAvailable: false
        )
        XCTAssertEqual(promoted, .clean)

        // Does not override when auto-routing is off, language is auto/English, custom fallback is active, or cleanup is off/custom.
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .german,
                cleanupEnabled: true,
                cleanupModel: .corvanibTagger68M,
                autoRouteByLanguage: false,
                customFallbackAvailable: false
            ),
            .verbatim
        )
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .auto,
                cleanupEnabled: true,
                cleanupModel: .corvanibTagger68M,
                autoRouteByLanguage: true,
                customFallbackAvailable: false
            ),
            .verbatim
        )
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .english,
                cleanupEnabled: true,
                cleanupModel: .corvanibTagger68M,
                autoRouteByLanguage: true,
                customFallbackAvailable: false
            ),
            .verbatim
        )
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .german,
                cleanupEnabled: true,
                cleanupModel: .corvanibTagger68M,
                autoRouteByLanguage: true,
                customFallbackAvailable: true
            ),
            .verbatim
        )
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .german,
                cleanupEnabled: true,
                cleanupModel: .custom,
                autoRouteByLanguage: true,
                customFallbackAvailable: false
            ),
            .verbatim
        )
        XCTAssertEqual(
            LanguageRouter.effectiveCohereTranscriptMode(
                configured: .verbatim,
                speechModel: .cohereTranscribe2Nano,
                speechLanguage: .german,
                cleanupEnabled: false,
                cleanupModel: .corvanibTagger68M,
                autoRouteByLanguage: true,
                customFallbackAvailable: false
            ),
            .verbatim
        )
    }

    // MARK: - Fallback, Custom Primary, and Toggle Off

    func testCustomFallbackRoutesNonEnglishToCustomModel() {
        let outcome = LanguageRouter.route(
            text: "Bonjour tout le monde, nous devons envoyer la facture demain matin avant midi.",
            activeModel: .corvanibTagger68M,
            customFallbackAvailable: true
        )
        guard case .routeToCustomFallback(let detected) = outcome else {
            return XCTFail("Expected routeToCustomFallback, got \(outcome)")
        }
        XCTAssertEqual(detected.code, "fr")
        XCTAssertNil(outcome.skippedReason)
    }

    func testCustomPrimaryModelIsNeverSkippedByLanguageRouter() {
        let outcome = LanguageRouter.route(
            text: "こんにちは、明日の会議について確認したいことがあります。",
            activeModel: .custom,
            autoRouteByLanguage: true
        )
        XCTAssertEqual(outcome, .usePrimary(.custom))
    }

    func testAutoRouteDisabledAlwaysUsesPrimaryModel() {
        let outcome = LanguageRouter.route(
            text: "Bonjour tout le monde, nous devons envoyer la facture demain matin avant midi.",
            activeModel: .corvanibTagger68M,
            autoRouteByLanguage: false
        )
        XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M))
    }

    // MARK: - Deterministic Threshold & Script-Fallback Edge Cases

    func testConfidenceAndEnglishMarginThresholds() {
        let longText = "This sample has enough letters and words to reach the detector."

        // Just below minimumConfidence (0.72) -> stays primary.
        let lowConfidence = LanguageRouter.route(
            text: longText,
            activeModel: .corvanibTagger68M,
            detect: { _ in [("fr", 0.71), ("en", 0.10)] }
        )
        XCTAssertEqual(lowConfidence, .usePrimary(.corvanibTagger68M))

        // At minimumConfidence with low English probability -> skips.
        let confident = LanguageRouter.route(
            text: longText,
            activeModel: .corvanibTagger68M,
            detect: { _ in [("fr", 0.72), ("en", 0.24)] }
        )
        XCTAssertEqual(
            confident,
            .skippedNonEnglish(
                detectedLanguage: DetectedLanguage(code: "fr", confidence: 0.72, isExplicit: false),
                activeModel: .corvanibTagger68M
            )
        )

        // High English secondary probability (>= 0.25) -> ambiguous, stays primary.
        let ambiguous = LanguageRouter.route(
            text: longText,
            activeModel: .corvanibTagger68M,
            detect: { _ in [("fr", 0.74), ("en", 0.25)] }
        )
        XCTAssertEqual(ambiguous, .usePrimary(.corvanibTagger68M))
    }

    func testNonLatinScriptFallbackWhenRecognizerReturnsNoHypotheses() {
        let outcome = LanguageRouter.route(
            text: "こんにちは",
            activeModel: .corvanibTagger32M,
            detect: { _ in [] }
        )
        XCTAssertEqual(
            outcome,
            .skippedNonEnglish(
                detectedLanguage: DetectedLanguage(code: "ja", confidence: 0.90, isExplicit: false),
                activeModel: .corvanibTagger32M
            )
        )
    }

    func testNFDCombiningMarksDoNotInflateWordCount() {
        // Two long NFD words (20+ letters total, 2 words) must stay below minimumLatinWords (3)
        // instead of splitting at each combining acute accent into 4+ bogus words.
        let twoNFDWords = "re\u{0301}sume\u{0301}pre\u{0301}sentation cafe\u{0301}cre\u{0300}me"
        let outcome = LanguageRouter.route(
            text: twoNFDWords,
            activeModel: .corvanibTagger68M,
            detect: { _ in [("fr", 0.99)] }
        )
        XCTAssertEqual(outcome, .usePrimary(.corvanibTagger68M), "NFD combining marks must not split a word into multiple words")
    }

    // MARK: - Pipeline Integration

    func testPipelineSkipsEnglishOnlyTidierForNonEnglishWhilePreservingDictionary() async throws {
        let primary = RoutingSpyTidier(resultPrefix: "PRIMARY")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: true,
            autoRouteCleanupByLanguage: true,
            useCustomCleanupFallback: false
        )

        let entries = [DictionaryEntry(heard: "corvanibe", replacement: "Corvanib")]
        let corrected = DictionaryReplacer.apply(
            "Bonjour tout le monde, nous utilisons corvanibe tous les jours au bureau.",
            entries: entries
        )
        let pass = try await pipeline.runCleanupPass(corrected: corrected, entries: entries, effectiveCohereMode: .verbatim)

        XCTAssertEqual(pass.final, "Bonjour tout le monde, nous utilisons Corvanib tous les jours au bureau.")
        XCTAssertNil(pass.failure)
        XCTAssertNil(pass.duration)
        XCTAssertNil(pass.modelUsed)
        XCTAssertNotNil(pass.skippedReason)
        let primaryCalls = await primary.tidyCount
        XCTAssertEqual(primaryCalls, 0, "English-only tidier must not be invoked on French text")
    }

    func testPipelineRoutesNonEnglishToCustomFallbackAndUnloadsOnToggleOff() async throws {
        let primary = RoutingSpyTidier(resultPrefix: "PRIMARY")
        let customFallback = RoutingSpyTidier(resultPrefix: "CUSTOM")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: true,
            autoRouteCleanupByLanguage: true,
            useCustomCleanupFallback: true,
            customFallbackInstalled: true,
            tidierFactory: { _ in customFallback }
        )

        let text = "Bonjour tout le monde, nous devons envoyer la facture demain matin avant midi."
        let pass = try await pipeline.runCleanupPass(corrected: text, entries: [], effectiveCohereMode: .verbatim)

        XCTAssertEqual(pass.final, "CUSTOM \(text)")
        XCTAssertNil(pass.failure)
        XCTAssertNil(pass.skippedReason)
        XCTAssertEqual(pass.modelUsed, .custom)
        if case .routeToCustomFallback(let lang) = pass.routingOutcome {
            XCTAssertEqual(lang.code, "fr")
        } else {
            XCTFail("Expected routeToCustomFallback, got \(String(describing: pass.routingOutcome))")
        }

        let primaryCalls = await primary.tidyCount
        let customPrepares = await customFallback.prepareCount
        let customCalls = await customFallback.tidyCount
        XCTAssertEqual(primaryCalls, 0)
        XCTAssertEqual(customPrepares, 1)
        XCTAssertEqual(customCalls, 1)

        // Turning off the fallback setting unloads the auxiliary custom tidier cleanly.
        await pipeline.setUseCustomCleanupFallback(false)
        let customUnloads = await customFallback.unloadCount
        XCTAssertEqual(customUnloads, 1)
    }

    func testPipelineFallbackErrorPreservesCorrectedText() async throws {
        let primary = RoutingSpyTidier(resultPrefix: "PRIMARY")
        let failingCustom = RoutingSpyTidier(failure: "gguf crashed")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: true,
            autoRouteCleanupByLanguage: true,
            useCustomCleanupFallback: true,
            customFallbackInstalled: true,
            tidierFactory: { _ in failingCustom }
        )

        let text = "Guten Morgen zusammen, wir müssen das Treffen auf morgen verschieben."
        let pass = try await pipeline.runCleanupPass(corrected: text, entries: [], effectiveCohereMode: .verbatim)

        XCTAssertEqual(pass.final, text)
        XCTAssertEqual(pass.failure, "gguf crashed")
        XCTAssertNil(pass.modelUsed)
    }

    func testPipelineRunsPrimaryTidierForEnglishAndRecordsModelUsed() async throws {
        let primary = RoutingSpyTidier(resultPrefix: "PRIMARY")
        let pipeline = DictationPipeline(
            routingTidier: primary,
            cleanupModel: .corvanibTagger68M,
            cleanupEnabled: true,
            autoRouteCleanupByLanguage: true
        )

        let text = "Please send the updated invoice to finance before Friday afternoon."
        let pass = try await pipeline.runCleanupPass(corrected: text, entries: [], effectiveCohereMode: .verbatim)

        XCTAssertEqual(pass.final, "PRIMARY \(text)")
        XCTAssertNil(pass.failure)
        XCTAssertNil(pass.skippedReason)
        XCTAssertEqual(pass.modelUsed, .corvanibTagger68M)
        XCTAssertEqual(pass.routingOutcome, .usePrimary(.corvanibTagger68M))
        let primaryCalls = await primary.tidyCount
        XCTAssertEqual(primaryCalls, 1)
    }
}
