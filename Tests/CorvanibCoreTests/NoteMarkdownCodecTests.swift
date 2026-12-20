import XCTest
@testable import CorvanibCore

final class NoteMarkdownCodecTests: XCTestCase {
    func testRoundTripPreservesAllStandardMarkdownAndDeterminism() throws {
        let id = UUID(uuidString: "A1B2C3D4-E5F6-4789-ABCD-0123456789AB")!
        let created = ISO8601DateFormatter().date(from: "2026-12-10T09:15:00Z")!
        let updated = ISO8601DateFormatter().date(from: "2026-12-12T11:45:00Z")!

        let body = """
        # Top Section

        Intro paragraph with **bold**, *italic*, ~~strikethrough~~, `inlineCode()`, and a [link](https://corvanib.app).

        ## Subsection

        ### Checklist

        - [ ] Record voice thoughts
        - [x] Save as plain Markdown

        - Bullet item one
        - Bullet item two
          - Nested bullet

        1. First step
        2. Second step

        > Quoted insight about local-first notes.

        ---

        ```swift
        struct Quill {
            let local = true
        }
        ```
        """

        let doc = NoteDocument(
            id: id,
            title: #"Product "Quill": Roadmap & Notes"#,
            body: body,
            createdAt: created,
            updatedAt: updated,
            isPinned: true,
            tags: ["quill", "swift-ui", "meeting notes"],
            extraFrontmatterLines: []
        )

        let encoded = NoteMarkdownCodec.encode(doc)
        XCTAssertTrue(encoded.contains("id: \"A1B2C3D4-E5F6-4789-ABCD-0123456789AB\""))
        XCTAssertTrue(encoded.contains("pinned: true"))
        XCTAssertTrue(encoded.contains("  - quill"))
        XCTAssertTrue(encoded.contains("  - swift-ui"))
        XCTAssertTrue(encoded.contains("  - \"meeting notes\""))

        let decoded = NoteMarkdownCodec.decode(encoded)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.title, doc.title)
        XCTAssertEqual(decoded.body, body)
        XCTAssertEqual(decoded.createdAt.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.5)
        XCTAssertEqual(decoded.updatedAt.timeIntervalSince1970, updated.timeIntervalSince1970, accuracy: 0.5)
        XCTAssertTrue(decoded.isPinned)
        XCTAssertEqual(decoded.tags, ["quill", "swift-ui", "meeting notes"])
        XCTAssertEqual(decoded.extraFrontmatterLines, [])

