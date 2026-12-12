import XCTest
@testable import CorvanibCore

final class NoteLinksTests: XCTestCase {
    private let baseDir = URL(fileURLWithPath: "/tmp/corvanib-links-tests", isDirectory: true)

    private func makeSummary(
        id: UUID = UUID(),
        filename: String? = nil,
        title: String,
        snippet: String = "",
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        isPinned: Bool = false,
        tags: [String] = []
    ) -> NoteSummary {
        let name = filename ?? "\(title.isEmpty ? "Untitled" : title).md"
        return NoteSummary(
            id: id,
            fileURL: baseDir.appendingPathComponent(name),
            title: title,
            snippet: snippet,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            isPinned: isPinned,
            tags: tags
        )
    }

    // MARK: - NoteTag Normalization & Aggregation

    func testNoteTagNormalizeAndNormalizeList() {
        XCTAssertEqual(NoteTag.normalize("Work"), "work")
        XCTAssertEqual(NoteTag.normalize("  #Work  "), "work")
        XCTAssertEqual(NoteTag.normalize("###Meeting   Notes\t"), "meeting-notes")
        XCTAssertEqual(NoteTag.normalize("#  Swift UI "), "swift-ui")
        XCTAssertEqual(NoteTag.normalize("project/alpha"), "project/alpha")
        XCTAssertNil(NoteTag.normalize(""))
        XCTAssertNil(NoteTag.normalize("   \n\t  "))
        XCTAssertNil(NoteTag.normalize("#"))
        XCTAssertNil(NoteTag.normalize("###   "))

        let list = NoteTag.normalizeList([
            "#Work",
            "meeting notes",
            "work",
            "  #Meeting   Notes ",
            "",
            "###",
            "Swift-UI",
            "swift-ui",
        ])
        XCTAssertEqual(list, ["work", "meeting-notes", "swift-ui"])
    }

    func testAllTagCountsSortsByCountDescendingThenAlphabetically() {
        let notes = [
            makeSummary(title: "One", tags: ["work", "Work", "zeta"]),
            makeSummary(title: "Two", tags: ["#work", "alpha", "beta"]),
            makeSummary(title: "Three", tags: ["beta", "alpha"]),
            makeSummary(title: "Four", tags: ["", "   ", "gamma"]),
        ]

        let counts = NoteSummary.allTagCounts(from: notes)
        XCTAssertEqual(counts, [
            NoteTagCount(tag: "alpha", count: 2),
            NoteTagCount(tag: "beta", count: 2),
            NoteTagCount(tag: "work", count: 2),
            NoteTagCount(tag: "gamma", count: 1),
            NoteTagCount(tag: "zeta", count: 1),
        ])
        XCTAssertEqual(counts.map(\.id), ["alpha", "beta", "work", "gamma", "zeta"])
    }

    func testFilterSupportsSelectedTagAndHashPrefixedTagQuery() {
        let n1 = makeSummary(title: "Sprint Plan", snippet: "Q4 goals", tags: ["work", "meeting-notes"])
        let n2 = makeSummary(title: "Espresso Log", snippet: "Dial in", tags: ["coffee", "Work"])
        let n3 = makeSummary(title: "Reading List", snippet: "Books", tags: ["personal"])
        let all = [n1, n2, n3]

        // Selected tag only (case-insensitive, with or without leading #).
        XCTAssertEqual(NoteSummary.filter(all, query: "", selectedTag: "work").map(\.id), [n1.id, n2.id])
        XCTAssertEqual(NoteSummary.filter(all, query: "", selectedTag: "#WORK").map(\.id), [n1.id, n2.id])
        XCTAssertEqual(NoteSummary.filter(all, query: "", selectedTag: "meeting notes").map(\.id), [n1.id])

        // Selected tag combined with text query.
        XCTAssertEqual(NoteSummary.filter(all, query: "espresso", selectedTag: "work").map(\.id), [n2.id])
        XCTAssertEqual(
            NoteSummary.filter(all, query: "hidden-body-term", selectedTag: "work", fullTextByID: [n1.id: "contains hidden-body-term"]).map(\.id),
            [n1.id]
        )

        // Query matching tags with or without leading `#`.
        XCTAssertEqual(NoteSummary.filter(all, query: "#coffee").map(\.id), [n2.id])
        XCTAssertEqual(NoteSummary.filter(all, query: "coffee").map(\.id), [n2.id])
        XCTAssertEqual(NoteSummary.filter(all, query: "#meeting notes").map(\.id), [n1.id])

        // Backwards-compatible call without selectedTag parameter.
        XCTAssertEqual(NoteSummary.filter(all, query: "Reading", fullTextByID: [:]).map(\.id), [n3.id])
    }

    // MARK: - NoteLinkParser

