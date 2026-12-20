import XCTest
@testable import CorvanibCore

final class PhoneticMatcherTests: XCTestCase {

    // MARK: - Double Metaphone & Edit Distance

    func testDoubleMetaphoneAlignsPhoneticEquivalentsAndSeparatesDistinctTerms() {
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Kubernetes").primary, PhoneticMatcher.doubleMetaphone("Kubernetis").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Kubernetes").primary, PhoneticMatcher.doubleMetaphone("Cubernetis").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Corvanib").primary, PhoneticMatcher.doubleMetaphone("Corvanip").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Corvanib").primary, PhoneticMatcher.doubleMetaphone("Corvaneb").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Pydantic").primary, PhoneticMatcher.doubleMetaphone("Pydantik").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("GraphQL").primary, PhoneticMatcher.doubleMetaphone("GrafQL").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Jerome").primary, PhoneticMatcher.doubleMetaphone("Gerome").alternate)
        XCTAssertNotNil(PhoneticMatcher.matchScore(token: "Gerome", target: "Jerome"))
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Duncan").primary, PhoneticMatcher.doubleMetaphone("Dunkin").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Phantom").primary, PhoneticMatcher.doubleMetaphone("Fantom").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("Anthropic").alternate, PhoneticMatcher.doubleMetaphone("Antropic").primary)

        // Tail resolution distinguishes longer unrelated words.
        XCTAssertNotEqual(PhoneticMatcher.doubleMetaphone("Kubernetes").primary, PhoneticMatcher.doubleMetaphone("Copernicus").primary)
        XCTAssertNotEqual(PhoneticMatcher.doubleMetaphone("Corvanib").primary, PhoneticMatcher.doubleMetaphone("Carnival").primary)
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("").primary, "")
        XCTAssertEqual(PhoneticMatcher.doubleMetaphone("123!").primary, "")
    }

    func testEditDistanceAndTranspositionHandling() {
        XCTAssertEqual(PhoneticMatcher.levenshteinDistance("corvanib", "corvanip"), 1)
        XCTAssertEqual(PhoneticMatcher.levenshteinDistance("corvanib", "corvnaib"), 2)
        XCTAssertEqual(PhoneticMatcher.damerauLevenshteinDistance("corvanib", "corvnaib"), 1)
        XCTAssertEqual(PhoneticMatcher.normalizedSimilarity("corvanib", "corvanib"), 1.0, accuracy: 0.0001)
        XCTAssertEqual(PhoneticMatcher.normalizedSimilarity("corvanib", "corvanip"), 0.875, accuracy: 0.0001)
    }

    // MARK: - Guardrails: short words and common English words

    func testShortWordsUnderFourCharactersNeverFuzzyMatch() {
        XCTAssertNil(PhoneticMatcher.matchScore(token: "kat", target: "cat"))
        XCTAssertNil(PhoneticMatcher.matchScore(token: "get", target: "Git"))
        XCTAssertNil(PhoneticMatcher.matchScore(token: "ape", target: "API"))

        let entries = [
            DictionaryEntry(heard: "", replacement: "Git"),
            DictionaryEntry(heard: "", replacement: "Nix"),
            DictionaryEntry(heard: "", replacement: "Zed")
        ]
        XCTAssertEqual(DictionaryReplacer.apply("get the nix and said", entries: entries, fuzzyMatching: true), "get the nix and said")
    }

    func testCommonEnglishWordsAreNeverCorrupted() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Pydantic"),
            DictionaryEntry(heard: "", replacement: "Kubernetes"),
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Claude"),
            DictionaryEntry(heard: "", replacement: "Docker"),
            DictionaryEntry(heard: "", replacement: "Cooke"),
            DictionaryEntry(heard: "", replacement: "Supabase")
        ]
        let sentence = "Please do not be pedantic; the doctor doesn't cook in the cloud, and a superb calendar or network should never change."
        XCTAssertEqual(DictionaryReplacer.apply(sentence, entries: entries, fuzzyMatching: true), sentence)
    }

    func testIntentionalPluralsAndCodeIdentifiersAreNotCorrupted() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Kubernetes")
        ]
        XCTAssertEqual(DictionaryReplacer.apply("Running two Corvanibs on v2kubernetis and corvanip_dev", entries: entries, fuzzyMatching: true),
                       "Running two Corvanibs on v2kubernetis and corvanip_dev")
    }

    func testUnrelatedNonCommonWordsAreRejected() {
        XCTAssertNil(PhoneticMatcher.matchScore(token: "cabernet", target: "Kubernetes"))
        XCTAssertNil(PhoneticMatcher.matchScore(token: "copernicus", target: "Kubernetes"))
        XCTAssertNil(PhoneticMatcher.matchScore(token: "covenant", target: "Corvanib"))
        XCTAssertNil(PhoneticMatcher.matchScore(token: "carnival", target: "Corvanib"))
    }

    // MARK: - High-confidence proper noun & jargon matching

    func testReplacesHighConfidenceTechnicalJargonAndProperNounMishearings() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Kubernetes"),
            DictionaryEntry(heard: "", replacement: "Supabase"),
            DictionaryEntry(heard: "", replacement: "Pydantic"),
            DictionaryEntry(heard: "", replacement: "Anthropic"),
            DictionaryEntry(heard: "", replacement: "PyTorch"),
            DictionaryEntry(heard: "", replacement: "GraphQL"),
            DictionaryEntry(heard: "postgres", replacement: "PostgreSQL")
        ]

        let input = "We deployed Corvanip on Cubernetis using Superbase, Pydantik, Antropic, PyTorsch, GrafQL, and Postgress."
        let expected = "We deployed Corvanib on Kubernetes using Supabase, Pydantic, Anthropic, PyTorch, GraphQL, and PostgreSQL."
        XCTAssertEqual(DictionaryReplacer.apply(input, entries: entries, fuzzyMatching: true), expected)
    }

    func testFixesCasingAndPossessivesForVocabularyOnlyEntries() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "GitHub")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Check corvanip's repo on github today.", entries: entries, fuzzyMatching: true),
            "Check Corvanib's repo on GitHub today."
        )
    }

    func testMultiWordProperNounsAndSplitCompounds() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Jerome Duncan"),
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Supabase")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Ask Jerome Dunkin about corva nip and a super base.", entries: entries, fuzzyMatching: true),
            "Ask Jerome Duncan about Corvanib and a super base.",
            "non-common split compound matches while two common English words ('super base') stay untouched"
        )
    }

    func testCompoundSplittingNeverCorruptsCommonShortWordEnglishPhrases() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Tailwind"),
            DictionaryEntry(heard: "", replacement: "FastAPI"),
            DictionaryEntry(heard: "", replacement: "InVision"),
            DictionaryEntry(heard: "", replacement: "PyTorch"),
            DictionaryEntry(heard: "", replacement: "Corvanib")
        ]
        let sentence = "At the tail end we built a fast app in vision and lit it by torch, pie torch, for corva nip."
        let expected = "At the tail end we built a fast app in vision and lit it by torch, pie torch, for Corvanib."
        XCTAssertEqual(DictionaryReplacer.apply(sentence, entries: entries, fuzzyMatching: true), expected)
    }

    func testSiblingVocabularyEntriesNeverOverwriteExactMatches() {
        let singleWordEntries = [
            DictionaryEntry(heard: "", replacement: "Stefan"),
            DictionaryEntry(heard: "", replacement: "Stephan")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Stefan and Stephan met stephan today.", entries: singleWordEntries, fuzzyMatching: true),
            "Stefan and Stephan met Stephan today."
        )

        let multiWordEntries = [
            DictionaryEntry(heard: "", replacement: "Stefan Smith"),
            DictionaryEntry(heard: "", replacement: "Stephan Smith"),
            DictionaryEntry(heard: "", replacement: "Stephan")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Stefan Smith emailed Stephan Smith.", entries: multiWordEntries, fuzzyMatching: true),
            "Stefan Smith emailed Stephan Smith."
        )
    }

    // MARK: - Priority, flags, and opt-out

    func testExactMatchesAndMultiWordPhrasesTakePriorityOverFuzzyMatches() {
        let entries = [
            DictionaryEntry(heard: "corva nip pro", replacement: "Corvanib Pro"),
            DictionaryEntry(heard: "", replacement: "Corvanib")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Try corva nip pro and corvanip.", entries: entries, fuzzyMatching: true),
            "Try Corvanib Pro and Corvanib."
        )
    }

    func testFuzzyMatchingOptOutLeavesNearMatchesUntouched() {
        let entries = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Kubernetes")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("corva nib and Corvanip on Kubernetis", entries: entries, fuzzyMatching: false),
            "Corvanib and Corvanip on Kubernetis"
        )
    }

    func testCaseSensitiveDisabledAndSnippetEntriesNeverFuzzyMatch() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Corvanib", caseSensitive: true),
            DictionaryEntry(heard: "", replacement: "Kubernetes", enabled: false),
            DictionaryEntry(heard: "my kubernetis", replacement: "EXPANDED_SNIPPET", kind: .snippet)
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Corvanip Kubernetis my kubernetez", entries: entries, fuzzyMatching: true),
            "Corvanip Kubernetis my kubernetez"
        )
    }

    func testPipelineFuzzyToggleSetterWorksWithoutUnloading() async throws {
        let pipeline = DictationPipeline(cleanupEnabled: false)
        await pipeline.setFuzzyDictionaryMatching(false)
        await pipeline.setFuzzyDictionaryMatching(true)
        let loaded = await pipeline.isSpeechLoaded
        XCTAssertFalse(loaded)
    }

    func testSplitCompoundsSupportPhoneticDist1HyphensAndThreeWordSplits() {
        let entries = [
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Canicross"),
            DictionaryEntry(heard: "", replacement: "Tailwind"),
            DictionaryEntry(heard: "", replacement: "FastAPI"),
            DictionaryEntry(heard: "", replacement: "InVision"),
            DictionaryEntry(heard: "", replacement: "PyTorch"),
            DictionaryEntry(heard: "", replacement: "Supabase")
        ]

        XCTAssertEqual(
            DictionaryReplacer.apply("Inspired by Carver Nib and Carver-Nib.", entries: entries, fuzzyMatching: true),
            "Inspired by Corvanib and Corvanib."
        )
        XCTAssertEqual(
            DictionaryReplacer.apply("Check corva-nib and canny-cross today.", entries: entries, fuzzyMatching: true),
            "Check Corvanib and Canicross today."
        )
        XCTAssertEqual(
            DictionaryReplacer.apply("Try cor va nib and core va nip.", entries: entries, fuzzyMatching: true),
            "Try Corvanib and Corvanib."
        )

        // Adjacent prepositions/short words next to a single-word fuzzy match are never swallowed.
        let prepEntries = [
            DictionaryEntry(heard: "", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Kubernetes"),
            DictionaryEntry(heard: "", replacement: "Supabase")
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Run Corvanip on Cubernetis for Superbase", entries: prepEntries, fuzzyMatching: true),
            "Run Corvanib on Kubernetes for Supabase"
        )

        // Common English phrases remain untouched (2-word and 3-word).
        let safeSentence = "At the tail end we built a fast app in vision and lit it by torch, pie torch, with a super base and can do it."
        XCTAssertEqual(
            DictionaryReplacer.apply(safeSentence, entries: entries, fuzzyMatching: true),
            safeSentence
        )
    }
}