        // Deterministic re-encode matches byte-for-byte.
        XCTAssertEqual(NoteMarkdownCodec.encode(decoded), encoded)
    }

    func testRoundTripEmptyBody() {
        let created = ISO8601DateFormatter().date(from: "2026-12-12T08:00:00Z")!
        let doc = NoteDocument(title: "Blank Scratchpad", body: "", createdAt: created, updatedAt: created)

        let encoded = NoteMarkdownCodec.encode(doc)
        let decoded = NoteMarkdownCodec.decode(encoded)

        XCTAssertEqual(decoded.id, doc.id)
        XCTAssertEqual(decoded.title, "Blank Scratchpad")
        XCTAssertEqual(decoded.body, "")
        XCTAssertFalse(decoded.isPinned)
        XCTAssertEqual(NoteMarkdownCodec.encode(decoded), encoded)
    }

    func testDecodePreservesUnknownFrontmatterLinesAndFlowTags() {
        let raw = """
        ---
        id: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22"
        title: "Obsidian Import"
        date: 2026-11-20
        author: "Alice"
        aliases:
          - "Quick Import"
          - "Second Alias"
        tags: [research, "voice notes", local]
        cssclass: wide-editorial
        ---

        # Body Heading Stays Intact

        Some body text.
        """ + "\n"

        let decoded = NoteMarkdownCodec.decode(raw)
        XCTAssertEqual(decoded.title, "Obsidian Import")
        XCTAssertEqual(decoded.tags, ["research", "voice notes", "local"])
        XCTAssertEqual(decoded.body, "# Body Heading Stays Intact\n\nSome body text.")
        XCTAssertTrue(decoded.extraFrontmatterLines.contains("date: 2026-11-20"))
        XCTAssertTrue(decoded.extraFrontmatterLines.contains("author: \"Alice\""))
        XCTAssertTrue(decoded.extraFrontmatterLines.contains("aliases:"))
        XCTAssertTrue(decoded.extraFrontmatterLines.contains("  - \"Quick Import\""))
        XCTAssertTrue(decoded.extraFrontmatterLines.contains("cssclass: wide-editorial"))

        let reencoded = NoteMarkdownCodec.encode(decoded)
        XCTAssertTrue(reencoded.contains("author: \"Alice\""))
        XCTAssertTrue(reencoded.contains("aliases:\n  - \"Quick Import\"\n  - \"Second Alias\""))
        XCTAssertTrue(reencoded.contains("cssclass: wide-editorial"))
        XCTAssertTrue(reencoded.contains("# Body Heading Stays Intact\n\nSome body text.\n"))
    }

    func testDecodeForeignMarkdownWithoutFrontmatter() {
        let fileURL = URL(fileURLWithPath: "/tmp/external-scratch.md")

        let withHeading = """
        # External Heading Note

        Paragraph one.

        - [ ] Follow up
        """
        let doc1 = NoteMarkdownCodec.decode(withHeading, fileURL: fileURL)
        let doc2 = NoteMarkdownCodec.decode(withHeading, fileURL: fileURL)
        XCTAssertEqual(doc1.id, doc2.id, "Foreign files without frontmatter id must get deterministic path-based UUID")
        XCTAssertEqual(doc1.title, "External Heading Note")
        XCTAssertEqual(doc1.body, "Paragraph one.\n\n- [ ] Follow up")
        XCTAssertFalse(doc1.isPinned)

        let plain = "Just a plain markdown note with no heading."
        let plainDoc = NoteMarkdownCodec.decode(plain, fileURL: fileURL)
        XCTAssertEqual(plainDoc.title, "external-scratch")
        XCTAssertEqual(plainDoc.body, plain)
    }

    func testSurgicalRenameTitleAndSetPinnedPreserveUnknownFrontmatterAndBody() {
        let raw = """
        ---
        id: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22"
        title: "Old Draft"
        created: 2026-12-10T10:00:00Z
        updated: 2026-12-10T10:00:00Z
        custom_meta:
          owner: "Jerome"
          priority: 1
        ---

        # Keep This Heading

        Body with **markdown** and `code`.
        """ + "\n"

        let now = ISO8601DateFormatter().date(from: "2026-12-12T12:00:00Z")!
        let renamed = NoteMarkdownCodec.renameTitle(in: raw, newTitle: "Final Spec", updatedAt: now)
        XCTAssertTrue(renamed.contains("title: \"Final Spec\""))
        XCTAssertTrue(renamed.contains("updated: 2026-12-12T12:00:00Z"))
        XCTAssertTrue(renamed.contains("custom_meta:\n  owner: \"Jerome\"\n  priority: 1"))
        XCTAssertTrue(renamed.contains("# Keep This Heading\n\nBody with **markdown** and `code`.\n"))

        let pinned = NoteMarkdownCodec.setPinned(in: renamed, isPinned: true, updatedAt: now)
        XCTAssertTrue(pinned.contains("pinned: true"))
        XCTAssertTrue(pinned.contains("custom_meta:\n  owner: \"Jerome\"\n  priority: 1"))

        let unpinned = NoteMarkdownCodec.setPinned(in: pinned, isPinned: false, updatedAt: now)
        XCTAssertFalse(unpinned.contains("pinned:"))
        XCTAssertTrue(unpinned.contains("title: \"Final Spec\""))
        XCTAssertTrue(unpinned.contains("# Keep This Heading"))
    }

    func testSurgicalRenameOnForeignFileUpdatesLeadingHeadingInPlace() {
        let foreign = "# Old External Title\n\nSome content here.\n"
        let updated = NoteMarkdownCodec.renameTitle(in: foreign, newTitle: "Renamed External")
        XCTAssertEqual(updated, "# Renamed External\n\nSome content here.\n")
    }

    func testSanitizedFilenameHandlesIllegalCharactersAndLength() {
        XCTAssertEqual(NoteMarkdownCodec.sanitizedFilename(title: "Weekly Ideas"), "Weekly Ideas.md")
        XCTAssertEqual(
            NoteMarkdownCodec.sanitizedFilename(title: "../Q4: Launch / Plan?\nPart 2"),
            "Q4 Launch Plan Part 2.md"
        )
        XCTAssertEqual(NoteMarkdownCodec.sanitizedFilename(title: "   ...  "), "Untitled Note.md")

        let longTitle = String(repeating: "x", count: 140)
        let longName = NoteMarkdownCodec.sanitizedFilename(title: longTitle)
        XCTAssertLessThanOrEqual(longName.count, 83)
        XCTAssertTrue(longName.hasSuffix(".md"))
    }

    func testMakePreviewAndWordCountStripMarkdownSyntaxCleanly() {
        let body = """
        ## Morning Plan

        - [ ] Call [Alex](https://example.com) about **Quill**
        - [x] Review `NoteStore` API
        > Remember *local-first* privacy

        ---

        ```swift
        let count = 42
        ```
        """

        let preview = NoteMarkdownCodec.makePreview(from: body)
        XCTAssertFalse(preview.contains("##"))
        XCTAssertFalse(preview.contains("- [ ]"))
        XCTAssertFalse(preview.contains("https://example.com"))
        XCTAssertFalse(preview.contains("**"))
        XCTAssertFalse(preview.contains("```"))
        XCTAssertTrue(preview.contains("Morning Plan"))
        XCTAssertTrue(preview.contains("Call Alex about Quill"))
        XCTAssertTrue(preview.contains("Remember local-first privacy"))

        // Morning(1) Plan(2) Call(3) Alex(4) about(5) Quill(6) Review(7) NoteStore(8) API(9)
        // Remember(10) local-first(11) privacy(12) let(13) count(14) 42(15)
        XCTAssertEqual(NoteMarkdownCodec.wordCount(in: body), 15)
    }

    func testSurgicalSetTagsNormalizesDeduplicatesAndPreservesUnknownFrontmatterAndBody() {
        let raw = """
        ---
        id: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22"
        title: "Tagged Spec"
        created: 2026-12-10T10:00:00Z
        updated: 2026-12-10T10:00:00Z
        tags: [legacy, "old tag"]
        custom_meta:
          owner: "Jerome"
        ---

        # Body Heading

        Links to [[Other Note]] stay untouched.
        """ + "\n"

        let now = ISO8601DateFormatter().date(from: "2026-12-12T14:30:00Z")!
        let updated = NoteMarkdownCodec.setTags(
            in: raw,
            tags: ["#Work", "meeting notes", "work", "  #Swift-UI ", "", "###"],
            updatedAt: now
        )

        XCTAssertTrue(updated.contains("tags:\n  - work\n  - meeting-notes\n  - swift-ui"))
        XCTAssertFalse(updated.contains("legacy"))
        XCTAssertTrue(updated.contains("updated: 2026-12-12T14:30:00Z"))
        XCTAssertTrue(updated.contains("custom_meta:\n  owner: \"Jerome\""))
        XCTAssertTrue(updated.contains("# Body Heading\n\nLinks to [[Other Note]] stay untouched.\n"))

        let decoded = NoteMarkdownCodec.decode(updated)
        XCTAssertEqual(decoded.tags, ["work", "meeting-notes", "swift-ui"])

        // Clearing all tags removes the tags block cleanly while preserving everything else.
        let cleared = NoteMarkdownCodec.setTags(in: updated, tags: ["", "###"], updatedAt: now)
        XCTAssertFalse(cleared.contains("tags:"))
        XCTAssertTrue(cleared.contains("custom_meta:\n  owner: \"Jerome\""))
        XCTAssertTrue(cleared.contains("# Body Heading\n\nLinks to [[Other Note]] stay untouched.\n"))

        // Foreign file without frontmatter gets frontmatter with normalized tags.
        let foreign = "# External Note\n\nPlain body.\n"
        let taggedForeign = NoteMarkdownCodec.setTags(in: foreign, tags: ["#Ideas", "Product Launch"], updatedAt: now)
        let decodedForeign = NoteMarkdownCodec.decode(taggedForeign)
        XCTAssertEqual(decodedForeign.title, "External Note")
        XCTAssertEqual(decodedForeign.tags, ["ideas", "product-launch"])
        XCTAssertEqual(decodedForeign.body, "Plain body.")
    }
}
