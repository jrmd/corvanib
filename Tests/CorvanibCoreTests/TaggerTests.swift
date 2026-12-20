import XCTest
@testable import CorvanibCore

final class TaggerTests: XCTestCase {
    func testITNGrammars() {
        XCTAssertEqual(TaggerITN.format(kind: "NUM", rawTokens: ["forty-two"]), "42")
        XCTAssertEqual(TaggerITN.format(kind: "NUM", rawTokens: ["twenty", "nineteen"]), "2019")
        XCTAssertEqual(TaggerITN.format(kind: "NUM", rawTokens: ["two", "point", "five"]), "2.5")
        XCTAssertEqual(TaggerITN.format(kind: "NUM", rawTokens: ["twenty-minute"]), "20-minute")
        XCTAssertEqual(TaggerITN.format(kind: "PRICE", rawTokens: ["forty-three", "hundred", "pounds"]), "£4,300")
        XCTAssertEqual(TaggerITN.format(kind: "PRICE", rawTokens: ["twelve", "pounds", "fifty"]), "£12.50")
        XCTAssertEqual(TaggerITN.format(kind: "TIME", rawTokens: ["thirteen", "twenty"]), "13:20")
        XCTAssertEqual(TaggerITN.format(kind: "TIME", rawTokens: ["five", "oh", "five", "a", "m"]), "5:05am")
        XCTAssertEqual(TaggerITN.format(kind: "TIME", rawTokens: ["six", "pm"]), "6pm")
        XCTAssertEqual(TaggerITN.format(kind: "PCT", rawTokens: ["eighty", "eight", "percent"]), "88%")
        XCTAssertEqual(TaggerITN.format(kind: "ORD", rawTokens: ["third"]), "3rd")
        XCTAssertEqual(TaggerITN.format(kind: "SMALL", rawTokens: ["5"]), "five")
        XCTAssertEqual(TaggerITN.format(kind: "EMAIL", rawTokens: ["alex", "at", "example", "dot", "com"]), "alex@example.com")
    }

    func testVocabInjectorPreservesPossessivesAndMatchesCompounds() {
        let dict = [
            DictionaryEntry(heard: "buddy and lola", replacement: "Buddy & Lola"),
            DictionaryEntry(heard: "", replacement: "Tailscale"),
            DictionaryEntry(heard: "", replacement: "Wrexham"),
            DictionaryEntry(heard: "", replacement: "QuillDB"),
        ]
        let (out1, prot) = TaggerVocab.apply("can you ask buddy and lola's vet about tail scale and wrecks ham and quill d b", dictionary: dict)
        XCTAssertEqual(out1, "can you ask Buddy & Lola's vet about Tailscale and Wrexham and QuillDB")
        XCTAssertTrue(prot.contains("tailscale"))
        XCTAssertTrue(prot.contains("wrexham"))
    }

    func testVocabInjectorRespectsFuzzyFlagCommonWordsAndCaseSensitivity() {
        let dict = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib"),
            DictionaryEntry(heard: "", replacement: "Claude"),
            DictionaryEntry(heard: "", replacement: "Quill"),
            DictionaryEntry(heard: "", replacement: "FastAPI"),
            DictionaryEntry(heard: "", replacement: "Wrexham"),
            DictionaryEntry(heard: "", replacement: "Tailscale"),
            DictionaryEntry(heard: "", replacement: "QuillDB"),
            DictionaryEntry(heard: "", replacement: "Cat", caseSensitive: true),
        ]

        // useFuzzy: false applies explicit rules only and leaves phonetic near-misses untouched.
        let (noFuzzy, _) = TaggerVocab.apply("Use corva nib and Corvanip with tail scale.", dictionary: dict, useFuzzy: false)
        XCTAssertEqual(noFuzzy, "Use Corvanib and Corvanip with Tailscale.")

