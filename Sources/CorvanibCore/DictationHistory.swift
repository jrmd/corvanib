import Foundation

public struct DictationHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    /// The transcript before clean-up, when it was kept.
    public let raw: String?
    public let date: Date
    /// Which clean-up model produced `text` (`nil` when raw, skipped, failed, or handled by speech ASR).
    public let cleanupModel: CleanupModel?
    /// True when `text` is the raw (or dictionary-only) transcript rather than cleaned output.
    public let isRaw: Bool
    /// Non-error reason clean-up was skipped or handled elsewhere (for example, non-English routing).
    public let cleanupSkippedReason: String?

    public init(
        id: UUID = UUID(),
        text: String,
        raw: String? = nil,
        date: Date = Date(),
        cleanupModel: CleanupModel? = nil,
        isRaw: Bool? = nil,
        cleanupSkippedReason: String? = nil
    ) {
        self.id = id
        self.text = text
        self.raw = raw
        self.date = date
        self.cleanupModel = cleanupModel
        self.isRaw = isRaw ?? (cleanupModel == nil)
        self.cleanupSkippedReason = cleanupSkippedReason
    }

    /// True when clean-up changed more than the whitespace around the text, so the raw transcript is worth offering.
    public var hasDistinctRaw: Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The raw transcript available for re-cleaning or reverting to raw.
    public var rawTranscript: String { raw ?? text }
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
    @discardableResult
    public mutating func record(
        _ text: String,
        raw: String? = nil,
        at date: Date = Date(),
        cleanupModel: CleanupModel? = nil,
        isRaw: Bool? = nil,
        cleanupSkippedReason: String? = nil
    ) -> DictationHistoryEntry? {
        guard limit > 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let entry = DictationHistoryEntry(
            text: text,
            raw: raw,
            date: date,
            cleanupModel: cleanupModel,
            isRaw: isRaw,
            cleanupSkippedReason: cleanupSkippedReason
        )
        entries.insert(entry, at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
        return entry
    }

    /// Updates an entry's text and clean-up metadata in place, preserving its id, original raw transcript and timestamp.
    @discardableResult
    public mutating func update(
        id: UUID,
        text: String,
        cleanupModel: CleanupModel?,
        isRaw: Bool,
        cleanupSkippedReason: String? = nil
    ) -> DictationHistoryEntry? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = entries[index]
        let updated = DictationHistoryEntry(
            id: existing.id,
            text: text,
            raw: existing.raw ?? existing.text,
            date: existing.date,
            cleanupModel: cleanupModel,
            isRaw: isRaw,
            cleanupSkippedReason: cleanupSkippedReason
        )
        entries[index] = updated
        return updated
    }

    /// Reverts an entry to its raw transcript in place, keeping `raw` so it can still be re-cleaned later.
    @discardableResult
    public mutating func revertToRaw(id: UUID) -> DictationHistoryEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = entries[index]
        let rawText = existing.raw ?? existing.text
        return update(id: id, text: rawText, cleanupModel: nil, isRaw: true, cleanupSkippedReason: nil)
    }

    public mutating func clear() { entries.removeAll() }
}
