import Foundation
import Combine

/// Aggregate counters for a single calendar day. Stores only numbers — never transcripts, words, app names, or times of day.
public struct DailyCounters: Codable, Equatable, Sendable {
    public var words: Int
    public var sessions: Int
    public var speakingSeconds: Double

    public init(words: Int = 0, sessions: Int = 0, speakingSeconds: Double = 0) {
        self.words = max(0, words)
        self.sessions = max(0, sessions)
        self.speakingSeconds = speakingSeconds.isFinite ? max(0, speakingSeconds) : 0
    }

    private enum CodingKeys: String, CodingKey { case words, sessions, speakingSeconds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        words = max(0, try c.decodeIfPresent(Int.self, forKey: .words) ?? 0)
        sessions = max(0, try c.decodeIfPresent(Int.self, forKey: .sessions) ?? 0)
        let rawSeconds = try c.decodeIfPresent(Double.self, forKey: .speakingSeconds) ?? 0
        speakingSeconds = rawSeconds.isFinite ? max(0, rawSeconds) : 0
    }
}

/// One day in a time-series view (such as the 7-day sparkline), derived on demand from `DictationStats`.
public struct DailyDictationPoint: Equatable, Sendable, Identifiable {
    public let day: String
    public let date: Date
    public let words: Int
    public let sessions: Int
    public let speakingSeconds: Double
    public var id: String { day }

    public init(day: String, date: Date, words: Int, sessions: Int, speakingSeconds: Double) {
        self.day = day
        self.date = date
        self.words = words
        self.sessions = sessions
        self.speakingSeconds = speakingSeconds
    }
}

/// Aggregated counters over a window (e.g. last 7 days, last 30 days, or all time).
public struct DictationPeriodSummary: Equatable, Sendable {
    public static let zero = DictationPeriodSummary(words: 0, sessions: 0, speakingSeconds: 0)

    public let words: Int
    public let sessions: Int
    public let speakingSeconds: Double

    public init(words: Int, sessions: Int, speakingSeconds: Double) {
        self.words = max(0, words)
        self.sessions = max(0, sessions)
        self.speakingSeconds = speakingSeconds.isFinite ? max(0, speakingSeconds) : 0
    }

    public var averageWPM: Double? {
        DictationStats.averageWPM(words: words, speakingSeconds: speakingSeconds)
    }

    public func estimatedTimeSaved(baselineTypingWPM: Double = DictationStats.defaultBaselineTypingWPM) -> TimeInterval {
        DictationStats.estimatedTimeSaved(words: words, speakingSeconds: speakingSeconds, baselineTypingWPM: baselineTypingWPM)
    }
}

