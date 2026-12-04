import XCTest
@testable import CorvanibCore

final class DictationHistoryTests: XCTestCase {
    func testNewestFirst() {
        var history = DictationHistory(limit: 5)
        history.record("one"); history.record("two"); history.record("three")
        XCTAssertEqual(history.entries.map(\.text), ["three", "two", "one"])
    }

    func testDropsOldestPastTheLimit() {
        var history = DictationHistory(limit: 2)
        for text in ["a", "b", "c"] { history.record(text) }
        XCTAssertEqual(history.entries.map(\.text), ["c", "b"])
    }

    func testLoweringTheLimitTrimsImmediately() {
        var history = DictationHistory(limit: 10)
        for text in ["a", "b", "c", "d"] { history.record(text) }
        history.limit = 2
        XCTAssertEqual(history.entries.map(\.text), ["d", "c"])
        history.limit = 10
        XCTAssertEqual(history.entries.count, 2, "raising the limit must not bring anything back")
    }

    func testZeroLimitRecordsNothingAndForgetsEverything() {
        var history = DictationHistory(limit: 3)
        history.record("kept")
        history.limit = 0
        XCTAssertTrue(history.entries.isEmpty)
        history.record("ignored")
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testNegativeLimitBehavesAsZero() {
        var history = DictationHistory(limit: -4)
        history.record("x")
        XCTAssertEqual(history.limit, 0)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testBlankTextIsIgnored() {
        var history = DictationHistory(limit: 3)
        history.record(""); history.record("  \n ")
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testRepeatedTextIsKeptAsSeparateEntries() {
        var history = DictationHistory(limit: 3)
        history.record("same"); history.record("same")
        XCTAssertEqual(history.entries.count, 2)
        XCTAssertNotEqual(history.entries[0].id, history.entries[1].id)
    }

    func testClear() {
        var history = DictationHistory(limit: 3)
        history.record("a")
        history.clear()
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertEqual(history.limit, 3)
    }

    func testStoresRawAlongsideText() {
        var history = DictationHistory(limit: 3)
        history.record("Hello, world.", raw: "hello world")
        XCTAssertEqual(history.entries[0].raw, "hello world")
        history.record("plain")
        XCTAssertNil(history.entries[0].raw)
    }

    func testHasDistinctRaw() {
        func entry(_ text: String, _ raw: String?) -> DictationHistoryEntry { DictationHistoryEntry(text: text, raw: raw) }
        XCTAssertTrue(entry("Hello, world.", "hello world").hasDistinctRaw)
        XCTAssertFalse(entry("same", "same").hasDistinctRaw)
        XCTAssertFalse(entry("same", "  same\n").hasDistinctRaw, "whitespace-only differences are not worth a raw copy")
        XCTAssertFalse(entry("text", nil).hasDistinctRaw)
        XCTAssertFalse(entry("text", "  \n").hasDistinctRaw)
    }
}
