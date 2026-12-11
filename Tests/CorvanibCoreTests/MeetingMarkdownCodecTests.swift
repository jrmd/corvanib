import XCTest
@testable import CorvanibCore

final class MeetingMarkdownCodecTests: XCTestCase {
    func testSpeakerIDCanonicalParsingAndCodable() throws {
        XCTAssertEqual(MeetingSpeakerID.you.canonicalID, "you")
        XCTAssertEqual(MeetingSpeakerID.you.defaultDisplayName, "You")
        XCTAssertEqual(MeetingSpeakerID.you.colorIndex, 0)
        XCTAssertEqual(MeetingSpeakerID(canonicalID: "you"), .you)

        XCTAssertEqual(MeetingSpeakerID.remote(0).canonicalID, "spk_0")
        XCTAssertEqual(MeetingSpeakerID.remote(0).defaultDisplayName, "Participant 1")
        XCTAssertEqual(MeetingSpeakerID.remote(0).colorIndex, 1)
        XCTAssertEqual(MeetingSpeakerID(canonicalID: "spk_0"), .remote(0))

        XCTAssertEqual(MeetingSpeakerID.remote(3).canonicalID, "spk_3")
        XCTAssertEqual(MeetingSpeakerID.remote(3).defaultDisplayName, "Participant 4")
        XCTAssertEqual(MeetingSpeakerID.remote(3).colorIndex, 4)
        XCTAssertEqual(MeetingSpeakerID(canonicalID: "spk_3"), .remote(3))

        XCTAssertNil(MeetingSpeakerID(canonicalID: "spk_-1"))
        XCTAssertNil(MeetingSpeakerID(canonicalID: "spk_abc"))
        XCTAssertNil(MeetingSpeakerID(canonicalID: "other"))

        let encoded = try JSONEncoder().encode([MeetingSpeakerID.you, .remote(2)])
        let decoded = try JSONDecoder().decode([MeetingSpeakerID].self, from: encoded)
        XCTAssertEqual(decoded, [.you, .remote(2)])
    }

    func testFormatTimestampHandlesSubHourAndMultiHour() {
        XCTAssertEqual(MeetingDocument.formatTimestamp(-5), "00:00")
        XCTAssertEqual(MeetingDocument.formatTimestamp(0), "00:00")
        XCTAssertEqual(MeetingDocument.formatTimestamp(14.9), "00:14")
        XCTAssertEqual(MeetingDocument.formatTimestamp(2538), "42:18")
        XCTAssertEqual(MeetingDocument.formatTimestamp(3600), "1:00:00")
        XCTAssertEqual(MeetingDocument.formatTimestamp(3665), "1:01:05")
        XCTAssertEqual(MeetingDocument.formatTimestamp(36_000 + 123), "10:02:03")

        XCTAssertEqual(MeetingMarkdownCodec.parseTimestamp("42:18"), 2538)
        XCTAssertEqual(MeetingMarkdownCodec.parseTimestamp("1:01:05"), 3665)
        XCTAssertNil(MeetingMarkdownCodec.parseTimestamp("invalid"))
    }

