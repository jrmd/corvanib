import XCTest
@testable import CorvanibCore

final class TextContextAdjusterTests: XCTestCase {
    // MARK: Empty and nil inputs

    func testEmptyOrNilContextLeavesDictationUnchanged() {
        XCTAssertEqual(TextContextAdjuster.adjust("Hello world.", before: nil), "Hello world.")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello world.", before: ""), "Hello world.")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello world.", context: nil), "Hello world.")
        XCTAssertEqual(TextContextAdjuster.adjust("", before: "Hello"), "")
        XCTAssertEqual(TextContextAdjuster.adjust("   ", before: "Hello"), "   ")
    }

    // MARK: Leading space insertion

    func testInsertsLeadingSpaceAfterWordCharacters() {
        XCTAssertEqual(TextContextAdjuster.adjust("World", before: "Hello"), " world")
        XCTAssertEqual(TextContextAdjuster.adjust("Items", before: "42"), " items")
        XCTAssertEqual(TextContextAdjuster.adjust("Value", before: "foo_bar"), " value")
    }

    func testInsertsLeadingSpaceAfterClosingPunctuation() {
        XCTAssertEqual(TextContextAdjuster.adjust("Next sentence.", before: "Done."), " Next sentence.")
        XCTAssertEqual(TextContextAdjuster.adjust("And more.", before: "First,"), " and more.")
        XCTAssertEqual(TextContextAdjuster.adjust("Second clause.", before: "First;"), " second clause.")
        XCTAssertEqual(TextContextAdjuster.adjust("Details here.", before: "Note:"), " Details here.")
        XCTAssertEqual(TextContextAdjuster.adjust("Really?", before: "Wow!"), " Really?")
        XCTAssertEqual(TextContextAdjuster.adjust("Yes.", before: "Ready?"), " Yes.")
        XCTAssertEqual(TextContextAdjuster.adjust("Continued.", before: "Item (one)"), " continued.")
        XCTAssertEqual(TextContextAdjuster.adjust("Continued.", before: "Item [1]"), " continued.")
        XCTAssertEqual(TextContextAdjuster.adjust("Continued.", before: "He said \"hello\""), " continued.")
        XCTAssertEqual(TextContextAdjuster.adjust("Continued.", before: "He said “hello”"), " continued.")
    }

    func testDoesNotInsertLeadingSpaceBeforeLeadingPunctuation() {
        for punctuation in [",", ".", "?", "!", ":", ";", ")", "]", "}", "…"] {
            XCTAssertEqual(
                TextContextAdjuster.adjust("\(punctuation) more", before: "Hello"),
                "\(punctuation) more",
                "Expected no leading space before \(punctuation)"
            )
        }
        XCTAssertEqual(TextContextAdjuster.adjust("'s book", before: "Alice"), "'s book")
    }

    func testAvoidsDoubleSpaces() {
        XCTAssertEqual(TextContextAdjuster.adjust("World", before: "Hello "), "world")
        XCTAssertEqual(TextContextAdjuster.adjust(" World", before: "Hello "), "world")
        XCTAssertEqual(TextContextAdjuster.adjust("  World", before: "Hello\t"), "world")
        XCTAssertEqual(TextContextAdjuster.adjust(" World", before: "Hello"), " world")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello ", before: "", after: " world"), "Hello")
        XCTAssertEqual(TextContextAdjuster.adjust("World ", before: "Hello ", after: " again"), "world")
    }

    func testHandlesNewlinesOpeningBracketsAndOpeningQuotes() {
        XCTAssertEqual(TextContextAdjuster.adjust("New paragraph.", before: "First line.\n"), "New paragraph.")
        XCTAssertEqual(TextContextAdjuster.adjust("New paragraph.", before: "First line.\r\n"), "New paragraph.")
        XCTAssertEqual(TextContextAdjuster.adjust("Indented.", before: "First line.\n  "), "Indented.")
        XCTAssertEqual(TextContextAdjuster.adjust("See below", before: "Check ("), "see below")
        XCTAssertEqual(TextContextAdjuster.adjust("Item one", before: "List ["), "item one")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello", before: "He said \""), "Hello")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello", before: "\""), "Hello")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello", before: "He said “"), "Hello")
        XCTAssertEqual(TextContextAdjuster.adjust("Hello", before: "(\""), "Hello")
        XCTAssertEqual(TextContextAdjuster.adjust("known", before: "well-"), "known")
        XCTAssertEqual(TextContextAdjuster.adjust("Subpath", before: "docs/"), "subpath")
    }

    // MARK: Mid-sentence casing

    func testLowercasesFirstCharacterWhenContinuingMidSentence() {
        XCTAssertEqual(TextContextAdjuster.adjust("Because it rained.", before: "We stayed home, "), "because it rained.")
        XCTAssertEqual(TextContextAdjuster.adjust("However we tried.", before: "It was late; "), "however we tried.")
        XCTAssertEqual(TextContextAdjuster.adjust("Wait a second.", before: "Hold on—"), "wait a second.")
        XCTAssertEqual(TextContextAdjuster.adjust("Wait a second.", before: "Hold on — "), "wait a second.")
        XCTAssertEqual(TextContextAdjuster.adjust("To the store", before: "I went "), "to the store")
        XCTAssertEqual(TextContextAdjuster.adjust("And left.", before: "He said \"hello\" "), "and left.")
        XCTAssertEqual(TextContextAdjuster.adjust("Was approved.", before: "The plan (draft) "), "was approved.")
    }

    func testPreservesCapitalizationAtSentenceBoundaries() {
        XCTAssertEqual(TextContextAdjuster.adjust("Next sentence.", before: "First sentence. "), "Next sentence.")
        XCTAssertEqual(TextContextAdjuster.adjust("Next sentence.", before: "Really! "), "Next sentence.")
        XCTAssertEqual(TextContextAdjuster.adjust("Next sentence.", before: "Are you sure? "), "Next sentence.")
        XCTAssertEqual(TextContextAdjuster.adjust("Next sentence.", before: "Wait… "), "Next sentence.")
        XCTAssertEqual(TextContextAdjuster.adjust("She left.", before: "He said \"Hello.\" "), "She left.")
        XCTAssertEqual(TextContextAdjuster.adjust("She left.", before: "We won (finally!). "), "She left.")
        XCTAssertEqual(TextContextAdjuster.adjust("Meeting tomorrow", before: "Subject: "), "Meeting tomorrow")
        XCTAssertEqual(TextContextAdjuster.adjust("First item", before: "- "), "First item")
        XCTAssertEqual(TextContextAdjuster.adjust("Second item", before: "First\n  - "), "Second item")
        XCTAssertEqual(TextContextAdjuster.adjust("See notes.", before: "Done. ("), "See notes.")
    }

    // MARK: Capitalization exceptions

    func testPreservesFirstPersonPronounAndContractions() {
        for phrase in ["I think so.", "I'm ready.", "I've seen it.", "I'll go.", "I'd love to.", "I’m ready.", "I’ve seen it.", "I’ll go.", "I’d love to.", "I, for one, agree."] {
            XCTAssertEqual(
                TextContextAdjuster.adjust(phrase, before: "Honestly, "),
                phrase,
                "Expected pronoun capitalization preserved for: \(phrase)"
            )
        }
    }

    func testPreservesAcronymsInitialismsAndCamelCase() {
        for phrase in ["API docs", "HTTP requests", "APIs work well", "JSON payload", "AI models", "U.S. market", "A.I. research", "GitHub repo", "SwiftUI views", "MacBook Pro", "OAuth token"] {
            XCTAssertEqual(
                TextContextAdjuster.adjust(phrase, before: "Check the "),
                phrase,
                "Expected acronym/identifier capitalization preserved for: \(phrase)"
            )
        }
    }

    func testPreservesProperNounAndCaseSensitiveDictionaryEntries() {
        let dictionary = [
            DictionaryEntry(heard: "corvanib", replacement: "Corvanib", caseSensitive: false, enabled: true),
            DictionaryEntry(heard: "new york", replacement: "New York", caseSensitive: false, enabled: true),
            DictionaryEntry(heard: "Acme", replacement: "Acme", caseSensitive: true, enabled: true),
            DictionaryEntry(heard: "apple", replacement: "Apple", caseSensitive: false, enabled: true),
            DictionaryEntry(heard: "disabled", replacement: "Disabled", caseSensitive: true, enabled: false),
        ]

        XCTAssertEqual(TextContextAdjuster.adjust("Corvanib works offline.", before: "Try ", dictionary: dictionary), "Corvanib works offline.")
        XCTAssertEqual(TextContextAdjuster.adjust("Corvanib's privacy", before: "I love ", dictionary: dictionary), "Corvanib's privacy")
        XCTAssertEqual(TextContextAdjuster.adjust("New York City", before: "Flying to ", dictionary: dictionary), "New York City")
        XCTAssertEqual(TextContextAdjuster.adjust("Acme Corp", before: "Sent to ", dictionary: dictionary), "Acme Corp")
        // Disabled entry does not protect capitalization.
        XCTAssertEqual(TextContextAdjuster.adjust("Disabled here", before: "The ", dictionary: dictionary), "disabled here")
        // Non-boundary match ("Applesauce" vs "Apple") does not falsely protect an unrelated word.
        XCTAssertEqual(TextContextAdjuster.adjust("Applesauce recipe", before: "Make ", dictionary: dictionary), "applesauce recipe")
    }

    func testSnippetEntriesDoNotTriggerProperNounCapitalizationProtection() {
        let dictionary = [
            DictionaryEntry(heard: "my signoff", replacement: "Best regards,\nJerome", caseSensitive: false, enabled: true, kind: .snippet),
            DictionaryEntry(heard: "today note", replacement: "Today is {{date}}", caseSensitive: false, enabled: true, kind: .snippet),
            DictionaryEntry(heard: "greeting", replacement: "Hello", caseSensitive: true, enabled: true, kind: .snippet),
        ]

        // Snippet entry with "Hello" must not prevent mid-sentence lowercasing of normal dictated "Hello".
        XCTAssertEqual(TextContextAdjuster.adjust("Hello there", before: "Well, ", dictionary: dictionary), "hello there")
        // Multi-line snippet expansion inserted at start of a new line keeps its formatting intact.
        XCTAssertEqual(TextContextAdjuster.adjust("Best regards,\nJerome", before: "Thanks.\n", dictionary: dictionary), "Best regards,\nJerome")
    }

    // MARK: Trailing `after` context

    func testInsertsTrailingSpaceWhenInsertingBeforeWord() {
        XCTAssertEqual(
            TextContextAdjuster.adjust("Beautiful", context: TextContext(before: "Hello ", after: "world")),
            "beautiful "
        )
        XCTAssertEqual(
            TextContextAdjuster.adjust("Beautiful", context: TextContext(before: "Hello", after: "world")),
            " beautiful "
        )
    }

    func testDoesNotInsertTrailingSpaceBeforeWhitespaceOrPunctuation() {
        XCTAssertEqual(
            TextContextAdjuster.adjust("Beautiful", context: TextContext(before: "Hello ", after: " world")),
            "beautiful"
        )
        XCTAssertEqual(
            TextContextAdjuster.adjust("Beautiful", context: TextContext(before: "Hello ", after: ". Next")),
            "beautiful"
        )
        XCTAssertEqual(
            TextContextAdjuster.adjust("Note", context: TextContext(before: "See (", after: ")")),
            "note"
        )
    }
}
