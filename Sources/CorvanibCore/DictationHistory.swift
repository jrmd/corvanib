import Foundation

public struct DictationHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    /// The transcript before clean-up, when it was kept.
    public let raw: String?
    public let date: Date
    public init(id: UUID = UUID(), text: String, raw: String? = nil, date: Date = Date()) { self.id = id; self.text = text; self.raw = raw; self.date = date }

    /// True when clean-up changed more than the whitespace around the text, so the raw transcript is worth offering.
    public var hasDistinctRaw: Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The most recent dictations, newest first. Lives in memory only: it is never written to disk, so quitting Corvanib forgets it.
public struct DictationHistory: Equatable, Sendable {
    /// What Settings offers; 0 turns history off.
    public static let limits = [0, 5, 10, 25, 50]
    public static let defaultLimit = 10

    public private(set) var entries: [DictationHistoryEntry] = []
    /// How many dictations to keep. Lowering it drops the oldest straight away.
    public var limit: Int { didSet { limit = max(0, limit); entries = Array(entries.prefix(limit)) } }

    public init(limit: Int = DictationHistory.defaultLimit) { self.limit = max(0, limit) }

    /// Adds a dictation at the top. Blank text and a limit of 0 record nothing.
    public mutating func record(_ text: String, raw: String? = nil, at date: Date = Date()) {
        guard limit > 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries.insert(DictationHistoryEntry(text: text, raw: raw, date: date), at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
    }

    public mutating func clear() { entries.removeAll() }
}
