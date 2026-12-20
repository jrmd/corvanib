import Foundation

/// Lightweight speaker attribution produced by `SpeakerAligner`, mapping 1:1 onto meeting transcript turns.
public enum AlignedSpeaker: Hashable, Sendable {
    case you
    case remote(Int)
    case pendingRemote
}

/// A single speaker-attributed transcript turn produced by alignment or turn coalescing.
public struct AlignedTurn: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let speaker: AlignedSpeaker
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval
    public let text: String
    public let isTentative: Bool

    public init(
        id: UUID = UUID(),
        speaker: AlignedSpeaker,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        text: String,
        isTentative: Bool = false
    ) {
        self.id = id
        self.speaker = speaker
        self.startSeconds = startSeconds
        self.endSeconds = max(startSeconds, endSeconds)
        self.text = text
        self.isTentative = isTentative
    }
}

/// A remote transcription chunk waiting for Nemotron 3's lookahead window to cover `chunkEndSeconds`.
public struct PendingRemoteChunk: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let chunkStartSeconds: TimeInterval
    public let chunkEndSeconds: TimeInterval
    public let text: String
    public let words: [TimedWord]

    public init(
        id: UUID = UUID(),
        chunkStartSeconds: TimeInterval,
        chunkEndSeconds: TimeInterval,
        text: String,
        words: [TimedWord] = []
    ) {
        self.id = id
        self.chunkStartSeconds = chunkStartSeconds
        self.chunkEndSeconds = max(chunkStartSeconds, chunkEndSeconds)
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.words = words
    }

    /// Live tentative turn displayed until diarization catches up to `chunkEndSeconds`.
    public var tentativeTurn: AlignedTurn {
        AlignedTurn(
            id: id,
            speaker: .pendingRemote,
            startSeconds: chunkStartSeconds,
            endSeconds: chunkEndSeconds,
            text: text,
            isTentative: true
        )
    }
}

/// Output of retroactively resolving pending remote chunks against a `DiarizationTimeline`.
public struct RemoteResolutionResult: Equatable, Sendable {
    public let resolvedTurns: [AlignedTurn]
    public let remainingPending: [PendingRemoteChunk]

    public var tentativeTurns: [AlignedTurn] {
        remainingPending.map(\.tentativeTurn)
    }

    public init(resolvedTurns: [AlignedTurn], remainingPending: [PendingRemoteChunk]) {
        self.resolvedTurns = resolvedTurns
        self.remainingPending = remainingPending
    }
}

/// Pure-Swift word-to-speaker alignment, hysteresis smoothing, retroactive remote resolution, and turn coalescing.
public enum SpeakerAligner {
    /// Aligns chunk-relative timed words against `timeline`, smoothing interior speaker blips shorter than
    /// `hysteresisMinWords`, and splits multi-speaker chunks cleanly at word boundaries.
    public static func alignWords(
        _ words: [TimedWord],
        chunkStartSeconds: TimeInterval,
        timeline: DiarizationTimeline,
        hysteresisMinWords: Int = 2,
        threshold: Float = 0.35,
        fallbackMaxDistance: TimeInterval = 0.5,
        lastKnownSpeaker: Int? = nil
    ) -> [AlignedTurn] {
        let nonEmptyWords = words.compactMap { entry -> TimedWord? in
            let trimmed = entry.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return TimedWord(word: trimmed, startTime: entry.startTime, endTime: max(entry.startTime, entry.endTime))
        }
        guard !nonEmptyWords.isEmpty else { return [] }

        var assigned = [Int?](repeating: nil, count: nonEmptyWords.count)
        var lastActive = lastKnownSpeaker

        for (index, word) in nonEmptyWords.enumerated() {
            let absStart = chunkStartSeconds + word.startTime
            let absEnd = chunkStartSeconds + word.endTime
            if let dominant = timeline.dominantSpeaker(from: absStart, to: absEnd, threshold: threshold) {
                assigned[index] = dominant
                lastActive = dominant
            } else if let nearest = timeline.nearestSpeaker(
                around: (absStart + absEnd) * 0.5,
                maxDistance: fallbackMaxDistance,
                threshold: threshold
            ) {
                assigned[index] = nearest
                lastActive = nearest
            } else if let lastActive {
                assigned[index] = lastActive
            }
        }

        // Backfill leading unresolved words with the first speaker resolved later in the chunk, or slot 0.
        let fallbackSpeaker = assigned.compactMap { $0 }.first ?? lastKnownSpeaker ?? 0
        var resolved = assigned.map { $0 ?? fallbackSpeaker }

        if hysteresisMinWords > 1 {
            resolved = smoothHysteresis(resolved, minWords: hysteresisMinWords)
        }

        var turns: [AlignedTurn] = []
        var runStart = 0
        while runStart < nonEmptyWords.count {
            let speaker = resolved[runStart]
            var runEnd = runStart + 1
            while runEnd < nonEmptyWords.count && resolved[runEnd] == speaker {
                runEnd += 1
            }
            let slice = nonEmptyWords[runStart..<runEnd]
            let text = TranscriptStitcher.join(slice.map(\.word))
            if !text.isEmpty, let first = slice.first, let last = slice.last {
                turns.append(AlignedTurn(
                    speaker: .remote(speaker),
                    startSeconds: chunkStartSeconds + first.startTime,
                    endSeconds: chunkStartSeconds + max(first.startTime, last.endTime),
                    text: text,
                    isTentative: false
                ))
            }
            runStart = runEnd
        }
        return turns
    }