/// Opt-in, on-device aggregate dictation statistics.
/// Stores only numeric totals and per-day (`YYYY-MM-DD`) rollups — zero content, zero app names, zero time-of-day timestamps.
public struct DictationStats: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let retentionDays = 90
    public static let defaultBaselineTypingWPM: Double = 40
    public static let minBaselineTypingWPM: Double = 15
    public static let maxBaselineTypingWPM: Double = 150
    public static let baselineWPMOptions: [Int] = [30, 40, 50, 60, 80, 100]

    public static let empty = DictationStats()

    public var version: Int
    public var totalWords: Int
    public var totalSessions: Int
    public var totalSpeakingSeconds: Double
    /// Aggregate daily totals keyed strictly by `YYYY-MM-DD` (pruned to the last `retentionDays`).
    public var daily: [String: DailyCounters]

    public init(
        version: Int = DictationStats.currentSchemaVersion,
        totalWords: Int = 0,
        totalSessions: Int = 0,
        totalSpeakingSeconds: Double = 0,
        daily: [String: DailyCounters] = [:]
    ) {
        self.version = version
        self.totalWords = max(0, totalWords)
        self.totalSessions = max(0, totalSessions)
        self.totalSpeakingSeconds = totalSpeakingSeconds.isFinite ? max(0, totalSpeakingSeconds) : 0
        self.daily = daily
    }

    private enum CodingKeys: String, CodingKey {
        case version, totalWords, totalSessions, totalSpeakingSeconds, daily
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try c.decode(Int.self, forKey: .version)
        guard decodedVersion >= 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Invalid stats schema version")
        }
        version = decodedVersion
        totalWords = max(0, try c.decodeIfPresent(Int.self, forKey: .totalWords) ?? 0)
        totalSessions = max(0, try c.decodeIfPresent(Int.self, forKey: .totalSessions) ?? 0)
        let rawSeconds = try c.decodeIfPresent(Double.self, forKey: .totalSpeakingSeconds) ?? 0
        totalSpeakingSeconds = rawSeconds.isFinite ? max(0, rawSeconds) : 0
        let rawDaily = try c.decodeIfPresent([String: DailyCounters].self, forKey: .daily) ?? [:]
        // Drop any malformed key so nothing finer than a valid YYYY-MM-DD calendar day ever persists.
        var cleanDaily: [String: DailyCounters] = [:]
        cleanDaily.reserveCapacity(rawDaily.count)
        for (key, value) in rawDaily where Self.isValidDayKey(key) {
            cleanDaily[key] = value
        }
        daily = cleanDaily
    }

    public var isEmpty: Bool {
        totalWords == 0 && totalSessions == 0 && daily.isEmpty
    }

    public var allTime: DictationPeriodSummary {
        DictationPeriodSummary(words: totalWords, sessions: totalSessions, speakingSeconds: totalSpeakingSeconds)
    }

    public var averageWPM: Double? {
        Self.averageWPM(words: totalWords, speakingSeconds: totalSpeakingSeconds)
    }

    public func estimatedTimeSaved(baselineTypingWPM: Double = DictationStats.defaultBaselineTypingWPM) -> TimeInterval {
        Self.estimatedTimeSaved(words: totalWords, speakingSeconds: totalSpeakingSeconds, baselineTypingWPM: baselineTypingWPM)
    }

    // MARK: Recording & Pruning

    /// Records a single completed dictation using only its word count and speaking duration.
    /// Zero-word dictations are ignored; daily buckets older than `retentionDays` are pruned while all-time totals remain intact.
    public mutating func record(
        wordCount: Int,
        speakingDuration: TimeInterval,
        on date: Date = Date(),
        calendar: Calendar = DictationStats.localCalendar
    ) {
        guard wordCount > 0 else { return }
        let seconds = speakingDuration.isFinite ? max(0, speakingDuration) : 0
        totalWords += wordCount
        totalSessions += 1
        totalSpeakingSeconds += seconds

        let key = Self.dayKey(for: date, in: calendar)
        var bucket = daily[key] ?? DailyCounters()
        bucket.words += wordCount
        bucket.sessions += 1
        bucket.speakingSeconds += seconds
        daily[key] = bucket

        pruneDaily(relativeTo: date, keepingDays: Self.retentionDays, calendar: calendar)
    }

    /// Removes daily buckets older than the trailing `keepingDays` calendar days (inclusive of `referenceDate`).
    /// All-time totals are never modified.
    public mutating func pruneDaily(
        relativeTo referenceDate: Date = Date(),
        keepingDays: Int = DictationStats.retentionDays,
        calendar: Calendar = DictationStats.localCalendar
    ) {
        guard keepingDays > 0 else {
            daily.removeAll()
            return
        }
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let refDay = gregorian.startOfDay(for: referenceDate)
        guard let cutoffDate = gregorian.date(byAdding: .day, value: -(keepingDays - 1), to: refDay) else { return }
        let cutoffKey = Self.dayKey(for: cutoffDate, in: gregorian)
        daily = daily.filter { key, _ in
            Self.isValidDayKey(key) && key >= cutoffKey
        }
    }

    // MARK: Summaries & Series

    /// Sums daily buckets across the trailing `lastDays` calendar days ending on `date` (inclusive).
    public func summary(
        lastDays: Int,
        endingOn date: Date = Date(),
        calendar: Calendar = DictationStats.localCalendar
    ) -> DictationPeriodSummary {
        guard lastDays > 0 else { return .zero }
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let endDay = gregorian.startOfDay(for: date)
        guard let startDay = gregorian.date(byAdding: .day, value: -(lastDays - 1), to: endDay) else { return .zero }
        let startKey = Self.dayKey(for: startDay, in: gregorian)
        let endKey = Self.dayKey(for: endDay, in: gregorian)

        var words = 0
        var sessions = 0
        var seconds = 0.0
        for (key, bucket) in daily where key >= startKey && key <= endKey {
            words += bucket.words
            sessions += bucket.sessions
            seconds += bucket.speakingSeconds
        }
        return DictationPeriodSummary(words: words, sessions: sessions, speakingSeconds: seconds)
    }

    public func last7Days(endingOn date: Date = Date(), calendar: Calendar = DictationStats.localCalendar) -> DictationPeriodSummary {
        summary(lastDays: 7, endingOn: date, calendar: calendar)
    }

    public func last30Days(endingOn date: Date = Date(), calendar: Calendar = DictationStats.localCalendar) -> DictationPeriodSummary {
        summary(lastDays: 30, endingOn: date, calendar: calendar)
    }

    /// Returns `lastDays` chronological daily points ending on `date`, zero-filled for quiet days.
    public func dailySeries(
        lastDays: Int = 7,
        endingOn date: Date = Date(),
        calendar: Calendar = DictationStats.localCalendar
    ) -> [DailyDictationPoint] {
        guard lastDays > 0 else { return [] }
        let gregorian = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let endDay = gregorian.startOfDay(for: date)
        var points: [DailyDictationPoint] = []
        points.reserveCapacity(lastDays)
        for offset in stride(from: -(lastDays - 1), through: 0, by: 1) {
            guard let dayDate = gregorian.date(byAdding: .day, value: offset, to: endDay) else { continue }
            let key = Self.dayKey(for: dayDate, in: gregorian)
            let bucket = daily[key] ?? DailyCounters()
            points.append(DailyDictationPoint(
                day: key,
                date: dayDate,
                words: bucket.words,
                sessions: bucket.sessions,
                speakingSeconds: bucket.speakingSeconds
            ))
        }
        return points
    }

    // MARK: Calculations & Helpers

    /// Unicode-aware word counter (handles contractions, numbers, and non-space scripts such as CJK while ignoring punctuation-only runs).
    public static func wordCount(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            if text[range].unicodeScalars.contains(where: { $0.properties.isAlphabetic || CharacterSet.decimalDigits.contains($0) }) {
                count += 1
            }
        }
        return count
    }

    /// Average words per minute, or `nil` when either word count or speaking duration is not positive.
    public static func averageWPM(words: Int, speakingSeconds: Double) -> Double? {
        guard words > 0, speakingSeconds.isFinite, speakingSeconds > 0 else { return nil }
        return Double(words) * 60.0 / speakingSeconds
    }

    /// Estimated seconds saved compared to typing at `baselineTypingWPM`. Never negative.
    public static func estimatedTimeSaved(
        words: Int,
        speakingSeconds: Double,
        baselineTypingWPM: Double = defaultBaselineTypingWPM
    ) -> TimeInterval {
        guard words > 0, baselineTypingWPM.isFinite, baselineTypingWPM > 0 else { return 0 }
        let typingSeconds = Double(words) * 60.0 / baselineTypingWPM
        let spoken = speakingSeconds.isFinite ? max(0, speakingSeconds) : 0
        return max(0, typingSeconds - spoken)
    }

    /// Compact human-readable duration (e.g. `"<1 min"`, `"22 min"`, `"1 hr 15 min"`).
    public static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0 min" }
        if seconds < 60 { return "<1 min" }
        let totalMinutes = Int((seconds / 60.0).rounded())
        if totalMinutes < 60 { return "\(totalMinutes) min" }
        let hours = totalMinutes / 60
        let remainingMinutes = totalMinutes % 60
        if remainingMinutes == 0 { return "\(hours) hr" }
        return "\(hours) hr \(remainingMinutes) min"
    }

    /// Local Gregorian calendar so stored keys are always canonical ASCII `YYYY-MM-DD` in the user's time zone.
    public static var localCalendar: Calendar {
        gregorianCalendar(timeZone: .autoupdatingCurrent)
    }

    /// Formats `date` strictly as a calendar day (`YYYY-MM-DD`) in `calendar.timeZone`.
    public static func dayKey(for date: Date, in calendar: Calendar = localCalendar) -> String {
        let gregorian = gregorianCalendar(timeZone: calendar.timeZone)
        let c = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Parses a strict `YYYY-MM-DD` key into start-of-day in `calendar.timeZone`, or returns `nil` if malformed.
    public static func date(fromDayKey key: String, in calendar: Calendar = localCalendar) -> Date? {
        guard let parts = parseDayKeyComponents(key) else { return nil }
        let gregorian = gregorianCalendar(timeZone: calendar.timeZone)
        var dc = DateComponents()
        dc.calendar = gregorian
        dc.timeZone = gregorian.timeZone
        dc.year = parts.year
        dc.month = parts.month
        dc.day = parts.day
        guard let date = gregorian.date(from: dc) else { return nil }
        let roundTrip = gregorian.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == parts.year, roundTrip.month == parts.month, roundTrip.day == parts.day else { return nil }
        return date
    }

    public static func isValidDayKey(_ key: String) -> Bool {
        guard let parts = parseDayKeyComponents(key) else { return false }
        let daysInMonth: Int
        switch parts.month {
        case 1, 3, 5, 7, 8, 10, 12: daysInMonth = 31
        case 4, 6, 9, 11: daysInMonth = 30
        case 2:
            let y = parts.year
            let isLeap = (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
            daysInMonth = isLeap ? 29 : 28
        default:
            return false
        }
        return parts.day <= daysInMonth
    }

    private static let utcCalendar: Calendar = gregorianCalendar(timeZone: TimeZone(secondsFromGMT: 0)!)

    private static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal
    }

    private static func parseDayKeyComponents(_ key: String) -> (year: Int, month: Int, day: Int)? {
        let bytes = Array(key.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return nil }
        func digit(_ byte: UInt8) -> Int? { (48...57).contains(byte) ? Int(byte - 48) : nil }
        guard let y1 = digit(bytes[0]), let y2 = digit(bytes[1]), let y3 = digit(bytes[2]), let y4 = digit(bytes[3]),
              let m1 = digit(bytes[5]), let m2 = digit(bytes[6]),
              let d1 = digit(bytes[8]), let d2 = digit(bytes[9]) else { return nil }
        let year = y1 * 1000 + y2 * 100 + y3 * 10 + y4
        let month = m1 * 10 + m2
        let day = d1 * 10 + d2
        guard year >= 1, (1...12).contains(month), (1...31).contains(day) else { return nil }
        return (year, month, day)
    }
}

