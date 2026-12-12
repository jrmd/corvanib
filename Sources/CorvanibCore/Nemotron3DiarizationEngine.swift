import Foundation
import FluidAudio

/// A contiguous speech span attributed to one arrival-ordered remote speaker slot.
public struct DiarizedSpan: Sendable, Equatable {
    public let speakerIndex: Int
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval

    public init(speakerIndex: Int, startSeconds: TimeInterval, endSeconds: TimeInterval) {
        self.speakerIndex = speakerIndex
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// Compact 10 ms-frame speaker probability timeline backed by 8-bit quantized probabilities.
/// At 8 speakers and 100 frames/s this holds ~2.88 MB per hour of meeting audio.
public struct DiarizationTimeline: Sendable, Equatable {
    public private(set) var frameCount: Int = 0
    public let numSpeakers: Int
    public let frameSeconds: Double

    /// Paged row-major storage (`framesPerPage * numSpeakers` bytes per page, quantized to `0...255`).
    /// Paging keeps value-type snapshots (`currentTimelineSnapshot()`) cheap: completed pages remain
    /// shared immutably across snapshots, so subsequent `append` calls only CoW the active tail page.
    private static let framesPerPage = 1000
    private var pages: [[UInt8]] = []

    public var coveredDurationSeconds: TimeInterval {
        Double(frameCount) * frameSeconds
    }

    /// Raw storage footprint in bytes.
    public var storageBytes: Int { frameCount * numSpeakers }

    public init(numSpeakers: Int = 8, frameSeconds: Double = 0.01) {
        self.numSpeakers = max(1, numSpeakers)
        self.frameSeconds = frameSeconds > 0 ? frameSeconds : 0.01
    }

    @inline(__always)
    private func byte(frame: Int, speaker: Int) -> UInt8 {
        let pageIdx = frame / Self.framesPerPage
        let offset = (frame % Self.framesPerPage) * numSpeakers + speaker
        return pages[pageIdx][offset]
    }

    /// Appends flattened `[frameCount * numSpeakers]` speaker probabilities (`0...1`) to the timeline.
    public mutating func append(probabilities: [Float], frameCount newFrames: Int) {
        guard newFrames > 0 else { return }
        let usableFrames = min(newFrames, probabilities.count / numSpeakers)
        guard usableFrames > 0 else { return }

        let pageByteCapacity = Self.framesPerPage * numSpeakers
        var srcIndex = 0
        var remainingFrames = usableFrames

        while remainingFrames > 0 {
            if pages.isEmpty || pages[pages.count - 1].count >= pageByteCapacity {
                var newPage: [UInt8] = []
                newPage.reserveCapacity(pageByteCapacity)
                pages.append(newPage)
            }
            let pageIdx = pages.count - 1
            let framesInPage = pages[pageIdx].count / numSpeakers
            let takeFrames = min(remainingFrames, Self.framesPerPage - framesInPage)
            let takeBytes = takeFrames * numSpeakers

            pages[pageIdx].reserveCapacity(pages[pageIdx].count + takeBytes)
            for _ in 0..<takeBytes {
                let p = probabilities[srcIndex]
                srcIndex += 1
                let byte: UInt8 = p.isFinite ? UInt8((min(1, max(0, p)) * 255.0).rounded()) : 0
                pages[pageIdx].append(byte)
            }
            remainingFrames -= takeFrames
        }
        frameCount += usableFrames
    }

    /// Returns the dequantized probability (`0...1`) for `speaker` at `frame`, or `0` if out of bounds.
    public func probability(frame: Int, speaker: Int) -> Float {
        guard frame >= 0, frame < frameCount, speaker >= 0, speaker < numSpeakers else { return 0 }
        return Float(byte(frame: frame, speaker: speaker)) / 255.0
    }

    /// Returns the speaker slot with the highest mean probability over `[startSeconds, endSeconds]`
    /// if that mean meets `threshold`, otherwise `nil`.
    public func dominantSpeaker(
        from startSeconds: TimeInterval,
        to endSeconds: TimeInterval,
        threshold: Float = 0.35
    ) -> Int? {
        guard let range = frameRange(from: startSeconds, to: endSeconds) else { return nil }
        let spanFrames = range.count
        var sums = [Int](repeating: 0, count: numSpeakers)

        var frame = range.lowerBound
        while frame < range.upperBound {
            let pageIdx = frame / Self.framesPerPage
            let page = pages[pageIdx]
            let pageStartFrame = pageIdx * Self.framesPerPage
            let pageEnd = min(range.upperBound, pageStartFrame + Self.framesPerPage)
            var base = (frame - pageStartFrame) * numSpeakers
            while frame < pageEnd {
                for spk in 0..<numSpeakers {
                    sums[spk] += Int(page[base + spk])
                }
                base += numSpeakers
                frame += 1
            }
        }

        let scale = Float(spanFrames) * 255.0
        var bestSpeaker: Int?
        var bestMean: Float = -1
        for spk in 0..<numSpeakers {
            let mean = Float(sums[spk]) / scale
            if mean > bestMean {
                bestMean = mean
                bestSpeaker = spk
            }
        }
        guard let bestSpeaker, bestMean >= threshold else { return nil }
        return bestSpeaker
    }

    /// Returns the nearest active speaker slot within `±maxDistance` seconds of `seconds` whose frame
    /// probability meets `threshold`, breaking distance ties by higher probability.
    public func nearestSpeaker(
        around seconds: TimeInterval,
        maxDistance: TimeInterval = 0.5,
        threshold: Float = 0.35
    ) -> Int? {
        guard frameCount > 0, maxDistance >= 0 else { return nil }
        let minFrame = max(0, Int(floor(((seconds - maxDistance) / frameSeconds) + 1e-9)))
        let maxFrame = min(frameCount - 1, Int(ceil(((seconds + maxDistance) / frameSeconds) - 1e-9)))
        guard minFrame <= maxFrame else { return nil }

        var bestDistance = TimeInterval.greatestFiniteMagnitude
        var bestProb: Float = -1
        var bestSpeaker: Int?

        for frame in minFrame...maxFrame {
            let fStart = Double(frame) * frameSeconds
            let fEnd = fStart + frameSeconds
            let dist: TimeInterval
            if seconds < fStart {
                dist = fStart - seconds
            } else if seconds > fEnd {
                dist = seconds - fEnd
            } else {
                dist = 0
            }
            guard dist <= maxDistance + 1e-9 else { continue }

            let page = pages[frame / Self.framesPerPage]
            let base = (frame % Self.framesPerPage) * numSpeakers
            var frameBestProb: Float = -1
            var frameBestSpeaker: Int?
            for spk in 0..<numSpeakers {
                let prob = Float(page[base + spk]) / 255.0
                if prob >= threshold && prob > frameBestProb {
                    frameBestProb = prob
                    frameBestSpeaker = spk
                }
            }
            guard let candidate = frameBestSpeaker else { continue }
            if dist < bestDistance - 1e-9 || (abs(dist - bestDistance) <= 1e-9 && frameBestProb > bestProb) {
                bestDistance = dist
                bestProb = frameBestProb
                bestSpeaker = candidate
            }
        }
        return bestSpeaker
    }

    /// Extracts merged contiguous speaker spans inside `[startSeconds, endSeconds]`.
    /// Intra-speaker gaps `<= mergeGapSeconds` are bridged before filtering spans shorter than `minDurationSeconds`.
    public func segments(
        from startSeconds: TimeInterval,
        to endSeconds: TimeInterval,
        threshold: Float = 0.45,
        minDurationSeconds: TimeInterval = 0.25,
        mergeGapSeconds: TimeInterval = 0.4
    ) -> [DiarizedSpan] {
        guard let range = frameRange(from: startSeconds, to: endSeconds) else { return [] }
        let lo = range.lowerBound
        let hi = range.upperBound

        var spans: [DiarizedSpan] = []
        for spk in 0..<numSpeakers {
            var rawRuns: [(start: Int, end: Int)] = []
            var runStart: Int?
            for frame in lo...hi {
                let active = frame < hi && (Float(byte(frame: frame, speaker: spk)) / 255.0) >= threshold
                if active, runStart == nil {
                    runStart = frame
                } else if !active, let start = runStart {
                    rawRuns.append((start: start, end: frame))
                    runStart = nil
                }
            }
            guard !rawRuns.isEmpty else { continue }

            var merged: [(start: Int, end: Int)] = [rawRuns[0]]
            for run in rawRuns.dropFirst() {
                let gapSeconds = Double(run.start - merged[merged.count - 1].end) * frameSeconds
                if gapSeconds <= mergeGapSeconds + 1e-9 {
                    merged[merged.count - 1].end = run.end
                } else {
                    merged.append(run)
                }
            }

            for run in merged {
                let duration = Double(run.end - run.start) * frameSeconds
                if duration >= minDurationSeconds - 1e-9 {
                    spans.append(DiarizedSpan(
                        speakerIndex: spk,
                        startSeconds: Double(run.start) * frameSeconds,
                        endSeconds: Double(run.end) * frameSeconds
                    ))
                }
            }
        }

        return spans.sorted {
            if $0.startSeconds != $1.startSeconds { return $0.startSeconds < $1.startSeconds }
            if $0.endSeconds != $1.endSeconds { return $0.endSeconds < $1.endSeconds }
            return $0.speakerIndex < $1.speakerIndex
        }
    }

    private func frameRange(from startSeconds: TimeInterval, to endSeconds: TimeInterval) -> Range<Int>? {
        guard frameCount > 0, endSeconds >= startSeconds else { return nil }
        let rawStart = Int(floor((startSeconds / frameSeconds) + 1e-9))
        let rawEnd = endSeconds > startSeconds
            ? Int(ceil((endSeconds / frameSeconds) - 1e-9))
            : rawStart + 1
        guard rawStart < frameCount, rawEnd > 0 else { return nil }
        let lo = max(0, rawStart)
        let hi = min(frameCount, max(lo, rawEnd))
        guard lo < hi else { return nil }
        return lo..<hi
    }
}

/// Actor wrapping FluidAudio's streaming `Nemotron3Models` and `Nemotron3Diarizer` for remote meeting audio.
public actor Nemotron3DiarizationEngine {
    private var config: Nemotron3Config?
    private var models: Nemotron3Models?
    private var diarizer: Nemotron3Diarizer?
    private var timeline = DiarizationTimeline()
    private var streamFinished = false
    /// Bumped on `unload()` or config change so an in-flight `prepare()` cannot install a stale model.
    private var loadGeneration = 0

    public init() {}

    public var isLoaded: Bool {
        diarizer != nil && models != nil
    }

    public var activeConfig: Nemotron3Config? { config }

    /// Downloads (if needed) and loads the requested Nemotron 3 diarization preset into Core ML.
    public func prepare(
        config: Nemotron3Config,
        cacheDirectory: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if let existing = self.config,
           isLoaded,
           existing.modelFileName == config.modelFileName,
           existing.splitGraph == config.splitGraph {
            progress?(1.0)
            return
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        let began = Date()
        DiagnosticLog.log(.models, "nemotron3 prepare begin · preset \(config.modelFileName) (split: \(config.splitGraph)) · \(DiagnosticLog.memory())")

        let handler: ProgressHandler? = progress.map { callback in
            { @Sendable downloadProgress in
                callback(downloadProgress.fractionCompleted)
            }
        }

        let loadedModels = try await Nemotron3Models.loadFromHuggingFace(
            config: config,
            cacheDirectory: cacheDirectory,
            progressHandler: handler
        )
        try Task.checkCancellation()
        guard generation == loadGeneration else {
            throw CancellationError()
        }

        let createdDiarizer = Nemotron3Diarizer(config: config, models: loadedModels)
        self.config = config
        self.models = loadedModels
        self.diarizer = createdDiarizer
        self.timeline = DiarizationTimeline(
            numSpeakers: config.numSpeakers,
            frameSeconds: Double(config.outputFrameSeconds)
        )
        self.streamFinished = false

        let elapsed = String(format: "%.1f", Date().timeIntervalSince(began))
        DiagnosticLog.log(.models, "nemotron3 ready after \(elapsed) s · \(DiagnosticLog.memory())")
    }

    /// Resets streaming state and clears the accumulated diarization timeline for a new meeting.
    public func startSession() {
        diarizer?.reset()
        timeline = DiarizationTimeline(
            numSpeakers: config?.numSpeakers ?? 8,
            frameSeconds: Double(config?.outputFrameSeconds ?? 0.01)
        )
        streamFinished = false
        DiagnosticLog.log(.pipeline, "nemotron3 session started")
    }

    /// Feeds 16 kHz mono remote audio samples, runs any completed Nemotron 3 chunks, and returns total covered duration.
    @discardableResult
    public func appendRemoteAudio(_ samples: [Float]) throws -> TimeInterval {
        guard let diarizer else {
            throw Nemotron3Error.invalidState("Nemotron 3 diarizer is not loaded.")
        }
        guard !streamFinished else {
            throw Nemotron3Error.invalidState("Nemotron 3 session already finished; call startSession() first.")
        }
        guard !samples.isEmpty else {
            return timeline.coveredDurationSeconds
        }

        diarizer.appendAudio(samples)
        let results = try diarizer.processBufferedAudio()
        for chunk in results {
            timeline.append(probabilities: chunk.probabilities, frameCount: chunk.frameCount)
        }
        return timeline.coveredDurationSeconds
    }

    /// Flushes the remaining lookahead tail and returns the final diarization timeline.
    public func finishSession() throws -> DiarizationTimeline {
        guard let diarizer else {
            throw Nemotron3Error.invalidState("Nemotron 3 diarizer is not loaded.")
        }
        if !streamFinished {
            streamFinished = true
            let tailResults = try diarizer.finishStream()
            for chunk in tailResults {
                timeline.append(probabilities: chunk.probabilities, frameCount: chunk.frameCount)
            }
            DiagnosticLog.log(.pipeline, "nemotron3 session finished · \(timeline.frameCount) frames (\(String(format: "%.1f", timeline.coveredDurationSeconds)) s) · \(timeline.storageBytes) bytes")
        }
        return timeline
    }

    /// Returns a value-type snapshot of the speaker timeline decoded so far.
    public func currentTimelineSnapshot() -> DiarizationTimeline {
        timeline
    }

    /// Releases the accumulated speaker timeline once the caller has finished aligning a meeting.
    public func clearTimeline() {
        timeline = DiarizationTimeline(numSpeakers: timeline.numSpeakers, frameSeconds: timeline.frameSeconds)
    }

    /// Releases loaded Core ML models, streaming state, and timeline storage.
    public func unload() {
        loadGeneration &+= 1
        diarizer = nil
        models = nil
        config = nil
        streamFinished = false
        timeline = DiarizationTimeline()
        DiagnosticLog.log(.models, "nemotron3 unloaded · \(DiagnosticLog.memory())")
    }
}
