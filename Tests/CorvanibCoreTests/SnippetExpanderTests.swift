import XCTest
@testable import CorvanibCore

final class SnippetExpanderTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let enUS = Locale(identifier: "en_US")
    /// Thursday, December 10, 2026 at 14:35:00 UTC.
    private var fixedDate: Date {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = utc
        comps.year = 2026; comps.month = 12; comps.day = 10
        comps.hour = 14; comps.minute = 35; comps.second = 0
        return comps.date!
    }

    // MARK: - Dynamic tokens

    func testExpandsAllSupportedDynamicTokensDeterministically() {
        let date = fixedDate
        let expectedDate = SnippetExpander.resolve(.date, date: date, locale: enUS, timeZone: utc)
        let expectedTime = SnippetExpander.resolve(.time, date: date, locale: enUS, timeZone: utc)
        let expectedDateTime = SnippetExpander.resolve(.datetime, date: date, locale: enUS, timeZone: utc)
        let expectedWeekday = SnippetExpander.resolve(.weekday, date: date, locale: enUS, timeZone: utc)

        XCTAssertTrue(expectedDate.contains("2026"), expectedDate)
        XCTAssertTrue(expectedDate.contains("Dec"), expectedDate)
        XCTAssertTrue(expectedTime.contains("2:35"), expectedTime)
        XCTAssertTrue(expectedTime.contains("PM"), expectedTime)
        XCTAssertFalse(expectedTime.contains("\u{202F}"), "narrow no-break spaces should be normalized for plain text")
        XCTAssertTrue(expectedDateTime.contains("2026"), expectedDateTime)
        XCTAssertTrue(expectedDateTime.contains("2:35"), expectedDateTime)
        XCTAssertEqual(expectedWeekday, "Thursday")

        let template = "Day: {{weekday}}\nDate: {{date}}\nTime: {{time}}\nFull: {{datetime}}"
        let expanded = SnippetExpander.expand(template, date: date, locale: enUS, timeZone: utc)
        XCTAssertEqual(expanded, "Day: Thursday\nDate: \(expectedDate)\nTime: \(expectedTime)\nFull: \(expectedDateTime)")
    }

    func testTokensAreCaseInsensitiveAndTrimInnerWhitespace() {
        let expanded = SnippetExpander.expand("Happy {{ WEEKDAY }} ({{Date}})", date: fixedDate, locale: enUS, timeZone: utc)
        let expectedDate = SnippetExpander.resolve(.date, date: fixedDate, locale: enUS, timeZone: utc)
        XCTAssertEqual(expanded, "Happy Thursday (\(expectedDate))")
    }

    func testUnknownMalformedAndNestedPlaceholdersStayVerbatim() {
        let template = "Keep {{unknown}}, {{}}, {{date, and {{broken {{weekday}} end"
        let expanded = SnippetExpander.expand(template, date: fixedDate, locale: enUS, timeZone: utc)
        XCTAssertEqual(expanded, "Keep {{unknown}}, {{}}, {{date, and {{broken Thursday end")
    }

    func testMultiLineTemplateWithoutTokensPassesThroughUnchanged() {
        let template = "Best regards,\n\nJerome Duncan\nBonus Objective"
        XCTAssertEqual(SnippetExpander.expand(template, date: fixedDate, locale: enUS, timeZone: utc), template)
    }

    func testAllTokensExposeConsistentPlaceholdersAndDisplayNames() {
        XCTAssertEqual(SnippetExpander.Token.allCases.map(\.placeholder), ["{{date}}", "{{time}}", "{{datetime}}", "{{weekday}}"])
        for token in SnippetExpander.Token.allCases {
            XCTAssertFalse(token.displayName.isEmpty)
            XCTAssertFalse(token.resolve(date: fixedDate, locale: enUS, timeZone: utc).isEmpty)
        }
    }

    // MARK: - DictionaryEntry Codable backward compatibility

    func testLegacyDictionaryJSONDecodesAsSpelling() throws {
        let legacyJSON = """
        [
          {
            "id": "11111111-1111-1111-1111-111111111111",
            "heard": "corva nib",
            "replacement": "Corvanib",
            "caseSensitive": false,
            "enabled": true
          }
        ]
        """
        let decoded = try JSONDecoder().decode([DictionaryEntry].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].kind, .spelling)
        XCTAssertFalse(decoded[0].isSnippet)
        XCTAssertEqual(decoded[0].replacement, "Corvanib")
    }

    func testLegacyIsSnippetBooleanDecodesAndKindRoundTrips() throws {
        let legacyBoolJSON = """
        [
          {
            "heard": "my sig",
            "replacement": "Best,\\nJerome",
            "isSnippet": true
          }
        ]
        """
        let decoded = try JSONDecoder().decode([DictionaryEntry].self, from: Data(legacyBoolJSON.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].kind, .snippet)
        XCTAssertTrue(decoded[0].isSnippet)
        XCTAssertEqual(decoded[0].replacement, "Best,\nJerome")

        let entries = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib", kind: .spelling),
            DictionaryEntry(heard: "my sig", replacement: "Best,\nJerome — {{date}}", kind: .snippet)
        ]
        let encoded = try JSONEncoder().encode(entries)
        let jsonText = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(jsonText.contains("\"snippet\""))
        let roundTripped = try JSONDecoder().decode([DictionaryEntry].self, from: encoded)
        XCTAssertEqual(roundTripped, entries)
    }

    // MARK: - DictionaryReplacer snippet expansion

    func testReplacerExpandsSnippetsWithTokensAndMultiLineText() {
        let entries = [
            DictionaryEntry(
                heard: "daily log, standup note",
                replacement: "# {{weekday}} ({{date}})\n- Yesterday:\n- Today:",
                kind: .snippet
            )
        ]
        let expectedDate = SnippetExpander.resolve(.date, date: fixedDate, locale: enUS, timeZone: utc)
        let result = DictionaryReplacer.apply("Start daily log please", entries: entries, date: fixedDate, locale: enUS, timeZone: utc)
        XCTAssertEqual(result, "Start # Thursday (\(expectedDate))\n- Yesterday:\n- Today: please")
    }

    func testSpellingEntriesDoNotExpandDynamicTokens() {
        let entries = [
            DictionaryEntry(heard: "date token", replacement: "{{date}}", kind: .spelling)
        ]
        let result = DictionaryReplacer.apply("Type date token literally", entries: entries, date: fixedDate, locale: enUS, timeZone: utc)
        XCTAssertEqual(result, "Type {{date}} literally")
    }

    func testSnippetReplacementsNeverCascadeIntoOtherEntriesOrSnippets() {
        let entries = [
            DictionaryEntry(heard: "my intro", replacement: "Hi, I use corvanib every {{weekday}}.", kind: .snippet),
            DictionaryEntry(heard: "corvanib", replacement: "SHOULD_NOT_CASCADE", kind: .spelling),
            DictionaryEntry(heard: "Thursday", replacement: "WRONG_DAY", kind: .snippet)
        ]
        let result = DictionaryReplacer.apply("my intro", entries: entries, date: fixedDate, locale: enUS, timeZone: utc)
        XCTAssertEqual(result, "Hi, I use corvanib every Thursday.")
    }

    func testDisabledAndCaseSensitiveSnippetsAreRespected() {
        let entries = [
            DictionaryEntry(heard: "SIG", replacement: "Best,\nJerome", caseSensitive: true, enabled: true, kind: .snippet),
            DictionaryEntry(heard: "disabled sig", replacement: "Hidden", enabled: false, kind: .snippet)
        ]
        XCTAssertEqual(DictionaryReplacer.apply("sig SIG disabled sig", entries: entries, date: fixedDate, locale: enUS, timeZone: utc), "sig Best,\nJerome disabled sig")
    }

    func testTidyPromptVocabularyExcludesSnippets() {
        let entries = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib", kind: .spelling),
            DictionaryEntry(heard: "my sig", replacement: "Best regards,\nJerome\n{{date}}", kind: .snippet)
        ]
        let terms = TidyPrompt.vocabularyTerms(from: entries)
        XCTAssertEqual(terms, ["Corvanib"])
        let system = TidyPrompt.corvanibCleanV2System(dictionary: entries)
        XCTAssertTrue(system.contains("Corvanib"))
        XCTAssertFalse(system.contains("Best regards"))
    }

    // MARK: - CSV import/export backward compatibility

    @MainActor
    func testCSVRoundTripPreservesMultiLineSnippetsAndTokens() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-snippet-csv-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = DictionaryStore(fileURL: folder.appendingPathComponent("dictionary.json"))
        store.add(DictionaryEntry(heard: "corva nib", replacement: "Corvanib", caseSensitive: false, enabled: true, kind: .spelling))
        store.add(DictionaryEntry(heard: "my sig, sign off", replacement: "Best regards,\n\"Jerome\"\n{{date}}", caseSensitive: true, enabled: true, kind: .snippet))

        let csvURL = folder.appendingPathComponent("export.csv")
        try store.exportCSV(to: csvURL)
        let exported = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertTrue(exported.hasPrefix("word,heard,match_case,enabled,kind\n"))

        let imported = DictionaryStore(fileURL: folder.appendingPathComponent("imported.json"))
        XCTAssertEqual(try imported.importCSV(from: csvURL), 2)
        XCTAssertEqual(imported.entries.count, 2)
        XCTAssertEqual(imported.entries[0].kind, .spelling)
        XCTAssertEqual(imported.entries[0].replacement, "Corvanib")
        XCTAssertEqual(imported.entries[1].kind, .snippet)
        XCTAssertEqual(imported.entries[1].heard, "my sig, sign off")
        XCTAssertEqual(imported.entries[1].replacement, "Best regards,\n\"Jerome\"\n{{date}}")
        XCTAssertTrue(imported.entries[1].caseSensitive)
    }

    @MainActor
    func testCSVImportRemainsCompatibleWithTwoAndThreeColumnCSVs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-legacy-csv-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let twoColURL = folder.appendingPathComponent("two.csv")
        try "word,heard\nCorvanib,\"corva nib, corva nip\"\n".write(to: twoColURL, atomically: true, encoding: .utf8)

        let threeColURL = folder.appendingPathComponent("three.csv")
        try "heard,replacement,match_case\nGPUI,GPUI,true\n".write(to: threeColURL, atomically: true, encoding: .utf8)

        let store = DictionaryStore(fileURL: folder.appendingPathComponent("dictionary.json"))
        XCTAssertEqual(try store.importCSV(from: twoColURL), 1)
        XCTAssertEqual(try store.importCSV(from: threeColURL), 1)
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries[0].replacement, "Corvanib")
        XCTAssertEqual(store.entries[0].kind, .spelling)
        XCTAssertTrue(store.entries[0].enabled)
        XCTAssertEqual(store.entries[1].replacement, "GPUI")
        XCTAssertTrue(store.entries[1].caseSensitive)
        XCTAssertEqual(store.entries[1].kind, .spelling)
    }

    @MainActor
    func testStoreUpsertKeepsSnippetsAndSpellingsSeparate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-upsert-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = DictionaryStore(fileURL: folder.appendingPathComponent("dictionary.json"))
        XCTAssertTrue(store.upsert(heard: "my note", replacement: "Line 1\nLine 2", kind: .snippet))
        XCTAssertTrue(store.upsert(heard: "my note", replacement: "MyNote", kind: .spelling))
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries[0].kind, .snippet)
        XCTAssertEqual(store.entries[0].replacement, "Line 1\nLine 2")
        XCTAssertEqual(store.entries[1].kind, .spelling)
        XCTAssertEqual(store.entries[1].replacement, "MyNote")
    }
}
