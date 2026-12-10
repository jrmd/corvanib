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