/// Manages opt-in local dictation statistics with atomic debounced persistence and corrupt-file quarantine.
/// OFF by default: when disabled, nothing is recorded and no `stats.json` is written.
@MainActor
public final class DictationStatsStore: ObservableObject {
    public nonisolated static let defaultEnabledKey = "localStatsEnabled"
    public nonisolated static let defaultBaselineWPMKey = "localStatsBaselineWPM"

    @Published public private(set) var stats: DictationStats
    @Published public var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: enabledKey)
            if !isEnabled {
                // Flush any write that was already staged while enabled; a clean no-op if nothing was staged.
                flush()
            }
        }
    }
    @Published public var baselineTypingWPM: Double {
        didSet {
            let clamped = Self.clampBaseline(baselineTypingWPM)
            if clamped != baselineTypingWPM {
                baselineTypingWPM = clamped
                return
            }
            guard baselineTypingWPM != oldValue else { return }
            defaults.set(baselineTypingWPM, forKey: baselineWPMKey)
        }
    }
    @Published public private(set) var persistenceError: String?

    public let fileURL: URL
    public var hasData: Bool { !stats.isEmpty }

    private let defaults: UserDefaults
    private let enabledKey: String
    private let baselineWPMKey: String
    private let calendar: Calendar
    private let debounce: TimeInterval
    private let writer: StatsWriter
    private var readError: String?
    private var writeError: String?

    public init(
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        enabledKey: String = DictationStatsStore.defaultEnabledKey,
        baselineWPMKey: String = DictationStatsStore.defaultBaselineWPMKey,
        calendar: Calendar = DictationStats.localCalendar,
        debounceInterval: TimeInterval = 0.5
    ) {
        let url = fileURL ?? AppStorage.shared.statsDirectory().appendingPathComponent("stats.json")
        self.fileURL = url
        self.defaults = defaults
        self.enabledKey = enabledKey
        self.baselineWPMKey = baselineWPMKey
        self.calendar = calendar
        self.debounce = max(0, debounceInterval)
        self.writer = StatsWriter(url: url)

        // Strictly opt-in: defaults to false unless explicitly enabled by the user.
        self.isEnabled = defaults.object(forKey: enabledKey) as? Bool ?? false
        if let savedWPM = defaults.object(forKey: baselineWPMKey) as? Double {
            self.baselineTypingWPM = Self.clampBaseline(savedWPM)
        } else if let savedInt = defaults.object(forKey: baselineWPMKey) as? Int {
            self.baselineTypingWPM = Self.clampBaseline(Double(savedInt))
        } else {
            self.baselineTypingWPM = DictationStats.defaultBaselineTypingWPM
        }

        if FileManager.default.fileExists(atPath: url.path) {
            do {
                self.stats = try JSONDecoder().decode(DictationStats.self, from: Data(contentsOf: url))
            } catch {
                // Never let a later write land on top of an unreadable file: move it aside first.
                self.stats = .empty
                self.readError = Self.quarantine(url).map {
                    "Your local stats couldn't be read; the original was saved as \($0.lastPathComponent)."
                } ?? "Your local stats couldn't be read: \(error.localizedDescription)"
            }
        } else {
            self.stats = .empty
        }
        self.persistenceError = readError
    }

    deinit {
        _ = writer.flush()
    }

    /// Records aggregate word count and speaking duration when opted in. No-op when disabled or `wordCount <= 0`.
    public func record(wordCount: Int, speakingDuration: TimeInterval, on date: Date = Date()) {
        guard isEnabled, wordCount > 0 else { return }
        stats.record(wordCount: wordCount, speakingDuration: speakingDuration, on: date, calendar: calendar)
        schedulePersist()
    }

    /// Counts words in `transcript` and records only the numeric total. The transcript itself is never stored or logged.
    public func record(transcript: String, speakingDuration: TimeInterval, on date: Date = Date()) {
        guard isEnabled else { return }
        let words = DictationStats.wordCount(in: transcript)
        record(wordCount: words, speakingDuration: speakingDuration, on: date)
    }

    /// Writes any pending debounced update to disk immediately. Does nothing if nothing is staged.
    public func flush() {
        let result = writer.flush()
        guard result.wrote else { return }
        writeError = result.error.map { "Your local stats couldn't be saved: \($0)" }
        refreshError()
    }

    /// Permanently deletes `stats.json` and resets all in-memory counters.
    public func reset() {
        writer.cancel()
        stats = .empty
        readError = nil
        writeError = nil
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                writeError = "Your local stats couldn't be reset: \(error.localizedDescription)"
            }
        }
        refreshError()
    }

    public func last7Days(endingOn date: Date = Date()) -> DictationPeriodSummary {
        stats.last7Days(endingOn: date, calendar: calendar)
    }

    public func last30Days(endingOn date: Date = Date()) -> DictationPeriodSummary {
        stats.last30Days(endingOn: date, calendar: calendar)
    }

    public func dailySeries(lastDays: Int = 7, endingOn date: Date = Date()) -> [DailyDictationPoint] {
        stats.dailySeries(lastDays: lastDays, endingOn: date, calendar: calendar)
    }

    private func refreshError() {
        persistenceError = writeError ?? readError
    }

    private func schedulePersist() {
        guard let data = try? JSONEncoder.prettyStats.encode(stats) else {
            writeError = "Your local stats couldn't be saved: the counters couldn't be encoded."
            refreshError()
            return
        }
        guard writer.stage(data) else { return }
        let delay = debounce
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private static func clampBaseline(_ value: Double) -> Double {
        guard value.isFinite else { return DictationStats.defaultBaselineTypingWPM }
        return min(DictationStats.maxBaselineTypingWPM, max(DictationStats.minBaselineTypingWPM, value))
    }

    /// Moves an unreadable stats file aside so the next write cannot overwrite it.
    private static func quarantine(_ url: URL) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        var target = url.appendingPathExtension("corrupt-\(stamp)")
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = url.appendingPathExtension("corrupt-\(stamp)-\(attempt)")
            attempt += 1
        }
        do {
            try FileManager.default.moveItem(at: url, to: target)
            return target
        } catch {
            return nil
        }
    }
}

/// Holds the newest encoded stats payload and writes it atomically at most once per debounce window.
private final class StatsWriter: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var pending: Data?
    private var scheduled = false

    init(url: URL) { self.url = url }

    func stage(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending = data
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        pending = nil
        scheduled = false
    }

    func flush() -> (wrote: Bool, error: String?) {
        lock.lock()
        let data = pending
        pending = nil
        scheduled = false
        lock.unlock()
        guard let data else { return (false, nil) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return (true, nil)
        } catch {
            return (true, error.localizedDescription)
        }
    }
}

private extension JSONEncoder {
    static var prettyStats: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
