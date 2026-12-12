import Foundation

/// Sidebar section bucket for Quill's note list.
public enum NoteTimeGroup: Int, CaseIterable, Identifiable, Hashable, Sendable {
    case pinned
    case today
    case yesterday
    case thisWeek
    case earlier

    public var id: Int { rawValue }

    /// Default English title; UI layers may localize per case.
    public var defaultTitle: String {
        switch self {
        case .pinned: "Pinned"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .thisWeek: "This Week"
        case .earlier: "Earlier"
        }
    }
}

/// A grouped section of notes for sidebar display.
public struct NoteSection: Identifiable, Equatable, Sendable {
    public let group: NoteTimeGroup
    public let notes: [NoteSummary]

    public var id: NoteTimeGroup { group }

    public init(group: NoteTimeGroup, notes: [NoteSummary]) {
        self.group = group
        self.notes = notes
    }
}

/// Full in-memory representation of a Quill Markdown note persisted on disk as a `.md` file.
public struct NoteDocument: Identifiable, Equatable, Sendable {
    public static let defaultUntitledTitle = "Untitled Note"

    public let id: UUID
    public var title: String
    public var body: String
    public var createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var tags: [String]
    /// Unrecognized YAML frontmatter lines (including indented continuations) preserved verbatim across saves.
    public var extraFrontmatterLines: [String]
    public var fileURL: URL?

    public init(
        id: UUID = UUID(),
        title: String = "",
        body: String = "",
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        isPinned: Bool = false,
        tags: [String] = [],
        extraFrontmatterLines: [String] = [],
        fileURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.isPinned = isPinned
        self.tags = tags
        self.extraFrontmatterLines = extraFrontmatterLines
        self.fileURL = fileURL
    }

    /// Trimmed title, falling back to `"Untitled Note"` when blank.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultUntitledTitle : trimmed
    }

    /// Plain-text word count of the note body (excluding pure Markdown punctuation tokens).
    public var wordCount: Int {
        NoteMarkdownCodec.wordCount(in: body)
    }

    /// Character count of the raw Markdown body.
    public var characterCount: Int {
        body.count
    }

    /// Clean plain-text snippet stripped of Markdown syntax for list previews.
    public var previewSnippet: String {
        NoteMarkdownCodec.makePreview(from: body)
    }

    /// Builds a lightweight `NoteSummary` for sidebar indexing.
    public func makeSummary(fileURL: URL, modifiedAt: Date? = nil) -> NoteSummary {
        NoteSummary(
            id: id,
            fileURL: fileURL,
            title: title,
            snippet: previewSnippet,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isPinned: isPinned,
            tags: tags,
            wordCount: wordCount,
            modifiedAt: modifiedAt ?? updatedAt
        )
    }
}

/// Lightweight index entry for Quill's searchable, grouped sidebar note list.
public struct NoteSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let fileURL: URL
    public let title: String
    public let snippet: String
    public let createdAt: Date
    public let updatedAt: Date
    public let isPinned: Bool
    public let tags: [String]
    public let wordCount: Int
    public let modifiedAt: Date

    public init(
        id: UUID,
        fileURL: URL,
        title: String,
        snippet: String,
        createdAt: Date,
        updatedAt: Date,
        isPinned: Bool = false,
        tags: [String] = [],
        wordCount: Int = 0,
        modifiedAt: Date? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.title = title
        self.snippet = snippet
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.tags = tags
        self.wordCount = wordCount
        self.modifiedAt = modifiedAt ?? updatedAt
    }

    /// Trimmed title, falling back to `"Untitled Note"` when blank.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NoteDocument.defaultUntitledTitle : trimmed
    }

    /// Filters notes by `query` across title, snippet, tags, and optional full-text body cache.
    public static func filter(
        _ notes: [NoteSummary],
        query: String,
        fullTextByID: [UUID: String] = [:]
    ) -> [NoteSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return notes }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return notes.filter { note in
            if note.title.range(of: trimmed, options: options) != nil { return true }
            if note.snippet.range(of: trimmed, options: options) != nil { return true }
            if note.tags.contains(where: { $0.range(of: trimmed, options: options) != nil }) { return true }
            if let body = fullTextByID[note.id], body.range(of: trimmed, options: options) != nil { return true }
            return false
        }
    }

    /// Groups notes into Pinned, Today, Yesterday, This Week, and Earlier sections,
    /// sorted newest-first (`updatedAt`) within each bucket.
    public static func group(
        _ notes: [NoteSummary],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [NoteSection] {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday

        var buckets: [NoteTimeGroup: [NoteSummary]] = [:]
        for note in notes {
            let group: NoteTimeGroup
            if note.isPinned {
                group = .pinned
            } else if note.updatedAt >= startOfToday {
                group = .today
            } else if note.updatedAt >= startOfYesterday {
                group = .yesterday
            } else if note.updatedAt >= startOfWeek {
                group = .thisWeek
            } else {
                group = .earlier
            }
            buckets[group, default: []].append(note)
        }

        return NoteTimeGroup.allCases.compactMap { group in
            guard var items = buckets[group], !items.isEmpty else { return nil }
            items.sort(by: Self.defaultSortComparator)
            return NoteSection(group: group, notes: items)
        }
    }

    /// Standard sort order: pinned first, then `updatedAt` descending, then `createdAt` descending, then filename ascending.
    public static func defaultSortComparator(_ lhs: NoteSummary, _ rhs: NoteSummary) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
        return lhs.fileURL.lastPathComponent.localizedStandardCompare(rhs.fileURL.lastPathComponent) == .orderedAscending
    }
}