    func testExtractLinksBasicAliasTrimmingAndExactUTF16Ranges() {
        let body = "🚀 See [[Project Alpha]] and [[  Project Beta  |  Beta Alias  ]] plus [[Gamma|]].\r\nNext line [[Delta]][[Epsilon]]."
        let links = NoteLinkParser.extractLinks(in: body)

        XCTAssertEqual(links.count, 5)

        XCTAssertEqual(links[0].rawMatch, "[[Project Alpha]]")
        XCTAssertEqual(links[0].target, "Project Alpha")
        XCTAssertEqual(links[0].displayText, "Project Alpha")

        XCTAssertEqual(links[1].rawMatch, "[[  Project Beta  |  Beta Alias  ]]")
        XCTAssertEqual(links[1].target, "Project Beta")
        XCTAssertEqual(links[1].displayText, "Beta Alias")

        XCTAssertEqual(links[2].rawMatch, "[[Gamma|]]")
        XCTAssertEqual(links[2].target, "Gamma")
        XCTAssertEqual(links[2].displayText, "Gamma")

        XCTAssertEqual(links[3].target, "Delta")
        XCTAssertEqual(links[4].target, "Epsilon")

        // Verify every utf16Range maps back verbatim on NSString (AppKit NSTextView contract).
        let nsBody = body as NSString
        for link in links {
            XCTAssertEqual(nsBody.substring(with: link.utf16Range), link.rawMatch)
        }
    }

    func testExtractLinksRejectsInvalidEmptyMultilineAndHandlesEdgeBrackets() {
        let body = """
        Empty: [[]] and [[   ]] and [[|Alias]] and [[   |Only Alias]]
        Multiline: [[First Line
        Second Line]]
        Single brackets: [Not A Link] and [[Half Closed]
        Triple brackets: [[[Valid Nested]]]
        Unclosed before valid: [[unclosed then [[Recovered Link]]
        Broken middle bracket: [[foo]bar]] and [[After Broken]]
        """

        let links = NoteLinkParser.extractLinks(in: body)
        XCTAssertEqual(links.map(\.target), ["Valid Nested", "Recovered Link", "After Broken"])

        let nsBody = body as NSString
        for link in links {
            XCTAssertEqual(nsBody.substring(with: link.utf16Range), link.rawMatch)
        }
    }

    func testExtractLinksSkipsFencedCodeBlocksAndInlineCodeSpans() {
        let body = """
        Before [[Real One]].

        ```swift
        // [[Inside Backtick Fence]]
        let ref = "[[Still Inside]]"
        ```

        Between fences: `[[Inline Single]]` and ``use `ticks` with [[Inline Double]]`` and [[Real Two]].

        ~~~markdown
        [[Inside Tilde Fence]]
        ~~~

        ````markdown
        ```
        [[Inside Four-Backtick Fence]]
        ```
        ````

        Single-line triple backtick inline code: ```[[Inline Triple]]``` then [[Real Three]].
        Stray backtick ` followed by [[Real Four]].
        Unclosed [[ before inline `[[Inside After Unclosed]]` and [[Real Five]].
        """

        let links = NoteLinkParser.extractLinks(in: body)
        XCTAssertEqual(
            links.map(\.target),
            ["Real One", "Real Two", "Real Three", "Real Four", "Real Five"]
        )

        let nsBody = body as NSString
        for link in links {
            XCTAssertEqual(nsBody.substring(with: link.utf16Range), link.rawMatch)
        }
    }

    // MARK: - NoteLinkIndex

    func testResolveMatchesTitleCaseInsensitivelyAndFallsBackToFilenameStem() {
        let alpha = makeSummary(filename: "alpha-spec.md", title: "Project Alpha")
        let untitled = makeSummary(filename: "scratch-pad.md", title: "")
        let stemCollision = makeSummary(filename: "Project Alpha.md", title: "Completely Different")
        let notes = [stemCollision, alpha, untitled]

        // Exact & case-insensitive title match beats filename stem match on another note.
        XCTAssertEqual(NoteLinkIndex.resolve(target: "Project Alpha", in: notes)?.id, alpha.id)
        XCTAssertEqual(NoteLinkIndex.resolve(target: "  project alpha  ", in: notes)?.id, alpha.id)

        // Filename stem fallback works when title doesn't match.
        XCTAssertEqual(NoteLinkIndex.resolve(target: "alpha-spec", in: notes)?.id, alpha.id)
        XCTAssertEqual(NoteLinkIndex.resolve(target: "SCRATCH-PAD", in: notes)?.id, untitled.id)

        // Blank or unknown target returns nil.
        XCTAssertNil(NoteLinkIndex.resolve(target: "   ", in: notes))
        XCTAssertNil(NoteLinkIndex.resolve(target: "Does Not Exist", in: notes))
    }

