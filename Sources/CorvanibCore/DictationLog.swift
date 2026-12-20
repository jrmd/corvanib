import Foundation
import Darwin

/// Retention window for the opt-in local dictation log (`dictation-log.jsonl`).
public enum DictationLogRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case sevenDays
    case thirtyDays
    case ninetyDays
    case forever

    public var id: String { rawValue }

    public var days: Int? {
        switch self {
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .ninetyDays: return 90
        case .forever: return nil
        }
    }
}

/// One completed dictation recorded to the opt-in local JSONL log.
public struct DictationLogEntry: Codable, Equatable, Sendable {
    public let timestamp: Date
    /// Pre-dictionary, pre-cleanup ASR transcript.
    public let raw: String
    /// Post-dictionary transcript, non-nil only when dictionary replacement changed `raw`.
    public let afterDictionary: String?
    /// Final text inserted.
    public let final: String
    public let language: String?
    public let speechModel: String?
    public let cleanupModel: String?
    public let wasCleaned: Bool

    public init(
        timestamp: Date = Date(),
        raw: String,
        afterDictionary: String? = nil,
        final: String,
        language: String? = nil,
        speechModel: String? = nil,
        cleanupModel: String? = nil,
        wasCleaned: Bool = false
    ) {
        self.timestamp = timestamp
        self.raw = raw
        self.afterDictionary = afterDictionary
        self.final = final
        self.language = language
        self.speechModel = speechModel
        self.cleanupModel = cleanupModel
        self.wasCleaned = wasCleaned
    }
}

/// Thread-safe, opt-in local JSONL store for dictation transcripts.
/// Never touches disk until `append(_:)` is called, and never writes to `DiagnosticLog`.
public final class DictationLogStore: @unchecked Sendable {
    public let fileURL: URL

    private struct CachedStats {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let entryCount: Int
    }

    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var cachedStats: CachedStats?

    public init(fileURL: URL = AppStorage.shared.dictationLogURL()) {
        self.fileURL = fileURL

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(fractional.string(from: date))
        }
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = fractional.date(from: text) ?? whole.date(from: text) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(text)")
        }
        self.decoder = decoder
    }

    /// Appends one compact JSON line to `fileURL`, creating parent directories and the file lazily.
    public func append(_ entry: DictationLogEntry) throws {
        lock.lock()
        defer { lock.unlock() }

        var line = try encoder.encode(entry)
        line.append(0x0A)

        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }

        try line.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
        if let prev = cachedStats, let st = statLocked(), st.inode == prev.inode && st.size == prev.size + Int64(line.count) {
            cachedStats = CachedStats(
                inode: st.inode,
                size: st.size,
                mtimeSec: st.mtimeSec,
                mtimeNsec: st.mtimeNsec,
                entryCount: prev.entryCount + 1
            )
        } else {
            cachedStats = nil
        }
    }

    /// Reads all valid entries from `fileURL`, skipping blank or corrupt lines.
    public func readEntries() -> [DictationLogEntry] {
        lock.lock()
        defer { lock.unlock() }

        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return parseEntriesLocked(from: data).entries
    }

    /// Drops entries older than `retention` relative to `now` and atomically rewrites the file (or deletes it if none remain).
    public func prune(retention: DictationLogRetention, now: Date = Date()) throws {
        lock.lock()
        defer { lock.unlock() }

        guard let days = retention.days else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        let data = try Data(contentsOf: fileURL)
        let parsed = parseEntriesLocked(from: data)
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        let kept = parsed.entries.filter { $0.timestamp >= cutoff }

        if kept.isEmpty {
            try FileManager.default.removeItem(at: fileURL)
            cachedStats = nil
            return
        }
        if kept.count == parsed.entries.count && kept.count == parsed.nonEmptyLineCount {
            return
        }

        var output = Data()
        output.reserveCapacity(data.count)
        for entry in kept {
            output.append(try encoder.encode(entry))
            output.append(0x0A)
        }
        try output.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        if let st = statLocked() {
            cachedStats = CachedStats(
                inode: st.inode,
                size: st.size,
                mtimeSec: st.mtimeSec,
                mtimeNsec: st.mtimeNsec,
                entryCount: kept.count
            )
        } else {
            cachedStats = nil
        }
    }

    /// Removes the log file if it exists.
    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }

        cachedStats = nil
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Returns entry count and file size in bytes for the Settings UI.
    public func stats() -> (entryCount: Int, byteCount: Int64) {
        lock.lock()
        defer { lock.unlock() }

        guard let st = statLocked() else {
            cachedStats = nil
            return (0, 0)
        }
        if let cached = cachedStats,
           cached.inode == st.inode,
           cached.size == st.size,
           cached.mtimeSec == st.mtimeSec,
           cached.mtimeNsec == st.mtimeNsec {
            return (cached.entryCount, cached.size)
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            cachedStats = nil
            return (0, 0)
        }
        let count = parseEntriesLocked(from: data).entries.count
        let byteCount = Int64(data.count)
        if let fresh = statLocked(), fresh.size == byteCount {
            cachedStats = CachedStats(
                inode: fresh.inode,
                size: fresh.size,
                mtimeSec: fresh.mtimeSec,
                mtimeNsec: fresh.mtimeNsec,
                entryCount: count
            )
        }
        return (count, byteCount)
    }

    private func statLocked() -> (inode: UInt64, size: Int64, mtimeSec: Int, mtimeNsec: Int)? {
        var st = Darwin.stat()
        guard stat(fileURL.path, &st) == 0 else { return nil }
        return (
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private func parseEntriesLocked(from data: Data) -> (entries: [DictationLogEntry], nonEmptyLineCount: Int) {
        var entries: [DictationLogEntry] = []
        var nonEmptyLineCount = 0
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = trimASCIIWhitespace(data[start..<end])
            if !line.isEmpty {
                nonEmptyLineCount += 1
                if let entry = try? decoder.decode(DictationLogEntry.self, from: Data(line)) {
                    entries.append(entry)
                }
            }
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        return (entries, nonEmptyLineCount)
    }

    private func trimASCIIWhitespace(_ slice: Data.SubSequence) -> Data.SubSequence {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end && isASCIIWhitespace(slice[start]) {
            start = slice.index(after: start)
        }
        while end > start && isASCIIWhitespace(slice[slice.index(before: end)]) {
            end = slice.index(before: end)
        }
        return slice[start..<end]
    }

    private func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D
    }
}