        // useFuzzy: true guards common English single words and all-common pairs while keeping canonical joins and phonByKey matches.
        let (withFuzzy, prot) = TaggerVocab.apply(
            "Check the clause and quilt in our fast app near wrecks ham, tail scale, and quill d b with a cat.",
            dictionary: dict,
            useFuzzy: true
        )
        XCTAssertEqual(
            withFuzzy,
            "Check the clause and quilt in our fast app near Wrexham, Tailscale, and QuillDB with a cat."
        )
        XCTAssertTrue(prot.contains("cat"), "case-sensitive entries stay protected for tagger casing")
    }

    func testSafetyVetoesContentDropsAndPreservesBacktracks() {
        // 1. Random unjustified deletion of content words ("the cinema") is vetoed, while hesitation ("uhh") stays deleted
        let atoms1 = TaggerSchema.atomize("what time uhh does the cinema show the film")
        var keep1 = [true, true, false, true, false, false, true, true, true]
        keep1 = TaggerSchema.applyActionSafety(atoms: atoms1, keep: keep1, protected: [])
        XCTAssertEqual(keep1, [true, true, false, true, true, true, true, true, true])

        // 2. Content "you know where" is protected when no backtrack cue follows
        let atoms2 = TaggerSchema.atomize("you know where I am")
        var keep2 = [false, false, true, true, true]
        keep2 = TaggerSchema.applyActionSafety(atoms: atoms2, keep: keep2, protected: [])
        XCTAssertEqual(keep2, [true, true, true, true, true])

        // 3. "you know where let me start over" IS allowed to delete because of the backtrack cue
        let atoms3 = TaggerSchema.atomize("you know where let me start over maybe later")
        var keep3 = [false, false, false, false, false, false, false, true, true]
        keep3 = TaggerSchema.applyActionSafety(atoms: atoms3, keep: keep3, protected: [])
        XCTAssertEqual(keep3, [false, false, false, false, false, false, false, true, true])

        // 4. Stretched hesitation "errr" is allowed to delete
        let atoms4 = TaggerSchema.atomize("errr I've been working")
        var keep4 = [false, true, true, true]
        keep4 = TaggerSchema.applyActionSafety(atoms: atoms4, keep: keep4, protected: [])
        XCTAssertEqual(keep4, [false, true, true, true])
    }

    func testSafetyProtectsContentLikeWhileDeletingFillerLikeAndBacktracks() {
        func applyKeep(_ text: String, deleting indices: Set<Int>) -> [String] {
            let atoms = TaggerSchema.atomize(text)
            let rawKeep = atoms.indices.map { !indices.contains($0) }
            let fixed = TaggerSchema.applyActionSafety(atoms: atoms, keep: rawKeep, protected: [])
            return zip(atoms, fixed).compactMap { $1 ? $0.core : nil }
        }

        // Protected content uses of "like"
        XCTAssertEqual(applyKeep("do things like power off", deleting: [2]), ["do", "things", "like", "power", "off"])
        XCTAssertEqual(applyKeep("other things like that", deleting: [2]), ["other", "things", "like", "that"])
        XCTAssertEqual(applyKeep("it seems like we are scrolling", deleting: [2]), ["it", "seems", "like", "we", "are", "scrolling"])
        XCTAssertEqual(applyKeep("do it like this", deleting: [2]), ["do", "it", "like", "this"])
        XCTAssertEqual(applyKeep("I'd like to start", deleting: [1]), ["I'd", "like", "to", "start"])

        // Filler uses of "like" stay deleted
        XCTAssertEqual(applyKeep("ummm so like can you send", deleting: [0, 1, 2]), ["can", "you", "send"])
        XCTAssertEqual(applyKeep("sometimes we like miss a lot", deleting: [2]), ["sometimes", "we", "miss", "a", "lot"])
        XCTAssertEqual(applyKeep("okay. Like can we do it", deleting: [1]), ["okay.", "can", "we", "do", "it"])

        // Backtrack span containing "like" stays deleted
        XCTAssertEqual(applyKeep("something like blue actually no green", deleting: [0, 1, 2, 3, 4]), ["green"])

        // Stutter "like like" stays deduplicated
        XCTAssertEqual(applyKeep("things like like that", deleting: [1]), ["things", "like", "that"])
    }

    func testITNSafetyFixesYearsAndSingleDigits() {
        let bTime = TaggerSchema.spanNames.firstIndex(of: "B_TIME")!
        let iTime = TaggerSchema.spanNames.firstIndex(of: "I_TIME")!
        let bNum = TaggerSchema.spanNames.firstIndex(of: "B_NUM")!
        let iNum = TaggerSchema.spanNames.firstIndex(of: "I_NUM")!

        // "in twenty nineteen" tagged as TIME -> corrected to NUM (2019)
        let atomsYear = TaggerSchema.atomize("We moved here in twenty nineteen.")
        let fixedYear = TaggerSchema.applyITNSafety(
            atoms: atomsYear,
            keep: Array(repeating: true, count: atomsYear.count),
            spanIDs: [0, 0, 0, 0, bTime, iTime]
        )
        XCTAssertEqual(fixedYear, [0, 0, 0, 0, bNum, iNum])

        // "seven of us" tagged as NUM -> cleared to O so "seven" stays a word
        let atomsSmall = TaggerSchema.atomize("table for seven of us")
        let fixedSmall = TaggerSchema.applyITNSafety(
            atoms: atomsSmall,
            keep: Array(repeating: true, count: atomsSmall.count),
            spanIDs: [0, 0, bNum, 0, 0]
        )
        XCTAssertEqual(fixedSmall, [0, 0, 0, 0, 0])
    }

    func testChunkSeamMappingThroughVocabAndAtomizer() {
        let dict = [DictionaryEntry(heard: "", replacement: "Tailscale")]
        let input = "We checked tail scale pauses cause capitalization in logs."
        let inputSeam = ("We checked tail scale pauses cause" as NSString).length

        let vocabRes = TaggerVocab.applyMappingOffsets(
            input,
            dictionary: dict,
            applyExplicitReplacements: true,
            useFuzzy: true,
            utf16Offsets: [inputSeam]
        )
        XCTAssertEqual(vocabRes.text, "We checked Tailscale pauses cause capitalization in logs.")
        XCTAssertEqual(vocabRes.utf16Offsets, [("We checked Tailscale pauses cause" as NSString).length])

        let (atoms, chunkSeamAtoms) = TaggerSchema.atomizeMappingSeams(vocabRes.text, seamUTF16Offsets: vocabRes.utf16Offsets)
        XCTAssertEqual(atoms.map(\.core), ["We", "checked", "Tailscale", "pauses", "cause", "capitalization", "in", "logs."])
        XCTAssertEqual(chunkSeamAtoms, [4]) // atom 4 == "cause"
    }

    func testChunkSeamExemptsBoundaryFromCleanSurfacePunctAndCaseVeto() {
        // Surface looks clean (starts with uppercase "We", ends with "?", no hesitations, all kept),
        // so non-seam positions stay protected by the 0.92 clean-surface veto while the chunk seam is free.
        let text = "We shipped the fix yesterday can you test it today?"
        let seamOffset = ("We shipped the fix yesterday" as NSString).length
        let (atoms, chunkSeamAtoms) = TaggerSchema.atomizeMappingSeams(text, seamUTF16Offsets: [seamOffset])
        XCTAssertEqual(chunkSeamAtoms, [4]) // "yesterday"

        let n = atoms.count
        let keep = Array(repeating: true, count: n)
        let survSpans = (0..<n).map { (first: $0, last: $0) }

        // Helper logits where `winner` has ~0.82 softmax probability (high enough to win, below 0.92 clean-surface veto).
        func moderateLogits(count: Int, winner: Int) -> [Double] {
            var v = [Double](repeating: 0.0, count: count)
            v[winner] = 4.2 // exp(4.2) / (exp(4.2) + count - 1) ~ 0.80–0.90 depending on count
            return v
        }
        func keepRawLogits(count: Int) -> [Double] {
            var v = [Double](repeating: 0.0, count: count)
            v[0] = 6.0
            return v
        }

        // 1. Punctuation test: moderate-confidence punctPeriod at BOTH non-seam atom 1 ("shipped") and seam atom 4 ("yesterday").
        var punctLogits = Array(repeating: keepRawLogits(count: TaggerSchema.numPuncts), count: n)
        punctLogits[1] = moderateLogits(count: TaggerSchema.numPuncts, winner: TaggerSchema.punctPeriod) // ~0.81
        punctLogits[4] = moderateLogits(count: TaggerSchema.numPuncts, winner: TaggerSchema.punctPeriod) // ~0.81
        let caseLogits = Array(repeating: keepRawLogits(count: TaggerSchema.numCases), count: n)

        // Without chunkSeamAtoms, clean-surface veto blocks BOTH atom 1 and atom 4.
        let withoutSeam = TaggerSchema.applyPunctCaseSafety(
            atoms: atoms,
            keep: keep,
            survSpans: survSpans,
            punctLogitsList: punctLogits,
            caseLogits: caseLogits,
            protected: []
        )
        XCTAssertEqual(withoutSeam.punctIDs[1], TaggerSchema.punctKeepRaw)
        XCTAssertEqual(withoutSeam.punctIDs[4], TaggerSchema.punctKeepRaw)

        // With chunkSeamAtoms = [4], non-seam atom 1 stays vetoed, while seam atom 4 restores "." and capitalizes atom 5 ("Can").
        let withSeam = TaggerSchema.applyPunctCaseSafety(
            atoms: atoms,
            keep: keep,
            survSpans: survSpans,
            punctLogitsList: punctLogits,
            caseLogits: caseLogits,
            protected: [],
            chunkSeamAtoms: chunkSeamAtoms
        )
        XCTAssertEqual(withSeam.punctIDs[1], TaggerSchema.punctKeepRaw)
        XCTAssertEqual(withSeam.punctIDs[4], TaggerSchema.punctPeriod)
        XCTAssertEqual(withSeam.caseIDs[5], TaggerSchema.caseCapFirst)

        // 2. Proper-noun casing test: when seam stays punctNone, moderate-confidence caseCapFirst (~0.80) at atom 5
        //    is allowed at the chunk seam while a non-seam word stays vetoed.
        let midText = "Let's meet on monday morning."
        let midSeam = ("Let's meet on" as NSString).length
        let (midAtoms, midSeamAtoms) = TaggerSchema.atomizeMappingSeams(midText, seamUTF16Offsets: [midSeam])
        XCTAssertEqual(midSeamAtoms, [2]) // "on"
        let midN = midAtoms.count
        let midPunct = Array(repeating: keepRawLogits(count: TaggerSchema.numPuncts), count: midN)
        var midCase = Array(repeating: keepRawLogits(count: TaggerSchema.numCases), count: midN)
        // exp(2.5) / (exp(2.5) + 3) ~= 0.80 (< 0.92)
        midCase[1][TaggerSchema.caseCapFirst] = 2.5; midCase[1][0] = 0.0 // non-seam "meet"
        midCase[3][TaggerSchema.caseCapFirst] = 2.5; midCase[3][0] = 0.0 // post-seam "monday"

        let midResult = TaggerSchema.applyPunctCaseSafety(
            atoms: midAtoms,
            keep: Array(repeating: true, count: midN),
            survSpans: (0..<midN).map { ($0, $0) },
            punctLogitsList: midPunct,
            caseLogits: midCase,
            protected: [],
            chunkSeamAtoms: midSeamAtoms
        )
        XCTAssertEqual(midResult.caseIDs[1], TaggerSchema.caseKeepRaw, "Non-seam moderate casing change must remain vetoed on clean surface")
        XCTAssertEqual(midResult.caseIDs[3], TaggerSchema.caseCapFirst, "Post-seam proper noun casing must not be vetoed")
    }

    /// Runs the real Core ML tagger bundles when installed locally on this Mac (or when CORVANIB_LIVE=1).
    func testLiveCoreMLTaggerIfInstalled() async throws {
        let models = [CleanupModel.corvanibTagger68M, .corvanibTagger32M].filter(\.isInstalled)
        try XCTSkipIf(models.isEmpty, "No local tagger bundle installed in Application Support.")

        let dict = [
            DictionaryEntry(heard: "buddy and lola", replacement: "Buddy & Lola"),
            DictionaryEntry(heard: "", replacement: "Tailscale"),
        ]
        for model in models {
            let tidier = TaggerTidier(model: model)
            try await tidier.prepare()

            let t0 = Date()
            let r1 = try await tidier.tidy("ummm so like can you send the report by friday actually make that monday", dictionary: dict)
            let ms = Date().timeIntervalSince(t0) * 1000
            XCTAssertEqual(r1, "Can you send the report by Monday?", "[\(model.shortName)] \(r1)")
            print("[\(model.shortName)] (\(String(format: "%.1f", ms)) ms) -> \(r1)")

            let r2 = try await tidier.tidy("can you ask buddy and lola's vet whether thursday at four thirty is still free", dictionary: dict)
            XCTAssertEqual(r2, "Can you ask Buddy & Lola's vet whether Thursday at 4:30 is still free?", "[\(model.shortName)] \(r2)")

            let r3 = try await tidier.tidy("we moved here in twenty nineteen full stop", dictionary: dict)
            XCTAssertEqual(r3, "We moved here in 2019.", "[\(model.shortName)] \(r3)")

            let r4 = try await tidier.tidy("It's sort of blue, more of a grey really.", dictionary: dict)
            XCTAssertEqual(r4, "It's sort of blue, more of a grey really.", "[\(model.shortName)] \(r4)")

            await tidier.unload()
        }
    }
}