    func testBacklinksExcludesSelfDedupesPerNoteSortsByUpdatedAtAndGeneratesCleanSnippet() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        let target = makeSummary(filename: "alpha-notes.md", title: "Project Alpha", updatedAt: t3)
        let olderReferrer = makeSummary(title: "Old Meeting", updatedAt: t1, isPinned: true)
        let newerReferrer = makeSummary(title: "Recent Sync", updatedAt: t2, isPinned: false)
        let codeOnlyNote = makeSummary(title: "Code Sample", updatedAt: t3)
        let unrelated = makeSummary(title: "Grocery List", updatedAt: t3)

        let all = [target, olderReferrer, newerReferrer, codeOnlyNote, unrelated]

        let longPrefix = String(repeating: "context word ", count: 20)
        let longSuffix = String(repeating: "trailing detail ", count: 20)
        let fullText: [UUID: String] = [
            target.id: "Self reference to [[Project Alpha]] should never appear as backlink.",
            olderReferrer.id: """
            ## Follow-up
            - Review [[alpha-notes|Alpha Spec]] before launch.
            - Also mention [[Project Alpha]] a second time.
            """,
            newerReferrer.id: "\(longPrefix)[[project alpha]] \(longSuffix)",
            codeOnlyNote.id: "```md\n[[Project Alpha]]\n```\nAnd inline `[[Project Alpha]]`.",
            unrelated.id: "Buy milk and coffee.",
        ]

        let backlinks = NoteLinkIndex.backlinks(for: target, in: all, fullTextByID: fullText)
        XCTAssertEqual(backlinks.count, 2)
        // Sorted strictly by source.updatedAt descending (newerReferrer before olderReferrer even though olderReferrer is pinned).
        XCTAssertEqual(backlinks.map(\.source.id), [newerReferrer.id, olderReferrer.id])

        // Long-line snippet is single-line, bounded, and preserves the reference text.
        let recentSnippet = backlinks[0].contextSnippet
        XCTAssertFalse(recentSnippet.contains("\n"))
        XCTAssertTrue(recentSnippet.contains("project alpha"))
        XCTAssertTrue(recentSnippet.hasPrefix("…"))
        XCTAssertTrue(recentSnippet.hasSuffix("…"))

        // Older referrer snippet uses the first match (aliased) and strips leading bullet syntax.
        let olderSnippet = backlinks[1].contextSnippet
        XCTAssertEqual(olderSnippet, "Review Alpha Spec before launch.")
    }

    func testOutgoingTargetsPairsResolvedAndUnresolvedLinksInOrder() {
        let alpha = makeSummary(title: "Project Alpha")
        let beta = makeSummary(title: "Beta Launch")
        let body = "Start with [[Project Alpha|Alpha]], check [[Missing Note]], then [[beta launch]]."

        let outgoing = NoteLinkIndex.outgoingTargets(in: body, notes: [alpha, beta])
        XCTAssertEqual(outgoing.count, 3)
        XCTAssertEqual(outgoing[0].link.displayText, "Alpha")
        XCTAssertEqual(outgoing[0].resolved?.id, alpha.id)
        XCTAssertEqual(outgoing[1].link.target, "Missing Note")
        XCTAssertNil(outgoing[1].resolved)
        XCTAssertEqual(outgoing[2].link.target, "beta launch")
        XCTAssertEqual(outgoing[2].resolved?.id, beta.id)
    }

    func testSuggestionsRanksPrefixBeforeSubstringExcludesCurrentAndRespectsLimit() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)
        let t4 = Date(timeIntervalSince1970: 1_700_000_400)

        let current = makeSummary(title: "Alpha Current", updatedAt: t4)
        let prefixOld = makeSummary(title: "Alpha Plan", updatedAt: t1)
        let prefixNew = makeSummary(title: "Alpine Guide", updatedAt: t3)
        let substring = makeSummary(title: "Project Alpha", updatedAt: t4)
        let stemOnly = makeSummary(filename: "alp-archive.md", title: "Misc Notes", updatedAt: t2)
        let unrelated = makeSummary(title: "Beta Notes", updatedAt: t4)

        let notes = [current, prefixOld, prefixNew, substring, stemOnly, unrelated]

        // Prefix matches (newest first), then substring matches, then filename stem matches; current excluded.
        let ranked = NoteLinkIndex.suggestions(matching: "alp", excluding: current.id, in: notes, limit: 8)
        XCTAssertEqual(ranked.map(\.id), [prefixNew.id, prefixOld.id, substring.id, stemOnly.id])

        // Limit caps output.
        let limited = NoteLinkIndex.suggestions(matching: "alp", excluding: current.id, in: notes, limit: 2)
        XCTAssertEqual(limited.map(\.id), [prefixNew.id, prefixOld.id])

        // Empty query returns most recently updated notes excluding current.
        let emptyQuery = NoteLinkIndex.suggestions(matching: "", excluding: current.id, in: notes, limit: 3)
        XCTAssertEqual(emptyQuery.count, 3)
        XCTAssertFalse(emptyQuery.contains(where: { $0.id == current.id }))
        XCTAssertEqual(emptyQuery.first?.updatedAt, t4)
    }
}
