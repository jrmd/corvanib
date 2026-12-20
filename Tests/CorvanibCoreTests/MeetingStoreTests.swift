import XCTest
@testable import CorvanibCore

final class MeetingStoreTests: XCTestCase {
    private var root: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-meetings-\(UUID().uuidString)")
        defaultsSuiteName = "com.corvanib.tests.meetings.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: root)
    }

    func testCustomFolderPersistsInUserDefaults() {
        let fallback = root.appendingPathComponent("default", isDirectory: true)
        let custom = root.appendingPathComponent("obsidian-vault", isDirectory: true)
        let store = MeetingStore(defaultDirectory: fallback, userDefaults: defaults)

        XCTAssertEqual(store.directory.standardizedFileURL, fallback.standardizedFileURL)
        XCTAssertFalse(store.isUsingCustomDirectory)

        store.setDirectory(custom)
        XCTAssertEqual(defaults.string(forKey: MeetingStore.folderDefaultsKey), custom.standardizedFileURL.path)
        XCTAssertEqual(store.directory.standardizedFileURL, custom.standardizedFileURL)
        XCTAssertTrue(store.isUsingCustomDirectory)

        store.setDirectory(nil)
        XCTAssertNil(defaults.string(forKey: MeetingStore.folderDefaultsKey))
        XCTAssertEqual(store.directory.standardizedFileURL, fallback.standardizedFileURL)
        XCTAssertFalse(store.isUsingCustomDirectory)
    }

    func testListMeetingsEmptyWhenFolderMissingAndSortedNewestFirst() throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        XCTAssertEqual(try store.listMeetings(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        let olderDate = ISO8601DateFormatter().date(from: "2026-12-10T10:00:00Z")!
        let newerDate = ISO8601DateFormatter().date(from: "2026-12-11T15:00:00Z")!

        let older = try store.save(MeetingDocument(
            title: "Older Sync",
            date: olderDate,
            durationSeconds: 120,
            participants: [MeetingParticipant(id: .you, name: "You")],
            turns: [MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 10, text: "First meeting notes.")]
        ))
        let newer = try store.save(MeetingDocument(
            title: "Newer Sync",
            date: newerDate,
            durationSeconds: 300,
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Sam"),
            ],
            turns: [MeetingTurn(speaker: .remote(0), startSeconds: 5, endSeconds: 20, text: "Second meeting summary.")]
        ))

        // Non-markdown and hidden files are ignored.
        try Data("ignore".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try Data("# hidden".utf8).write(to: root.appendingPathComponent(".hidden.md"))

        let list = try store.listMeetings()
        XCTAssertEqual(list.map(\.id), [newer.id, older.id])
        XCTAssertEqual(list[0].participantCount, 2)
        XCTAssertEqual(list[0].participantNames, ["You", "Sam"])
        XCTAssertEqual(list[0].previewText, "Second meeting summary.")
    }

    func testCollisionSafeFilenames() throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        let date = ISO8601DateFormatter().date(from: "2026-12-11T14:30:00Z")!

        let first = try store.save(MeetingDocument(title: "Standup", date: date))
        let second = try store.save(MeetingDocument(title: "Standup", date: date))
        let third = try store.save(MeetingDocument(title: "Standup", date: date))

        let names = [first.fileURL, second.fileURL, third.fileURL].compactMap { $0?.lastPathComponent }
        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(Set(names).count, 3)
        XCTAssertTrue(names[1].hasSuffix("-2.md"))
        XCTAssertTrue(names[2].hasSuffix("-3.md"))
    }

    func testRenameTitleMovesFileAndPreservesTrailingMarkdown() throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        let date = ISO8601DateFormatter().date(from: "2026-12-11T14:30:00Z")!

        let saved = try store.save(MeetingDocument(
            title: "Draft Meeting",
            date: date,
            durationSeconds: 90,
            participants: [MeetingParticipant(id: .you, name: "You")],
            turns: [MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 10, text: "Checking audio.")],
            trailingMarkdown: "## Summary\n\nAgent summary stays intact."
        ))
        let originalURL = try XCTUnwrap(saved.fileURL)

        let renamed = try store.renameTitle(at: originalURL, to: "Q4 Planning")
        let newURL = try XCTUnwrap(renamed.fileURL)

        XCTAssertNotEqual(newURL.lastPathComponent, originalURL.lastPathComponent)
        XCTAssertTrue(newURL.lastPathComponent.contains("Q4 Planning.md"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path))
        XCTAssertEqual(renamed.title, "Q4 Planning")
        XCTAssertEqual(renamed.trailingMarkdown, "## Summary\n\nAgent summary stays intact.")
    }

    func testRenameSpeakerUpdatesFileAtomicallyAndPreservesTrailingSections() throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        let saved = try store.save(MeetingDocument(
            title: "Weekly",
            durationSeconds: 45,
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Participant 1"),
            ],
            turns: [
                MeetingTurn(speaker: .remote(0), startSeconds: 0, endSeconds: 15, text: "Ship it.")
            ],
            trailingMarkdown: "## Action Items\n\n- [ ] Follow up with Participant 1"
        ))
        let url = try XCTUnwrap(saved.fileURL)

        let updated = try store.renameSpeaker(at: url, speakerID: .remote(0), to: "Jordan")
        XCTAssertEqual(updated.displayName(for: .remote(0)), "Jordan")
        XCTAssertEqual(updated.trailingMarkdown, "## Action Items\n\n- [ ] Follow up with Participant 1")

        let reloaded = try store.load(at: url)
        XCTAssertEqual(reloaded.displayName(for: .remote(0)), "Jordan")
        XCTAssertEqual(reloaded.turns.first?.speaker, .remote(0))
    }

    func testMoveToTrashRemovesFileFromMeetingsFolder() throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        let saved = try store.save(MeetingDocument(title: "Disposable Sync"))
        let url = try XCTUnwrap(saved.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let trashed = try store.moveToTrash(at: url)
        defer {
            if let trashed { try? FileManager.default.removeItem(at: trashed) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        if let trashed {
            XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))
        }
    }

    func testFolderWatcherDetectsNewFileAndInPlaceExternalEdit() async throws {
        let store = MeetingStore(defaultDirectory: root, userDefaults: defaults)
        try store.ensureDirectoryExists()

        let stream = store.watchDirectory(debounce: 0.05)
        let firstChange = expectation(description: "Detects newly created markdown file")
        let secondChange = expectation(description: "Detects in-place append by external agent")
        var received = 0

        let watchTask = Task {
            for await _ in stream {
                received += 1
                if received == 1 {
                    firstChange.fulfill()
                } else if received == 2 {
                    secondChange.fulfill()
                    break
                }
            }
        }
        defer { watchTask.cancel() }

        // Give the watcher queue a brief moment to register the directory vnode before mutating.
        try await Task.sleep(nanoseconds: 80_000_000)

        let fileURL = root.appendingPathComponent("2026-12-11 14-30 External.md")
        try Data("# External\n\n**00:00 · You**\nHello.\n".utf8).write(to: fileURL, options: .atomic)
        await fulfillment(of: [firstChange], timeout: 3.0)

        // Now simulate an external agent appending directly to the existing file in-place.
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n## Summary\n\nAdded in place.\n".utf8))
        try handle.close()
        await fulfillment(of: [secondChange], timeout: 3.0)
    }
}
