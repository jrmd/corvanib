import XCTest
@testable import CorvanibCore

@MainActor
final class DictationStatsTests: XCTestCase {
    private var folders: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        var dc = DateComponents()
        dc.calendar = utcCalendar
        dc.timeZone = utcCalendar.timeZone
        dc.year = year
        dc.month = month
        dc.day = day
        dc.hour = hour
        dc.minute = minute
        return utcCalendar.date(from: dc)!
    }

    private func makeStore(
        enabled: Bool? = nil,
        debounce: TimeInterval = 5.0
    ) -> (store: DictationStatsStore, url: URL, defaults: UserDefaults, suite: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-stats-\(UUID())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let url = folder.appendingPathComponent("stats.json")
        let suite = "com.corvanib.tests.stats.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        if let enabled {
            defaults.set(enabled, forKey: DictationStatsStore.defaultEnabledKey)
        }
        let store = DictationStatsStore(
            fileURL: url,
            defaults: defaults,
            calendar: utcCalendar,
            debounceInterval: debounce
        )
        return (store, url, defaults, suite)
    }

    private func persisted(_ url: URL) throws -> DictationStats {
        try JSONDecoder().decode(DictationStats.self, from: Data(contentsOf: url))
    }

    private func quarantinedFiles(near url: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.filter { $0.contains(".corrupt-") }.sorted().map { url.deletingLastPathComponent().appendingPathComponent($0) }
    }

    // MARK: Opt-in gating & privacy

    func testOptInIsOffByDefaultAndWritesNothing() {
        let (store, url, _, _) = makeStore()
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(store.hasData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        store.record(wordCount: 42, speakingDuration: 15, on: makeDate(2026, 6, 1))
        store.record(transcript: "Secret private dictated words", speakingDuration: 10, on: makeDate(2026, 6, 1))
        store.flush()

        XCTAssertEqual(store.stats.totalWords, 0)
        XCTAssertEqual(store.stats.totalSessions, 0)
        XCTAssertEqual(store.stats.totalSpeakingSeconds, 0)
        XCTAssertTrue(store.stats.daily.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "stats.json must never be created while opt-in is off")
    }

    func testEnablingWithoutRecordingDoesNotWriteFile() {
        let (store, url, _, _) = makeStore()
        store.isEnabled = true
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDisablingStopsRecordingImmediately() throws {
        let (store, url, _, _) = makeStore(enabled: true)
        store.record(wordCount: 50, speakingDuration: 20, on: makeDate(2026, 6, 1))
        store.isEnabled = false
        store.record(wordCount: 100, speakingDuration: 40, on: makeDate(2026, 6, 1))
        store.flush()

        XCTAssertEqual(store.stats.totalWords, 50)
        XCTAssertEqual(store.stats.totalSessions, 1)
        XCTAssertEqual(try persisted(url).totalWords, 50)
    }

    func testPersistedJSONStoresZeroContentAndNoSubDayTimestamps() throws {
        let (store, url, _, _) = makeStore(enabled: true)
        let secret = "SuperSecretTokenXYZ123"
        store.record(transcript: "\(secret) hello world", speakingDuration: 12.5, on: makeDate(2026, 6, 1, hour: 14, minute: 37))
        store.flush()

        let rawJSON = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(rawJSON.contains(secret), "transcript text must never appear in stats.json")
        XCTAssertFalse(rawJSON.contains("hello"), "dictated words must never appear in stats.json")
        XCTAssertFalse(rawJSON.contains("14:37"), "time-of-day must never appear in stats.json")
        XCTAssertTrue(rawJSON.contains("2026-06-01"))
    }

    // MARK: Word counting

    func testWordCountHandlesPunctuationContractionsNumbersAndRepeats() {
        XCTAssertEqual(DictationStats.wordCount(in: ""), 0)
        XCTAssertEqual(DictationStats.wordCount(in: "   \n\t  "), 0)
        XCTAssertEqual(DictationStats.wordCount(in: "— ... !!! ???"), 0)
        XCTAssertEqual(DictationStats.wordCount(in: "Hello, world!"), 2)
        XCTAssertEqual(DictationStats.wordCount(in: "It's a test."), 3)
        XCTAssertEqual(DictationStats.wordCount(in: "the the cat\nsat"), 4, "repeated words must all be counted")
        XCTAssertEqual(DictationStats.wordCount(in: "42 apples and 3.14 pies"), 5)
        XCTAssertGreaterThan(DictationStats.wordCount(in: "こんにちは世界"), 0, "non-space scripts should count words")
    }

    func testZeroWordRecordingsAreIgnored() {
        var stats = DictationStats.empty
        stats.record(wordCount: 0, speakingDuration: 5, on: makeDate(2026, 6, 1), calendar: utcCalendar)
        stats.record(wordCount: -10, speakingDuration: 5, on: makeDate(2026, 6, 1), calendar: utcCalendar)
        XCTAssertTrue(stats.isEmpty)
        XCTAssertEqual(stats.totalSessions, 0)
        XCTAssertEqual(stats.totalSpeakingSeconds, 0)
    }

    // MARK: Speaking duration, WPM, and time-saved math

    func testSpeakingDurationSanitizesNonFiniteAndNegativeValues() {
        var stats = DictationStats.empty
        let day = makeDate(2026, 6, 1)
        stats.record(wordCount: 10, speakingDuration: -5, on: day, calendar: utcCalendar)
        stats.record(wordCount: 10, speakingDuration: .nan, on: day, calendar: utcCalendar)
        stats.record(wordCount: 10, speakingDuration: .infinity, on: day, calendar: utcCalendar)
        stats.record(wordCount: 30, speakingDuration: 15, on: day, calendar: utcCalendar)

        XCTAssertEqual(stats.totalWords, 60)
        XCTAssertEqual(stats.totalSessions, 4)
        XCTAssertEqual(stats.totalSpeakingSeconds, 15, accuracy: 0.001)
    }

    func testAverageWPMCalculation() {
        XCTAssertNil(DictationStats.averageWPM(words: 0, speakingSeconds: 30))
        XCTAssertNil(DictationStats.averageWPM(words: 100, speakingSeconds: 0))
        XCTAssertNil(DictationStats.averageWPM(words: 100, speakingSeconds: -10))
        XCTAssertNil(DictationStats.averageWPM(words: 100, speakingSeconds: .nan))

        let wpm = DictationStats.averageWPM(words: 150, speakingSeconds: 60)
        XCTAssertEqual(wpm ?? -1, 150.0, accuracy: 0.001)

        let fast = DictationStats.averageWPM(words: 75, speakingSeconds: 30)
        XCTAssertEqual(fast ?? -1, 150.0, accuracy: 0.001)
    }

    func testEstimatedTimeSavedCalculation() {
        // 120 words at 40 WPM baseline = 180s typing; minus 45s speaking = 135s saved.
        let saved = DictationStats.estimatedTimeSaved(words: 120, speakingSeconds: 45, baselineTypingWPM: 40)
        XCTAssertEqual(saved, 135, accuracy: 0.001)

        // Faster baseline typing (60 WPM): 120 words = 120s typing; minus 45s speaking = 75s saved.
        let fasterBaseline = DictationStats.estimatedTimeSaved(words: 120, speakingSeconds: 45, baselineTypingWPM: 60)
        XCTAssertEqual(fasterBaseline, 75, accuracy: 0.001)

        // Speaking slower than typing never produces negative savings.
        let slowSpeaking = DictationStats.estimatedTimeSaved(words: 10, speakingSeconds: 60, baselineTypingWPM: 40)
        XCTAssertEqual(slowSpeaking, 0, accuracy: 0.001)

        // Zero words or invalid baseline returns 0.
        XCTAssertEqual(DictationStats.estimatedTimeSaved(words: 0, speakingSeconds: 10), 0)
        XCTAssertEqual(DictationStats.estimatedTimeSaved(words: 100, speakingSeconds: 10, baselineTypingWPM: 0), 0)
    }

    func testDurationFormatting() {
        XCTAssertEqual(DictationStats.formatDuration(0), "0 min")
        XCTAssertEqual(DictationStats.formatDuration(-5), "0 min")
        XCTAssertEqual(DictationStats.formatDuration(25), "<1 min")
        XCTAssertEqual(DictationStats.formatDuration(60), "1 min")
        XCTAssertEqual(DictationStats.formatDuration(22 * 60), "22 min")
        XCTAssertEqual(DictationStats.formatDuration(59 * 60 + 45), "1 hr")
        XCTAssertEqual(DictationStats.formatDuration(3600), "1 hr")
        XCTAssertEqual(DictationStats.formatDuration(75 * 60), "1 hr 15 min")
    }

    // MARK: Daily rollups & summaries

    func testDailyRollupsCombineSameDayAndSummarizeWindows() {
        var stats = DictationStats.empty
        let today = makeDate(2026, 6, 30)
        let sixDaysAgo = makeDate(2026, 6, 24)      // inside 7-day window (24..30 = 7 days)
        let sevenDaysAgo = makeDate(2026, 6, 23)    // outside 7-day window, inside 30-day window
        let twentyNineDaysAgo = makeDate(2026, 6, 1) // inside 30-day window (1..30 = 30 days)
        let thirtyDaysAgo = makeDate(2026, 5, 31)   // outside 30-day window

        stats.record(wordCount: 100, speakingDuration: 40, on: thirtyDaysAgo, calendar: utcCalendar)
        stats.record(wordCount: 200, speakingDuration: 80, on: twentyNineDaysAgo, calendar: utcCalendar)
        stats.record(wordCount: 50, speakingDuration: 20, on: sevenDaysAgo, calendar: utcCalendar)
        stats.record(wordCount: 40, speakingDuration: 15, on: sixDaysAgo, calendar: utcCalendar)
        stats.record(wordCount: 30, speakingDuration: 12, on: makeDate(2026, 6, 30, hour: 9), calendar: utcCalendar)
        stats.record(wordCount: 70, speakingDuration: 28, on: makeDate(2026, 6, 30, hour: 18), calendar: utcCalendar)

        // Same day rolled into one bucket.
        XCTAssertEqual(stats.daily["2026-06-30"], DailyCounters(words: 100, sessions: 2, speakingSeconds: 40))

        // 7-day summary: Jun 24 (40) + Jun 30 (100) = 140 words, 3 sessions, 55s.
        let week = stats.last7Days(endingOn: today, calendar: utcCalendar)
        XCTAssertEqual(week.words, 140)
        XCTAssertEqual(week.sessions, 3)
        XCTAssertEqual(week.speakingSeconds, 55, accuracy: 0.001)

        // 30-day summary: Jun 1 (200) + Jun 23 (50) + Jun 24 (40) + Jun 30 (100) = 390 words.
        let month = stats.last30Days(endingOn: today, calendar: utcCalendar)
        XCTAssertEqual(month.words, 390)
        XCTAssertEqual(month.sessions, 5)
        XCTAssertEqual(month.speakingSeconds, 155, accuracy: 0.001)

        // All-time includes May 31 as well.
        XCTAssertEqual(stats.totalWords, 490)
        XCTAssertEqual(stats.totalSessions, 6)
        XCTAssertEqual(stats.totalSpeakingSeconds, 195, accuracy: 0.001)
    }

    func testDailySeriesReturnsChronologicalZeroFilledPoints() {
        var stats = DictationStats.empty
        let today = makeDate(2026, 6, 10)
        stats.record(wordCount: 25, speakingDuration: 10, on: makeDate(2026, 6, 6), calendar: utcCalendar)
        stats.record(wordCount: 80, speakingDuration: 30, on: today, calendar: utcCalendar)

        let series = stats.dailySeries(lastDays: 7, endingOn: today, calendar: utcCalendar)
        XCTAssertEqual(series.count, 7)
        XCTAssertEqual(series.map(\.day), [
            "2026-06-04", "2026-06-05", "2026-06-06",
            "2026-06-07", "2026-06-08", "2026-06-09", "2026-06-10"
        ])
        XCTAssertEqual(series.map(\.words), [0, 0, 25, 0, 0, 0, 80])
    }

    func testDayKeyValidationRejectsMalformedAndSubDayStrings() {
        XCTAssertTrue(DictationStats.isValidDayKey("2026-06-10"))
        XCTAssertTrue(DictationStats.isValidDayKey("2024-02-29"))
        XCTAssertFalse(DictationStats.isValidDayKey("2026-02-29"), "2026 is not a leap year")
        XCTAssertFalse(DictationStats.isValidDayKey("2026-06-10T14:30:00Z"))
        XCTAssertFalse(DictationStats.isValidDayKey("2026/06/10"))
        XCTAssertFalse(DictationStats.isValidDayKey("2026-6-1"))
        XCTAssertFalse(DictationStats.isValidDayKey("not-a-date"))
    }

    // MARK: 90-day pruning

    func testNinetyDayPruningDropsOldBucketsWhilePreservingAllTimeTotals() {
        var stats = DictationStats.empty
        let start = makeDate(2026, 1, 1)

        // Record one session per day for 120 consecutive days.
        for offset in 0..<120 {
            let day = utcCalendar.date(byAdding: .day, value: offset, to: start)!
            stats.record(wordCount: 10, speakingDuration: 5, on: day, calendar: utcCalendar)
        }

        XCTAssertEqual(stats.daily.count, DictationStats.retentionDays, "daily map must keep exactly 90 trailing days")
        XCTAssertEqual(stats.totalWords, 1200, "all-time words must not shrink when daily buckets prune")
        XCTAssertEqual(stats.totalSessions, 120, "all-time sessions must not shrink when daily buckets prune")
        XCTAssertEqual(stats.totalSpeakingSeconds, 600, accuracy: 0.001, "all-time speaking time must not shrink")

        // Day 0..29 (30 days) pruned; day 30..119 (90 days) retained.
        let prunedDay = utcCalendar.date(byAdding: .day, value: 29, to: start)!
        let oldestKept = utcCalendar.date(byAdding: .day, value: 30, to: start)!
        let latest = utcCalendar.date(byAdding: .day, value: 119, to: start)!
        XCTAssertNil(stats.daily[DictationStats.dayKey(for: prunedDay, in: utcCalendar)])
        XCTAssertNotNil(stats.daily[DictationStats.dayKey(for: oldestKept, in: utcCalendar)])
        XCTAssertNotNil(stats.daily[DictationStats.dayKey(for: latest, in: utcCalendar)])
    }

    // MARK: Persistence, debounce, round-trip, reset

    func testDebouncedWritesFlushOnExplicitFlushAndRoundTrip() throws {
        let (store, url, defaults, _) = makeStore(enabled: true, debounce: 60)
        store.baselineTypingWPM = 55
        store.record(wordCount: 60, speakingDuration: 24, on: makeDate(2026, 6, 10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "debounced write should not hit disk before flush")

        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let reloaded = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar)
        XCTAssertTrue(reloaded.isEnabled)
        XCTAssertEqual(reloaded.baselineTypingWPM, 55)
        XCTAssertEqual(reloaded.stats.totalWords, 60)
        XCTAssertEqual(reloaded.stats.totalSessions, 1)
        XCTAssertEqual(reloaded.stats.totalSpeakingSeconds, 24, accuracy: 0.001)
        XCTAssertEqual(reloaded.stats.daily["2026-06-10"]?.words, 60)
        XCTAssertNil(reloaded.persistenceError)
    }

    func testDeinitFlushesPendingStats() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-stats-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let url = folder.appendingPathComponent("stats.json")
        let suite = "com.corvanib.tests.stats.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: DictationStatsStore.defaultEnabledKey)

        recordAndDropStore(at: url, defaults: defaults)
        XCTAssertEqual(try persisted(url).totalWords, 75, "deinit must flush pending writes")
    }

    private func recordAndDropStore(at url: URL, defaults: UserDefaults) {
        let store = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar, debounceInterval: 60)
        store.record(wordCount: 75, speakingDuration: 30, on: makeDate(2026, 6, 10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testResetDeletesFileClearsCountersAndCancelsPendingWrites() throws {
        let (store, url, _, _) = makeStore(enabled: true, debounce: 60)
        store.record(wordCount: 50, speakingDuration: 20, on: makeDate(2026, 6, 10))
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // Stage another debounced write, then immediately reset.
        store.record(wordCount: 25, speakingDuration: 10, on: makeDate(2026, 6, 10))
        store.reset()
        store.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "reset must delete stats.json and cancel pending writes")
        XCTAssertTrue(store.stats.isEmpty)
        XCTAssertFalse(store.hasData)
        XCTAssertNil(store.persistenceError)
    }

    // MARK: Corrupt file quarantine & write errors

    func testCorruptFileIsQuarantinedBeforeAnyWrite() throws {
        let (_, url, defaults, _) = makeStore(enabled: true)
        try Data("not valid stats json".utf8).write(to: url)

        let reopened = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar)
        XCTAssertTrue(reopened.stats.isEmpty)
        XCTAssertEqual(reopened.persistenceError?.contains("couldn't be read"), true, reopened.persistenceError ?? "nil")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the unreadable file must be moved aside")

        let backups = quarantinedFiles(near: url)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try String(contentsOf: backups[0], encoding: .utf8), "not valid stats json")
        XCTAssertEqual(reopened.persistenceError?.contains(backups[0].lastPathComponent), true)

        reopened.record(wordCount: 30, speakingDuration: 12, on: makeDate(2026, 6, 10))
        reopened.flush()
        XCTAssertEqual(try persisted(url).totalWords, 30)
        // Read quarantine error stays visible until next clean launch or reset (matching DictionaryStore).
        XCTAssertEqual(reopened.persistenceError?.contains("couldn't be read"), true)

        // Next launch loads cleanly with no error.
        let third = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar)
        XCTAssertEqual(third.stats.totalWords, 30)
        XCTAssertNil(third.persistenceError)
    }

    func testCorruptFileKeepsBothBackupsWhenItHappensTwice() throws {
        let (_, url, defaults, _) = makeStore(enabled: true)
        try Data("garbage one".utf8).write(to: url)
        _ = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar)
        try Data("garbage two".utf8).write(to: url)
        _ = DictationStatsStore(fileURL: url, defaults: defaults, calendar: utcCalendar)
        XCTAssertEqual(quarantinedFiles(near: url).count, 2)
    }

    func testWriteFailureIsReportedAsPersistenceError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-stats-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let blocker = folder.appendingPathComponent("blocker")
        try Data("not a folder".utf8).write(to: blocker)

        let suite = "com.corvanib.tests.stats.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: DictationStatsStore.defaultEnabledKey)

        let store = DictationStatsStore(fileURL: blocker.appendingPathComponent("stats.json"), defaults: defaults, calendar: utcCalendar)
        XCTAssertNil(store.persistenceError)
        store.record(wordCount: 20, speakingDuration: 10, on: makeDate(2026, 6, 10))
        store.flush()
        XCTAssertEqual(store.persistenceError?.contains("couldn't be saved"), true, store.persistenceError ?? "nil")
        XCTAssertEqual(store.persistenceError?.contains("couldn't be read"), false)
    }

    func testDecodingDropsMalformedKeysAndSanitizesNegativeNumbers() throws {
        let json = """
        {
          "version": 1,
          "totalWords": -5,
          "totalSessions": 2,
          "totalSpeakingSeconds": -12.5,
          "daily": {
            "2026-06-10": { "words": 40, "sessions": 1, "speakingSeconds": 15.0 },
            "2026-06-10T14:22:00Z": { "words": 99, "sessions": 1, "speakingSeconds": 10.0 },
            "2026-02-30": { "words": 10, "sessions": 1, "speakingSeconds": 5.0 }
          }
        }
        """
        let decoded = try JSONDecoder().decode(DictationStats.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.totalWords, 0)
        XCTAssertEqual(decoded.totalSessions, 2)
        XCTAssertEqual(decoded.totalSpeakingSeconds, 0)
        XCTAssertEqual(Array(decoded.daily.keys), ["2026-06-10"])
        XCTAssertEqual(decoded.daily["2026-06-10"]?.words, 40)
    }

    func testAppStorageStatsDirectorySeparatesDevAndRelease() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-storage-\(UUID())")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        folders.append(root)

        let storage = AppStorage(baseDirectory: root)
        XCTAssertEqual(storage.statsDirectory(isDev: false).lastPathComponent, "Corvanib")
        XCTAssertEqual(storage.statsDirectory(isDev: true).lastPathComponent, "Corvanib (dev)")
    }
}
