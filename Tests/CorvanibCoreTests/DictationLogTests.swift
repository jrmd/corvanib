import XCTest
@testable import CorvanibCore

final class DictationLogTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    private func makeLogURL(createParent: Bool = false) -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-log-\(UUID())")
        folders.append(root)
        let dir = root.appendingPathComponent("nested/dir", isDirectory: true)
        if createParent {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("dictation-log.jsonl")
    }

    // MARK: Lazy creation & JSONL format

    func testStoreDoesNotCreateFileUntilFirstAppend() throws {
        let url = makeLogURL(createParent: false)
        let store = DictationLogStore(fileURL: url)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.readEntries().isEmpty)
        let initialStats = store.stats()
        XCTAssertEqual(initialStats.entryCount, 0)
        XCTAssertEqual(initialStats.byteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        try store.prune(retention: .sevenDays)
        try store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let stamp = Date(timeIntervalSince1970: 1_740_000_000.123)
        let entry = DictationLogEntry(
            timestamp: stamp,
            raw: "hello\nworld",
            afterDictionary: "Hello\nWorld",
            final: "Hello, World.",
            language: "en",
            speechModel: "parakeet-v3",
            cleanupModel: "corvanibCleanV2",
            wasCleaned: true
        )
        try store.append(entry)

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.hasSuffix("\n"))
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 2, "one JSON line plus trailing newline")
        XCTAssertTrue(lines[1].isEmpty)

        // Verify ISO-8601 with fractional seconds in raw JSON.
        let jsonObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        let tsString = try XCTUnwrap(jsonObject["timestamp"] as? String)
        XCTAssertTrue(tsString.contains(".123Z"), "expected fractional seconds ISO-8601 timestamp, got \(tsString)")

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let decoded = store.readEntries()
        XCTAssertEqual(decoded, [entry])
    }

    func testAppendMultipleEntriesAndDefaults() throws {
        let url = makeLogURL()
        let store = DictationLogStore(fileURL: url)
        let t1 = Date(timeIntervalSince1970: 1_740_000_001.250)
        let t2 = Date(timeIntervalSince1970: 1_740_000_002.500)

        let first = DictationLogEntry(timestamp: t1, raw: "corva nib", final: "Corvanib")
        let second = DictationLogEntry(
            timestamp: t2,
            raw: "um test",
            afterDictionary: nil,
            final: "Test.",
            language: "en",
            speechModel: "whisper",
            cleanupModel: "corvanibClean1_7B",
            wasCleaned: true
        )

        try store.append(first)
        try store.append(second)

        XCTAssertEqual(store.readEntries(), [first, second])
        let stats = store.stats()
        XCTAssertEqual(stats.entryCount, 2)
        XCTAssertGreaterThan(stats.byteCount, 0)
    }

    // MARK: Corrupt-line resilience

    func testReadEntriesSkipsBlankAndCorruptLines() throws {
        let url = makeLogURL(createParent: true)
        let store = DictationLogStore(fileURL: url)
        let t1 = Date(timeIntervalSince1970: 1_740_000_010.000)
        let t2 = Date(timeIntervalSince1970: 1_740_000_020.500)

        let first = DictationLogEntry(timestamp: t1, raw: "first", final: "First.")
        let second = DictationLogEntry(timestamp: t2, raw: "second", final: "Second.")
        try store.append(first)

        // Inject blank lines, malformed JSON, and a whole-second ISO-8601 entry.
        let garbage = "\n   \r\n{not valid json\n{\"raw\":\"missing final\"}\n"
            + "{\"final\":\"Whole second.\",\"raw\":\"whole second\",\"timestamp\":\"2025-02-20T00:00:00Z\",\"wasCleaned\":false}\n"
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(garbage.utf8))
        try handle.close()

        try store.append(second)

        let entries = store.readEntries()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0], first)
        XCTAssertEqual(entries[1].raw, "whole second")
        XCTAssertEqual(entries[1].final, "Whole second.")
        XCTAssertEqual(entries[2], second)
        XCTAssertEqual(store.stats().entryCount, 3)
    }

    // MARK: Retention pruning

    func testRetentionMetadata() {
        XCTAssertEqual(DictationLogRetention.sevenDays.days, 7)
        XCTAssertEqual(DictationLogRetention.thirtyDays.days, 30)
        XCTAssertEqual(DictationLogRetention.ninetyDays.days, 90)
        XCTAssertNil(DictationLogRetention.forever.days)
        for option in DictationLogRetention.allCases {
            XCTAssertEqual(option.id, option.rawValue)
        }
    }

    func testPruneDropsEntriesOlderThanRetentionWindow() throws {
        let url = makeLogURL()
        let store = DictationLogStore(fileURL: url)
        let now = Date(timeIntervalSince1970: 1_750_000_000.0)

        let old95 = DictationLogEntry(timestamp: now.addingTimeInterval(-95 * 86_400), raw: "95d", final: "95d")
        let old40 = DictationLogEntry(timestamp: now.addingTimeInterval(-40 * 86_400), raw: "40d", final: "40d")
        let old10 = DictationLogEntry(timestamp: now.addingTimeInterval(-10 * 86_400), raw: "10d", final: "10d")
        let recent = DictationLogEntry(timestamp: now.addingTimeInterval(-2 * 86_400), raw: "2d", final: "2d")

        for entry in [old95, old40, old10, recent] {
            try store.append(entry)
        }

        // Forever keeps everything.
        try store.prune(retention: .forever, now: now)
        XCTAssertEqual(store.readEntries().map(\.raw), ["95d", "40d", "10d", "2d"])

        // 90 days drops 95d.
        try store.prune(retention: .ninetyDays, now: now)
        XCTAssertEqual(store.readEntries().map(\.raw), ["40d", "10d", "2d"])

        // 30 days drops 40d.
        try store.prune(retention: .thirtyDays, now: now)
        XCTAssertEqual(store.readEntries().map(\.raw), ["10d", "2d"])

        // 7 days drops 10d, leaving only 2d.
        let beforeSize = store.stats().byteCount
        try store.prune(retention: .sevenDays, now: now)
        XCTAssertEqual(store.readEntries().map(\.raw), ["2d"])
        XCTAssertEqual(store.stats().entryCount, 1)
        XCTAssertLessThan(store.stats().byteCount, beforeSize)

        // Advance time so the remaining entry expires -> file is removed.
        try store.prune(retention: .sevenDays, now: now.addingTimeInterval(10 * 86_400))
        XCTAssertTrue(store.readEntries().isEmpty)
        XCTAssertEqual(store.stats().entryCount, 0)
        XCTAssertEqual(store.stats().byteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Clear & concurrency

    func testClearRemovesLogFileAndAllowsSubsequentAppends() throws {
        let url = makeLogURL()
        let store = DictationLogStore(fileURL: url)
        let entry = DictationLogEntry(timestamp: Date(timeIntervalSince1970: 1_740_000_000.0), raw: "a", final: "A")
        try store.append(entry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        try store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.stats().entryCount, 0)
        XCTAssertEqual(store.stats().byteCount, 0)

        // Calling clear again is a no-op.
        try store.clear()

        try store.append(entry)
        XCTAssertEqual(store.readEntries(), [entry])
    }

    func testConcurrentAppendsRemainValidJSONL() throws {
        let url = makeLogURL()
        let store = DictationLogStore(fileURL: url)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.dictation-log.concurrent", attributes: .concurrent)
        let count = 40

        for i in 0..<count {
            group.enter()
            queue.async {
                let entry = DictationLogEntry(
                    timestamp: Date(timeIntervalSince1970: 1_740_000_000.0 + Double(i)),
                    raw: "raw \(i)",
                    final: "final \(i)"
                )
                try? store.append(entry)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        let entries = store.readEntries()
        XCTAssertEqual(entries.count, count)
        XCTAssertEqual(Set(entries.map(\.raw)).count, count)
        XCTAssertEqual(store.stats().entryCount, count)
    }

    // MARK: AppStorage URL isolation

    func testAppStorageDictationLogAndScreenshotsIsolation() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-appstorage-\(UUID())")
        folders.append(root)
        let storage = AppStorage(baseDirectory: root)

        let releaseLog = storage.dictationLogURL(isDev: false)
        let devLog = storage.dictationLogURL(isDev: true)
        XCTAssertEqual(releaseLog.path, root.appendingPathComponent("Corvanib/dictation-log.jsonl").path)
        XCTAssertEqual(devLog.path, root.appendingPathComponent("Corvanib (dev)/dictation-log.jsonl").path)
        XCTAssertNotEqual(releaseLog, devLog)

        let releaseShots = storage.defaultScreenshotsDirectory(isDev: false)
        let devShots = storage.defaultScreenshotsDirectory(isDev: true)
        XCTAssertEqual(releaseShots.lastPathComponent, "Corvanib")
        XCTAssertEqual(devShots.lastPathComponent, "Corvanib (dev)")
        XCTAssertEqual(releaseShots.deletingLastPathComponent().lastPathComponent, "Pictures")
        XCTAssertEqual(devShots.deletingLastPathComponent().lastPathComponent, "Pictures")
        XCTAssertNotEqual(releaseShots, devShots)
    }
}