    func testRoundTripPreservesFrontmatterTurnsAndTrailingMarkdown() throws {
        let id = UUID(uuidString: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22")!
        let date = ISO8601DateFormatter().date(from: "2026-12-11T14:30:00Z")!
        let trailing = """
        ## Summary

        - Core Audio tap works cleanly across Zoom and Chrome.

        ## Action Items

        - [ ] Ship Murder Mode beta
        """
        let doc = MeetingDocument(
            id: id,
            title: #"Sprint "Q4": Launch & Review"#,
            date: date,
            durationSeconds: 3725,
            speechModel: "Parakeet v3",
            diarizerModel: "Nemotron 3 (fast32)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Alex"),
                MeetingParticipant(id: .remote(1), name: "Participant 2"),
            ],
            turns: [
                MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 14, text: "Alright, thanks everyone for hopping on."),
                MeetingTurn(speaker: .remote(0), startSeconds: 14, endSeconds: 3665, text: "Sounds good.\nThe process tap is working reliably."),
                MeetingTurn(speaker: .remote(1), startSeconds: 3665, endSeconds: 3725, text: "Great news."),
            ],
            trailingMarkdown: trailing
        )

        let markdown = MeetingMarkdownCodec.encode(doc)
        XCTAssertTrue(markdown.contains("duration: \"1:02:05\""))
        XCTAssertTrue(markdown.contains("duration_seconds: 3725"))
        XCTAssertTrue(markdown.contains("**1:01:05 · Participant 2**"))

        let decoded = MeetingMarkdownCodec.decode(markdown)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.title, doc.title)
        XCTAssertEqual(decoded.date.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.5)
        XCTAssertEqual(decoded.durationSeconds, 3725)
        XCTAssertEqual(decoded.speechModel, "Parakeet v3")
        XCTAssertEqual(decoded.diarizerModel, "Nemotron 3 (fast32)")
        XCTAssertEqual(decoded.participants, doc.participants)
        XCTAssertEqual(decoded.turns.count, 3)
        XCTAssertEqual(decoded.turns.map(\.speaker), [.you, .remote(0), .remote(1)])
        XCTAssertEqual(decoded.turns.map(\.startSeconds), [0, 14, 3665])
        XCTAssertEqual(decoded.turns.map(\.endSeconds), [14, 3665, 3725])
        XCTAssertEqual(decoded.turns.map(\.text), doc.turns.map(\.text))
        XCTAssertEqual(decoded.trailingMarkdown, trailing)
        XCTAssertEqual(decoded.wordCount, 16)
        XCTAssertEqual(decoded.displayName(for: .remote(0)), "Alex")
        XCTAssertEqual(decoded.displayName(for: .remote(5)), "Participant 6")

        // Deterministic re-encode matches byte-for-byte.
        XCTAssertEqual(MeetingMarkdownCodec.encode(decoded), markdown)
    }

    func testRenameSpeakerPreservesTrailingSectionsAndCustomFrontmatter() {
        let raw = """
        ---
        id: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22"
        title: "Design Sync"
        date: 2026-12-11T14:30:00Z
        duration: "01:12"
        duration_seconds: 72
        speech_model: "Parakeet v3"
        diarizer: "Nemotron 3 (fast32)"
        agent_tags: [design, launch]
        participants:
          - id: you
            name: "You"
          - id: spk_0
            name: "Participant 1"
          - id: spk_1
            name: "Participant 2"
        ---

        # Design Sync

        **00:00 · You**
        Welcome!

        **00:08 · Participant 1**
        Let's review the Liquid Glass layout.

        **00:30 · Participant 2**
        Looks clean.

        ## Summary

        Participant 1 proposed shipping the Liquid Glass window first.
        """ + "\n"

        let updated = MeetingMarkdownCodec.renameSpeaker(
            in: raw,
            speakerID: .remote(0),
            oldName: "Participant 1",
            newName: "Maya"
        )

        XCTAssertTrue(updated.contains("agent_tags: [design, launch]"))
        XCTAssertTrue(updated.contains("name: \"Maya\""))
        XCTAssertTrue(updated.contains("**00:08 · Maya**"))
        XCTAssertTrue(updated.contains("**00:30 · Participant 2**"))
        // Agent-written trailing prose must remain untouched.
        XCTAssertTrue(updated.contains("## Summary\n\nParticipant 1 proposed shipping the Liquid Glass window first.\n"))

        let decoded = MeetingMarkdownCodec.decode(updated)
        XCTAssertEqual(decoded.displayName(for: .remote(0)), "Maya")
        XCTAssertEqual(decoded.turns[1].speaker, .remote(0))
        XCTAssertEqual(decoded.trailingMarkdown, "## Summary\n\nParticipant 1 proposed shipping the Liquid Glass window first.")
    }

    func testRenameTitlePreservesTrailingMarkdownAndCustomFrontmatter() {
        let raw = """
        ---
        id: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22"
        title: "Old Title"
        custom_key: keep-me
        ---

        # Old Title

        **00:00 · You**
        Hello.

        ## Action Items

        - Follow up tomorrow
        """ + "\n"

        let updated = MeetingMarkdownCodec.renameTitle(in: raw, newTitle: "Architecture Review")
        XCTAssertTrue(updated.contains("title: \"Architecture Review\""))
        XCTAssertTrue(updated.contains("custom_key: keep-me"))
        XCTAssertTrue(updated.contains("# Architecture Review"))
        XCTAssertTrue(updated.contains("## Action Items\n\n- Follow up tomorrow\n"))
    }

    func testDecodeForeignMarkdownWithoutFrontmatter() {
        let fileURL = URL(fileURLWithPath: "/tmp/external-notes.md")
        let withHeading = """
        # External Agent Notes

        Some context written by another tool.

        - Bullet one
        - Bullet two
        """
        let doc1 = MeetingMarkdownCodec.decode(withHeading, fileURL: fileURL)
        let doc2 = MeetingMarkdownCodec.decode(withHeading, fileURL: fileURL)
        XCTAssertEqual(doc1.id, doc2.id, "Foreign files should get a stable ID derived from fileURL")
        XCTAssertEqual(doc1.title, "External Agent Notes")
        XCTAssertTrue(doc1.turns.isEmpty)
        XCTAssertEqual(doc1.trailingMarkdown, "Some context written by another tool.\n\n- Bullet one\n- Bullet two")

        let plain = "Just a plain markdown note with no heading or frontmatter."
        let plainDoc = MeetingMarkdownCodec.decode(plain, fileURL: fileURL)
        XCTAssertEqual(plainDoc.title, "external-notes")
        XCTAssertTrue(plainDoc.turns.isEmpty)
        XCTAssertEqual(plainDoc.trailingMarkdown, plain)
    }

    func testSanitizedFilenameHandlesIllegalCharactersAndLength() {
        let date = ISO8601DateFormatter().date(from: "2026-12-11T14:30:00Z")!
        let utc = TimeZone(secondsFromGMT: 0)!

        XCTAssertEqual(
            MeetingMarkdownCodec.sanitizedFilename(date: date, title: "Sprint Planning", timeZone: utc),
            "2026-12-11 14-30 Sprint Planning.md"
        )
        XCTAssertEqual(
            MeetingMarkdownCodec.sanitizedFilename(date: date, title: "../Q4: Launch / Sync?\nPart 2", timeZone: utc),
            "2026-12-11 14-30 Q4 Launch Sync Part 2.md"
        )
        XCTAssertEqual(
            MeetingMarkdownCodec.sanitizedFilename(date: date, title: "   ...  ", timeZone: utc),
            "2026-12-11 14-30 Meeting.md"
        )

        let longTitle = String(repeating: "a", count: 150)
        let longName = MeetingMarkdownCodec.sanitizedFilename(date: date, title: longTitle, timeZone: utc)
        XCTAssertLessThanOrEqual(longName.count, 100)
        XCTAssertTrue(longName.hasSuffix(".md"))
    }
}
