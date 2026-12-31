import Foundation

/// Canonical identifier for a meeting speaker: the local user (`you`) or a diarized remote participant (`spk_<n>`).
public enum MeetingSpeakerID: Hashable, Codable, Sendable {
    case you
    case remote(Int)

    public var canonicalID: String {
        switch self {
        case .you: "you"
        case .remote(let index): "spk_\(index)"
        }
    }

    public init?(canonicalID: String) {
        if canonicalID == "you" {
            self = .you
            return
        }
        guard canonicalID.hasPrefix("spk_"),
              let index = Int(canonicalID.dropFirst(4)),
              index >= 0 else { return nil }
        self = .remote(index)
    }

    public var defaultDisplayName: String {
        switch self {
        case .you: "You"
        case .remote(let index): "Participant \(index + 1)"
        }
    }

    public var colorIndex: Int {
        switch self {
        case .you: 0
        case .remote(let index): index + 1
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = MeetingSpeakerID(canonicalID: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid MeetingSpeakerID canonical value: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(canonicalID)
    }
}

public struct MeetingParticipant: Identifiable, Hashable, Codable, Sendable {
    public let id: MeetingSpeakerID
    public var name: String
    public var colorIndex: Int

    public init(id: MeetingSpeakerID, name: String? = nil, colorIndex: Int? = nil) {
        self.id = id
        self.name = name ?? id.defaultDisplayName
        self.colorIndex = colorIndex ?? id.colorIndex
    }
}

public struct MeetingTurn: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var speaker: MeetingSpeakerID
    public var startSeconds: TimeInterval
    public var endSeconds: TimeInterval
    public var text: String
    public var isTentative: Bool

    public init(
        id: UUID = UUID(),
        speaker: MeetingSpeakerID,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        text: String,
        isTentative: Bool = false
    ) {
        self.id = id
        self.speaker = speaker
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.isTentative = isTentative
    }
}

public struct MeetingDocument: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var title: String
    public var date: Date
    public var durationSeconds: TimeInterval
    public var speechModel: String
    public var diarizerModel: String
    public var participants: [MeetingParticipant]
    public var turns: [MeetingTurn]
    public var trailingMarkdown: String?
    public var fileURL: URL?

    public init(
        id: UUID = UUID(),
        title: String,
        date: Date = Date(),
        durationSeconds: TimeInterval = 0,
        speechModel: String = "",
        diarizerModel: String = "",
        participants: [MeetingParticipant] = [],
        turns: [MeetingTurn] = [],
        trailingMarkdown: String? = nil,
        fileURL: URL? = nil
    ) {
        self.id = id
        self.title = title
        self.date = date
        self.durationSeconds = durationSeconds
        self.speechModel = speechModel
        self.diarizerModel = diarizerModel
        self.participants = participants
        self.turns = turns
        self.trailingMarkdown = trailingMarkdown
        self.fileURL = fileURL
    }

    public func displayName(for speaker: MeetingSpeakerID) -> String {
        if let name = participants.first(where: { $0.id == speaker })?.name,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return speaker.defaultDisplayName
    }

    public var wordCount: Int {
        turns.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public func formatTimestamp(_ seconds: TimeInterval) -> String {
        Self.formatTimestamp(seconds)
    }
}

public struct MeetingSummary: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let fileURL: URL
    public let title: String
    public let date: Date
    public let durationSeconds: TimeInterval
    public let participantCount: Int
    public let participantNames: [String]
    public let previewText: String
    public let modifiedAt: Date

    public init(
        id: UUID,
        fileURL: URL,
        title: String,
        date: Date,
        durationSeconds: TimeInterval,
        participantCount: Int,
        participantNames: [String],
        previewText: String,
        modifiedAt: Date
    ) {
        self.id = id
        self.fileURL = fileURL
        self.title = title
        self.date = date
        self.durationSeconds = durationSeconds
        self.participantCount = participantCount
        self.participantNames = participantNames
        self.previewText = previewText
        self.modifiedAt = modifiedAt
    }
}
