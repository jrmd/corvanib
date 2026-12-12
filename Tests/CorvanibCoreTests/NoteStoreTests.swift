import XCTest
@testable import CorvanibCore

final class NoteStoreTests: XCTestCase {
    private var root: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-notes-\(UUID().uuidString)")
        defaultsSuiteName = "com.corvanib.tests.notes.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: root)
    }

    func testAppStorageDefaultNotesDirectoryUsesReleaseAndDevNames() {
        let storage = AppStorage(baseDirectory: root)
        XCTAssertEqual(storage.defaultNotesDirectory(isDev: false).lastPathComponent, "Corvanib Notes")
        XCTAssertEqual(storage.defaultNotesDirectory(isDev: true).lastPathComponent, "Corvanib Notes (dev)")
    }

    func testCustomFolderPersistsInUserDefaults() {
        let fallback = root.appendingPathComponent("default", isDirectory: true)
        let custom = root.appendingPathComponent("obsidian-notes", isDirectory: true)
        let store = NoteStore(defaultDirectory: fallback, userDefaults: defaults)

        XCTAssertEqual(store.directory.standardizedFileURL, fallback.standardizedFileURL)
        XCTAssertFalse(store.isUsingCustomDirectory)

        store.setDirectory(custom)
        XCTAssertEqual(defaults.string(forKey: NoteStore.folderDefaultsKey), custom.standardizedFileURL.path)
        XCTAssertEqual(store.directory.standardizedFileURL, custom.standardizedFileURL)
        XCTAssertTrue(store.isUsingCustomDirectory)

        store.setDirectory(nil)
        XCTAssertNil(defaults.string(forKey: NoteStore.folderDefaultsKey))
        XCTAssertEqual(store.directory.standardizedFileURL, fallback.standardizedFileURL)
        XCTAssertFalse(store.isUsingCustomDirectory)
    }

    func testListNotesEmptyWhenFolderMissingAndSortedPinnedThenNewest() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        XCTAssertEqual(try store.listNotes(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        let t1 = ISO8601DateFormatter().date(from: "2026-12-10T10:00:00Z")!
        let t2 = ISO8601DateFormatter().date(from: "2026-12-11T15:00:00Z")!
        let t3 = ISO8601DateFormatter().date(from: "2026-12-12T09:00:00Z")!

        let pinnedOlder = try store.createNote(title: "Pinned Note", body: "Always on top", isPinned: true, now: t1)
        let unpinnedOlder = try store.createNote(title: "Older Note", body: "Earlier thought", isPinned: false, now: t2)
        let unpinnedNewer = try store.createNote(title: "Newer Note", body: "Latest thought", isPinned: false, now: t3)

        // Non-markdown and hidden files are ignored.
        try Data("ignore".utf8).write(to: root.appendingPathComponent("scratch.txt"))
        try Data("# hidden".utf8).write(to: root.appendingPathComponent(".hidden.md"))

        let list = try store.listNotes()
        XCTAssertEqual(list.map(\.id), [pinnedOlder.id, unpinnedNewer.id, unpinnedOlder.id])
        XCTAssertEqual(list[0].snippet, "Always on top")
        XCTAssertTrue(list[0].isPinned)
    }

    func testCollisionSafeFilenamesAndDuplicate() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        let first = try store.createNote(title: "Ideas", body: "First")
        let second = try store.createNote(title: "Ideas", body: "Second")
        let third = try store.createNote(title: "Ideas", body: "Third")

        let names = [first.fileURL, second.fileURL, third.fileURL].compactMap { $0?.lastPathComponent }
        XCTAssertEqual(names, ["Ideas.md", "Ideas-2.md", "Ideas-3.md"])

        let copy = try store.duplicate(at: try XCTUnwrap(first.fileURL))
        XCTAssertNotEqual(copy.id, first.id)
        XCTAssertEqual(copy.title, "Ideas Copy")
        XCTAssertEqual(copy.body, "First")
        XCTAssertEqual(copy.fileURL?.lastPathComponent, "Ideas Copy.md")
    }

    func testRenameTitleAndSetPinnedPreserveUnknownFrontmatterAndBody() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        let original = try store.save(NoteDocument(
            title: "Draft Note",
            body: "## Plan\n\n- [ ] Ship Quill",
            extraFrontmatterLines: ["source: \"voice\"", "rating: 5"]
        ))
        let originalURL = try XCTUnwrap(original.fileURL)

        let renamed = try store.renameTitle(at: originalURL, to: "Quill Launch Plan")
        let newURL = try XCTUnwrap(renamed.fileURL)
        XCTAssertEqual(newURL.lastPathComponent, "Quill Launch Plan.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path))
        XCTAssertEqual(renamed.body, "## Plan\n\n- [ ] Ship Quill")
        XCTAssertEqual(renamed.extraFrontmatterLines, ["source: \"voice\"", "rating: 5"])

        let pinned = try store.setPinned(at: newURL, isPinned: true)
        XCTAssertTrue(pinned.isPinned)
        XCTAssertEqual(pinned.extraFrontmatterLines, ["source: \"voice\"", "rating: 5"])

        let reloaded = try store.load(at: newURL)
        XCTAssertTrue(reloaded.isPinned)
        XCTAssertEqual(reloaded.title, "Quill Launch Plan")
        XCTAssertEqual(reloaded.body, "## Plan\n\n- [ ] Ship Quill")
    }

    func testSearchNotesMatchesTitleBodyTagsAndDiacritics() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        let noteA = try store.createNote(
            title: "Café Recipes",
            body: "Detailed espresso extraction notes with a very long opening paragraph so the secret keyword appears well beyond the preview snippet. " + String(repeating: "word ", count: 50) + "CorvanibMagicToken",
            tags: ["coffee", "barista"]
        )
        let noteB = try store.createNote(
            title: "Swift Architecture",
            body: "Use actors for thread safety.",
            tags: ["engineering"]
        )

        XCTAssertEqual(try store.searchNotes(query: "cafe").map(\.id), [noteA.id])
        XCTAssertEqual(try store.searchNotes(query: "corvanibmagictoken").map(\.id), [noteA.id])
        XCTAssertEqual(try store.searchNotes(query: "barista").map(\.id), [noteA.id])
        XCTAssertEqual(try store.searchNotes(query: "actors").map(\.id), [noteB.id])
        XCTAssertEqual(try store.searchNotes(query: "").count, 2)
    }

    func testGroupBucketsPinnedTodayYesterdayThisWeekEarlier() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = ISO8601DateFormatter().date(from: "2026-12-12T15:00:00Z")!

        func makeSummary(_ name: String, offsetDays: Int, pinned: Bool = false) -> NoteSummary {
            let date = calendar.date(byAdding: .day, value: offsetDays, to: now)!
            return NoteSummary(
                id: UUID(),
                fileURL: root.appendingPathComponent("\(name).md"),
                title: name,
                snippet: "",
                createdAt: date,
                updatedAt: date,
                isPinned: pinned
            )
        }

        let pinnedOld = makeSummary("Pinned Old", offsetDays: -30, pinned: true)
        let today = makeSummary("Today", offsetDays: 0)
        let yesterday = makeSummary("Yesterday", offsetDays: -1)
        let thisWeek = makeSummary("This Week", offsetDays: -4)
        let earlier = makeSummary("Earlier", offsetDays: -20)

        let sections = NoteSummary.group([earlier, today, pinnedOld, thisWeek, yesterday], now: now, calendar: calendar)
        XCTAssertEqual(sections.map(\.group), [.pinned, .today, .yesterday, .thisWeek, .earlier])
        XCTAssertEqual(sections[0].notes.map(\.title), ["Pinned Old"])
        XCTAssertEqual(sections[1].notes.map(\.title), ["Today"])
        XCTAssertEqual(sections[2].notes.map(\.title), ["Yesterday"])
        XCTAssertEqual(sections[3].notes.map(\.title), ["This Week"])
        XCTAssertEqual(sections[4].notes.map(\.title), ["Earlier"])
    }

    func testMoveToTrashRemovesFileFromNotesFolder() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        let saved = try store.createNote(title: "Temporary Note", body: "Discard me")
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

    func testFolderWatcherDetectsNewNoteAndExternalEdit() async throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        try store.ensureDirectoryExists()

        let stream = store.watchDirectory(debounce: 0.05)
        let firstChange = expectation(description: "Detects newly created note")
        let secondChange = expectation(description: "Detects in-place external edit")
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

        try await Task.sleep(nanoseconds: 80_000_000)

        let fileURL = root.appendingPathComponent("External Note.md")
        try Data("# External Note\n\nInitial line.\n".utf8).write(to: fileURL, options: .atomic)
        await fulfillment(of: [firstChange], timeout: 3.0)

        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n- Appended bullet\n".utf8))
        try handle.close()
        await fulfillment(of: [secondChange], timeout: 3.0)
    }

    func testSetTagsNormalizesPersistsAndSupportsSelectedTagSearch() throws {
        let store = NoteStore(defaultDirectory: root, userDefaults: defaults)
        let saved = try store.save(NoteDocument(
            title: "Architecture",
            body: "References [[Roadmap]] and details.",
            extraFrontmatterLines: ["author: \"Jerome\""]
        ))
        let url = try XCTUnwrap(saved.fileURL)
        let other = try store.createNote(title: "Roadmap", body: "Milestones", tags: ["planning"])

        let updatedAt = ISO8601DateFormatter().date(from: "2026-12-12T16:00:00Z")!
        let tagged = try store.setTags(
            at: url,
            tags: ["#Engineering", "System Design", "engineering", "   "],
            now: updatedAt
        )
        XCTAssertEqual(tagged.tags, ["engineering", "system-design"])
        XCTAssertEqual(tagged.extraFrontmatterLines, ["author: \"Jerome\""])
        XCTAssertEqual(tagged.body, "References [[Roadmap]] and details.")

        let reloaded = try store.load(at: url)
        XCTAssertEqual(reloaded.tags, ["engineering", "system-design"])

        XCTAssertEqual(try store.searchNotes(query: "", selectedTag: "engineering").map(\.id), [saved.id])
        XCTAssertEqual(try store.searchNotes(query: "#system-design").map(\.id), [saved.id])
        XCTAssertEqual(try store.searchNotes(query: "milestones", selectedTag: "planning").map(\.id), [other.id])
        XCTAssertEqual(try store.searchNotes(query: "milestones", selectedTag: "engineering"), [])

        let cleared = try store.setTags(at: url, tags: [], now: updatedAt)
        XCTAssertEqual(cleared.tags, [])
        XCTAssertEqual(cleared.extraFrontmatterLines, ["author: \"Jerome\""])
    }
}
