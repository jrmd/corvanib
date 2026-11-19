import Foundation

public struct DictationHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let date: Date
    public init(id: UUID = UUID(), text: String, date: Date = Date()) { self.id = id; self.text = text; self.date = date }
}

/// The most recent dictations, newest first. Lives in memory only: it is never written to disk, so quitting Murmur forgets it.
public struct DictationHistory: Equatable, Sendable {
    /// What Settings offers; 0 turns history off.
    public static let limits = [0, 5, 10, 25, 50]
    public static let defaultLimit = 10

    public private(set) var entries: [DictationHistoryEntry] = []
    /// How many dictations to keep. Lowering it drops the oldest straight away.
    public var limit: Int { didSet { limit = max(0, limit); entries = Array(entries.prefix(limit)) } }

    public init(limit: Int = DictationHistory.defaultLimit) { self.limit = max(0, limit) }

    /// Adds a dictation at the top. Blank text and a limit of 0 record nothing.
    public mutating func record(_ text: String, at date: Date = Date()) {
        guard limit > 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries.insert(DictationHistoryEntry(text: text, date: date), at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
    }

    public mutating func clear() { entries.removeAll() }
}