    /// Attributes a text-only chunk (such as Cohere output without word timings) to its dominant speaker over `[startSeconds, endSeconds]`.
    public static func alignText(
        _ text: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        timeline: DiarizationTimeline,
        threshold: Float = 0.35,
        fallbackMaxDistance: TimeInterval = 0.5,
        lastKnownSpeaker: Int? = nil
    ) -> AlignedTurn? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clampedEnd = max(startSeconds, endSeconds)
        let speaker = timeline.dominantSpeaker(from: startSeconds, to: clampedEnd, threshold: threshold)
            ?? timeline.nearestSpeaker(around: (startSeconds + clampedEnd) * 0.5, maxDistance: fallbackMaxDistance, threshold: threshold)
            ?? lastKnownSpeaker
            ?? 0
        return AlignedTurn(
            speaker: .remote(speaker),
            startSeconds: startSeconds,
            endSeconds: clampedEnd,
            text: trimmed,
            isTentative: false
        )
    }

    /// Retroactively resolves pending remote chunks once `timeline.coveredDurationSeconds` covers `chunkEndSeconds`
    /// (or all remaining chunks when `forceFinalize` is true at meeting stop).
    public static func resolveReadyChunks(
        _ pending: [PendingRemoteChunk],
        timeline: DiarizationTimeline,
        forceFinalize: Bool = false,
        hysteresisMinWords: Int = 2,
        threshold: Float = 0.35,
        fallbackMaxDistance: TimeInterval = 0.5,
        lastKnownSpeaker: Int? = nil
    ) -> RemoteResolutionResult {
        guard !pending.isEmpty else {
            return RemoteResolutionResult(resolvedTurns: [], remainingPending: [])
        }
        let ordered = pending.sorted { $0.chunkStartSeconds < $1.chunkStartSeconds }
        var resolvedTurns: [AlignedTurn] = []
        var remaining: [PendingRemoteChunk] = []
        var runningSpeaker = lastKnownSpeaker

        for chunk in ordered {
            let hasWords = chunk.words.contains { !$0.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let hasText = !chunk.text.isEmpty
            guard hasWords || hasText else { continue }

            let isCovered = forceFinalize || (timeline.coveredDurationSeconds + 1e-9 >= chunk.chunkEndSeconds)
            guard isCovered else {
                remaining.append(chunk)
                continue
            }

            if hasWords {
                let turns = alignWords(
                    chunk.words,
                    chunkStartSeconds: chunk.chunkStartSeconds,
                    timeline: timeline,
                    hysteresisMinWords: hysteresisMinWords,
                    threshold: threshold,
                    fallbackMaxDistance: fallbackMaxDistance,
                    lastKnownSpeaker: runningSpeaker
                )
                resolvedTurns.append(contentsOf: turns)
                if case .remote(let spk) = turns.last?.speaker {
                    runningSpeaker = spk
                }
            } else if let turn = alignText(
                chunk.text,
                startSeconds: chunk.chunkStartSeconds,
                endSeconds: chunk.chunkEndSeconds,
                timeline: timeline,
                threshold: threshold,
                fallbackMaxDistance: fallbackMaxDistance,
                lastKnownSpeaker: runningSpeaker
            ) {
                resolvedTurns.append(turn)
                if case .remote(let spk) = turn.speaker {
                    runningSpeaker = spk
                }
            }
        }

        return RemoteResolutionResult(resolvedTurns: resolvedTurns, remainingPending: remaining)
    }

    /// Chronologically orders turns by `startSeconds` and merges adjacent finalized turns from the same speaker
    /// separated by `<= maxGapSeconds` (with no intervening speaker) into paragraphs via `TranscriptStitcher.append`.
    public static func mergeTurns(
        _ turns: [AlignedTurn],
        maxGapSeconds: TimeInterval = 4.0
    ) -> [AlignedTurn] {
        let nonEmpty = turns.compactMap { turn -> AlignedTurn? in
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard trimmed != turn.text else { return turn }
            return AlignedTurn(
                id: turn.id,
                speaker: turn.speaker,
                startSeconds: turn.startSeconds,
                endSeconds: turn.endSeconds,
                text: trimmed,
                isTentative: turn.isTentative
            )
        }
        guard !nonEmpty.isEmpty else { return [] }

        let sorted = nonEmpty.sorted { $0.startSeconds < $1.startSeconds }
        var merged: [AlignedTurn] = []
        merged.reserveCapacity(sorted.count)

        for turn in sorted {
            if let last = merged.last,
               !last.isTentative,
               !turn.isTentative,
               last.speaker == turn.speaker,
               last.speaker != .pendingRemote,
               (turn.startSeconds - last.endSeconds) <= maxGapSeconds + 1e-9 {
                let combinedText = TranscriptStitcher.append(turn.text, to: last.text)
                merged[merged.count - 1] = AlignedTurn(
                    id: last.id,
                    speaker: last.speaker,
                    startSeconds: min(last.startSeconds, turn.startSeconds),
                    endSeconds: max(last.endSeconds, turn.endSeconds),
                    text: combinedText,
                    isTentative: false
                )
            } else {
                merged.append(turn)
            }
        }
        return merged
    }

    /// Eliminates interior speaker runs shorter than `minWords` (e.g. single-word flicker sandwiched between
    /// the same speaker or transient boundary blips) while preserving genuine edge turns.
    private static func smoothHysteresis(_ speakers: [Int], minWords: Int) -> [Int] {
        guard speakers.count >= 3, minWords > 1 else { return speakers }

        struct Run {
            var speaker: Int
            var count: Int
        }

        func buildRuns(_ values: [Int]) -> [Run] {
            var runs: [Run] = []
            for value in values {
                if let last = runs.last, last.speaker == value {
                    runs[runs.count - 1].count += 1
                } else {
                    runs.append(Run(speaker: value, count: 1))
                }
            }
            return runs
        }

        func coalesce(_ runs: [Run]) -> [Run] {
            var out: [Run] = []
            for run in runs {
                if let last = out.last, last.speaker == run.speaker {
                    out[out.count - 1].count += run.count
                } else {
                    out.append(run)
                }
            }
            return out
        }

        var runs = buildRuns(speakers)
        var changed = true
        while changed && runs.count >= 3 {
            changed = false
            var i = 1
            while i < runs.count - 1 {
                if runs[i].count < minWords {
                    // Absorb interior short blip into preceding speaker (which equals following speaker for sandwiched blips).
                    runs[i].speaker = runs[i - 1].speaker
                    changed = true
                    runs = coalesce(runs)
                    break
                }
                i += 1
            }
        }

        var output: [Int] = []
        output.reserveCapacity(speakers.count)
        for run in runs {
            output.append(contentsOf: repeatElement(run.speaker, count: run.count))
        }
        return output
    }
}
