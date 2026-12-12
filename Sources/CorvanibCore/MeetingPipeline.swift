#if os(macOS)
import Foundation

/// Lifecycle state of an on-device Murder Mode meeting session.
public enum MeetingState: Sendable, Equatable {
    case idle
    case preparing
    case recording
    case paused
    case finalizing
    case error(String)
}

/// Non-fatal runtime alerts surfaced during an active meeting recording.
public enum MeetingAlert: Sendable, Equatable {
    /// Core Audio Process Tap delivered unbroken exact digital silence (>8 s), typical of silent macOS TCC denial.
    case systemAudioSilent
    /// Any previously raised alert has resolved or the session ended.
    case cleared
}

/// Immutable live snapshot of an in-progress meeting, combining finalized and tentative turns chronologically.
public struct MeetingLiveSnapshot: Sendable, Equatable {
    public let documentID: UUID
    public let title: String
    public let startedAt: Date
    public let elapsedSeconds: TimeInterval
    public let participants: [MeetingParticipant]
    public let turns: [MeetingTurn]
    public let draftFileURL: URL?

    public init(
        documentID: UUID,
        title: String,
        startedAt: Date,
        elapsedSeconds: TimeInterval,
        participants: [MeetingParticipant],
        turns: [MeetingTurn],
        draftFileURL: URL? = nil
    ) {
        self.documentID = documentID
        self.title = title
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.participants = participants
        self.turns = turns
        self.draftFileURL = draftFileURL
    }
}

/// Speech-transcription dependency for `MeetingPipeline`, backed by `DictationPipeline` in production
/// and injectable fakes in unit tests.
public protocol MeetingTranscribing: Sendable {
    var isSpeechLoaded: Bool { get async }
    var activeSpeechModel: SpeechModel { get async }
    func prepareSpeech() async throws
    func setExternalBusy(_ busy: Bool) async
    func transcribeForMeeting(_ samples: [Float]) async throws -> TimedTranscription
}

extension DictationPipeline: MeetingTranscribing {
    public func prepareSpeech() async throws {
        if !isSpeechLoaded {
            try await prepare()
        }
    }
}

/// Closure-backed `MeetingTranscribing` adapter for lightweight tests or custom speech backends.
public struct ClosureMeetingTranscriber: MeetingTranscribing {
    private let speechLoadedHandler: @Sendable () async -> Bool
    private let activeModelHandler: @Sendable () async -> SpeechModel
    private let prepareHandler: @Sendable () async throws -> Void
    private let externalBusyHandler: @Sendable (Bool) async -> Void
    private let transcribeHandler: @Sendable ([Float]) async throws -> TimedTranscription

    public init(
        speechModel: SpeechModel = .parakeetV3,
        isSpeechLoaded: @escaping @Sendable () async -> Bool = { true },
        prepareSpeech: @escaping @Sendable () async throws -> Void = {},
        setExternalBusy: @escaping @Sendable (Bool) async -> Void = { _ in },
        transcribe: @escaping @Sendable ([Float]) async throws -> TimedTranscription
    ) {
        self.speechLoadedHandler = isSpeechLoaded
        self.activeModelHandler = { speechModel }
        self.prepareHandler = prepareSpeech
        self.externalBusyHandler = setExternalBusy
        self.transcribeHandler = transcribe
    }

    public var isSpeechLoaded: Bool {
        get async { await speechLoadedHandler() }
    }

    public var activeSpeechModel: SpeechModel {
        get async { await activeModelHandler() }
    }

    public func prepareSpeech() async throws {
        try await prepareHandler()
    }

    public func setExternalBusy(_ busy: Bool) async {
        await externalBusyHandler(busy)
    }

    public func transcribeForMeeting(_ samples: [Float]) async throws -> TimedTranscription {
        try await transcribeHandler(samples)
    }
}

/// Speaker-diarization dependency for `MeetingPipeline`, backed by `Nemotron3DiarizationEngine` in production.
public protocol MeetingDiarizing: Sendable {
    var isLoaded: Bool { get async }
    func prepare(model: DiarizationModel, progress: (@Sendable (Double) -> Void)?) async throws
    func startSession() async
    @discardableResult
    func appendRemoteAudio(_ samples: [Float]) async throws -> TimeInterval
    func finishSession() async throws -> DiarizationTimeline
    func currentTimelineSnapshot() async -> DiarizationTimeline
    func unload() async
}

extension Nemotron3DiarizationEngine: MeetingDiarizing {
    public func prepare(model: DiarizationModel, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await prepare(config: model.nemotronConfig, cacheDirectory: nil, progress: progress)
    }
}

/// Dual-stream audio-capture dependency for `MeetingPipeline`, backed by `MeetingAudioCapture` in production.
@available(macOS 14.2, *)
public protocol MeetingAudioCapturing: AnyObject, Sendable {
    var elapsedSeconds: TimeInterval { get }
    func start(
        preferredMicUID: String?,
        voiceIsolation: Bool,
        scratchDirectory: URL?,
        onMicChunk: @escaping MeetingAudioCapture.ChunkHandler,
        onRemoteChunk: @escaping MeetingAudioCapture.ChunkHandler,
        onLevels: MeetingAudioCapture.LevelsHandler?,
        onSilentTap: MeetingAudioCapture.SilentTapHandler?
    ) async throws
    func pause()
    func resume()
    func setMicMuted(_ muted: Bool)
    @discardableResult
    func stop() async -> TimeInterval
    func deleteScratch() throws
}

@available(macOS 14.2, *)
extension MeetingAudioCapture: MeetingAudioCapturing {}

/// Coordinates dual-stream capture, responsive VAD chunking, Nemotron 3 streaming diarization,
/// shared on-device ASR, echo deduplication, periodic crash-safe Markdown drafts, and atomic final save.
@available(macOS 14.2, *)
public actor MeetingPipeline {
    /// Meeting-tuned VAD chunker configuration so live transcript lines appear responsively.
    public static let defaultChunkerConfig = StreamingChunker.Config(
        minChunkDuration: 2.5,
        pauseDuration: 0.9,
        longPauseDuration: 2.2,
        softSplitStartDuration: 12.0,
        softPauseDuration: 0.45,
        maxChunkDuration: 18.0
    )

    public nonisolated let store: MeetingStore
    public nonisolated let dictionary: DictionaryStore?
    public nonisolated let dictationPipeline: DictationPipeline?

    private let transcriber: any MeetingTranscribing
    private let diarizer: any MeetingDiarizing
    private let captureFactory: @Sendable () -> any MeetingAudioCapturing
    private let scratchBaseDirectory: URL?
    private let draftCheckpointInterval: TimeInterval
    private let chunkerConfig: StreamingChunker.Config

    private let stateEvents = Broadcast<MeetingState>(.idle)
    private let levelEvents = Broadcast<MeetingAudioLevels>(.zero)
    private let snapshotEvents = Broadcast<MeetingLiveSnapshot>()
    private let alertEvents = Broadcast<MeetingAlert>(.cleared)

    public private(set) var currentState: MeetingState = .idle
    public private(set) var currentSnapshot: MeetingLiveSnapshot?
    public private(set) var activeDiarizationModel: DiarizationModel?
    public private(set) var isMicMuted = false

    private var sessionGeneration = 0
    private var externalBusyAcquired = false
    private var activeSession: ActiveSession?

    public init(
        dictationPipeline: DictationPipeline,
        store: MeetingStore = MeetingStore(),
        dictionary: DictionaryStore? = nil,
        diarizer: Nemotron3DiarizationEngine = Nemotron3DiarizationEngine()
    ) {
        self.dictationPipeline = dictationPipeline
        self.transcriber = dictationPipeline
        self.store = store
        self.dictionary = dictionary
        self.diarizer = diarizer
        self.captureFactory = { MeetingAudioCapture() }
        self.scratchBaseDirectory = nil
        self.draftCheckpointInterval = 15.0
        self.chunkerConfig = Self.defaultChunkerConfig
    }

    public init(
        transcriber: any MeetingTranscribing,
        store: MeetingStore = MeetingStore(),
        dictionary: DictionaryStore? = nil,
        diarizer: any MeetingDiarizing = Nemotron3DiarizationEngine(),
        captureFactory: @escaping @Sendable () -> any MeetingAudioCapturing = { MeetingAudioCapture() },
        scratchBaseDirectory: URL? = nil,
        draftCheckpointInterval: TimeInterval = 15.0,
        chunkerConfig: StreamingChunker.Config = MeetingPipeline.defaultChunkerConfig
    ) {
        self.dictationPipeline = transcriber as? DictationPipeline
        self.transcriber = transcriber
        self.store = store
        self.dictionary = dictionary
        self.diarizer = diarizer
        self.captureFactory = captureFactory
        self.scratchBaseDirectory = scratchBaseDirectory
        self.draftCheckpointInterval = max(0.05, draftCheckpointInterval)
        self.chunkerConfig = chunkerConfig
    }

    // MARK: - Event Streams

    public var state: AsyncStream<MeetingState> { stateEvents.stream() }
    public var levels: AsyncStream<MeetingAudioLevels> { levelEvents.stream() }
    public var snapshot: AsyncStream<MeetingLiveSnapshot> { snapshotEvents.stream() }
    public var alerts: AsyncStream<MeetingAlert> { alertEvents.stream() }

    // MARK: - Diarization Model Management

    public var isDiarizerLoaded: Bool {
        get async { await diarizer.isLoaded }
    }

    public func prepareDiarizer(
        model: DiarizationModel,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if await diarizer.isLoaded, activeDiarizationModel == model {
            progress?(1.0)
            return
        }
        DiagnosticLog.log(.meeting, "preparing diarizer preset=\(model.rawValue) · \(DiagnosticLog.memory())")
        try await diarizer.prepare(model: model, progress: progress)
        activeDiarizationModel = model
        DiagnosticLog.log(.meeting, "diarizer ready preset=\(model.rawValue) · \(DiagnosticLog.memory())")
    }

    public func unloadDiarizer() async {
        await diarizer.unload()
        activeDiarizationModel = nil
        DiagnosticLog.log(.meeting, "diarizer unloaded · \(DiagnosticLog.memory())")
    }

    // MARK: - Session Lifecycle

    public static func defaultTitle(
        for date: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMM d, j:mm")
        return "Meeting · \(formatter.string(from: date))"
    }

    public func start(
        title: String? = nil,
        diarizationModel: DiarizationModel = .nemotron3Fast32,
        preferredMicUID: String? = nil,
        voiceIsolation: Bool = false,
        fuzzyDictionaryMatching: Bool = true
    ) async throws -> MeetingLiveSnapshot {
        guard currentState == .idle || isErrorState else {
            throw DictationError(.busy, "A meeting recording is already in progress.")
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        setState(.preparing)
        await acquireExternalBusy()

        do {
            if !(await transcriber.isSpeechLoaded) {
                try await transcriber.prepareSpeech()
            }
            try ensureGeneration(generation)

            if !(await diarizer.isLoaded) || activeDiarizationModel != diarizationModel {
                try await diarizer.prepare(model: diarizationModel, progress: nil)
                activeDiarizationModel = diarizationModel
            }
            try ensureGeneration(generation)

            let speechModel = await transcriber.activeSpeechModel
            await diarizer.startSession()
            try ensureGeneration(generation)

            let documentID = UUID()
            let startedAt = Date()
            let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedTitle = trimmedTitle.isEmpty ? Self.defaultTitle(for: startedAt) : trimmedTitle

            let baseScratch = scratchBaseDirectory ?? AppStorage.shared.meetingScratchDirectory()
            let sessionScratch = baseScratch.appendingPathComponent(documentID.uuidString, isDirectory: true)

            var intakeContinuation: AsyncStream<IntakeEvent>.Continuation!
            let intakeStream = AsyncStream<IntakeEvent> { continuation in
                intakeContinuation = continuation
            }

            var asrContinuation: AsyncStream<ASRJob>.Continuation!
            let asrStream = AsyncStream<ASRJob> { continuation in
                asrContinuation = continuation
            }

            let capture = captureFactory()
            let session = ActiveSession(
                generation: generation,
                documentID: documentID,
                title: resolvedTitle,
                startedAt: startedAt,
                speechModelName: speechModel.shortName,
                diarizerModelName: diarizationModel.shortName,
                isCohereModel: speechModel.isCohere,
                fuzzyDictionaryMatching: fuzzyDictionaryMatching,
                capture: capture,
                scratchDirectory: sessionScratch,
                intakeContinuation: intakeContinuation,
                asrContinuation: asrContinuation
            )
            activeSession = session
            isMicMuted = false
            alertEvents.send(.cleared)
            levelEvents.send(.zero)

            let localChunkerConfig = chunkerConfig
            let localDiarizer = diarizer
            let localTranscriber = transcriber
            let isCohere = speechModel.isCohere

            let intakeTask = Task { [weak self] in
                await Self.runIntakeLoop(
                    stream: intakeStream,
                    chunkerConfig: localChunkerConfig,
                    diarizer: localDiarizer,
                    asrContinuation: asrContinuation,
                    pipeline: self,
                    generation: generation
                )
            }
            let asrTask = Task { [weak self] in
                await Self.runASRLoop(
                    stream: asrStream,
                    transcriber: localTranscriber,
                    isCohere: isCohere,
                    pipeline: self,
                    generation: generation
                )
            }
            let checkpointInterval = draftCheckpointInterval
            let checkpointTask = Task { [weak self] in
                let nanos = UInt64(max(0.05, checkpointInterval) * 1_000_000_000)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: nanos)
                    guard !Task.isCancelled, let self else { break }
                    await self.saveDraftCheckpointIfNeeded(generation: generation)
                }
            }

            session.intakeTask = intakeTask
            session.asrTask = asrTask
            session.checkpointTask = checkpointTask

            let levelBroadcaster = levelEvents
            let capturedIntake = intakeContinuation!
            let silentFlag = AtomicFlag()
            let alertBroadcaster = alertEvents

            try await capture.start(
                preferredMicUID: preferredMicUID,
                voiceIsolation: voiceIsolation,
                scratchDirectory: sessionScratch,
                onMicChunk: { chunk in
                    capturedIntake.yield(.mic(chunk))
                },
                onRemoteChunk: { chunk in
                    if chunk.rms > 0, silentFlag.clearIfSet() {
                        alertBroadcaster.send(.cleared)
                    }
                    capturedIntake.yield(.remote(chunk))
                },
                onLevels: { levels in
                    levelBroadcaster.send(levels)
                },
                onSilentTap: {
                    if silentFlag.setIfClear() {
                        DiagnosticLog.log(.meeting, "system audio silent alert raised")
                        alertBroadcaster.send(.systemAudioSilent)
                    }
                }
            )

            do {
                try ensureGeneration(generation)
            } catch {
                _ = await capture.stop()
                intakeContinuation.finish()
                asrContinuation.finish()
                intakeTask.cancel()
                asrTask.cancel()
                checkpointTask.cancel()
                try? capture.deleteScratch()
                Self.removeDirectoryQuietly(sessionScratch)
                throw error
            }

            setState(.recording)
            let initialSnapshot = buildSnapshot(for: session)
            currentSnapshot = initialSnapshot
            snapshotEvents.send(initialSnapshot)
            DiagnosticLog.log(
                .meeting,
                "meeting started · speech=\(speechModel.rawValue) · diarizer=\(diarizationModel.rawValue) · \(DiagnosticLog.memory())"
            )
            return initialSnapshot
        } catch let error as CancellationError {
            if generation == sessionGeneration {
                await tearDownFailedStart(generation: generation)
                setState(.idle)
            }
            throw error
        } catch {
            if generation == sessionGeneration {
                DiagnosticLog.log(.meeting, "meeting start failed: \(DiagnosticLog.describe(error))")
                await tearDownFailedStart(generation: generation)
                if Task.isCancelled {
                    setState(.idle)
                    throw CancellationError()
                }
                setState(.error(error.localizedDescription))
            }
            throw error
        }
    }

    public func updateTitle(_ newTitle: String) {
        guard let session = activeSession else { return }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "Untitled Meeting" : trimmed
        guard resolved != session.title else { return }
        session.title = resolved
        session.titleChangedSinceDraft = true
        session.hasUnsavedChanges = true
        DiagnosticLog.log(.meeting, "meeting title updated")
        emitSnapshot(for: session)
    }

    public func renameSpeaker(_ speaker: MeetingSpeakerID, to newName: String) {
        guard let session = activeSession else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        session.registerSpeaker(speaker)
        if trimmed.isEmpty {
            session.customSpeakerNames.removeValue(forKey: speaker)
        } else {
            session.customSpeakerNames[speaker] = trimmed
        }
        session.hasUnsavedChanges = true
        DiagnosticLog.log(.meeting, "live speaker renamed id=\(speaker.canonicalID)")
        emitSnapshot(for: session)
    }

    public func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
        activeSession?.capture.setMicMuted(muted)
        DiagnosticLog.log(.meeting, "meeting mic muted=\(muted)")
    }

    public func pause() {
        guard currentState == .recording, let session = activeSession else { return }
        session.capture.pause()
        setState(.paused)
        emitSnapshot(for: session)
        DiagnosticLog.log(.meeting, "meeting paused elapsed=\(String(format: "%.1f", session.capture.elapsedSeconds))s")
    }

    public func resume() {
        guard currentState == .paused, let session = activeSession else { return }
        session.capture.resume()
        setState(.recording)
        emitSnapshot(for: session)
        DiagnosticLog.log(.meeting, "meeting resumed elapsed=\(String(format: "%.1f", session.capture.elapsedSeconds))s")
    }

    public func stopAndSave() async throws -> MeetingDocument {
        guard currentState == .recording || currentState == .paused,
              let session = activeSession else {
            throw DictationError(.busy, "No active meeting recording to stop.")
        }

        let generation = session.generation
        setState(.finalizing)
        session.checkpointTask?.cancel()
        session.checkpointTask = nil

        let capturedElapsed = await session.capture.stop()
        guard activeSession?.generation == generation else { throw CancellationError() }
        levelEvents.send(.zero)
        alertEvents.send(.cleared)

        // Closing intakeStream flushes both chunkers inside runIntakeLoop, which then closes asrStream.
        session.intakeContinuation.finish()
        if let intakeTask = session.intakeTask {
            await intakeTask.value
        }
        guard activeSession?.generation == generation else { throw CancellationError() }
        if let asrTask = session.asrTask {
            await asrTask.value
        }
        guard activeSession?.generation == generation else { throw CancellationError() }

        let finalTimeline: DiarizationTimeline
        do {
            let finished = try await diarizer.finishSession()
            guard activeSession?.generation == generation else { throw CancellationError() }
            session.currentTimeline = finished
            finalTimeline = finished
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard activeSession?.generation == generation else { throw CancellationError() }
            DiagnosticLog.log(.meeting, "diarizer finish failed, using latest timeline: \(DiagnosticLog.describe(error))")
            finalTimeline = session.currentTimeline
        }

        let entries = await currentDictionaryEntries()
        guard activeSession?.generation == generation else { throw CancellationError() }

        // Resolve all remaining tentative Parakeet chunks against the final timeline.
        resolvePendingParakeetChunks(in: session, timeline: finalTimeline, entries: entries, forceFinalize: true)

        // Transcribe and resolve any remaining buffered Cohere chunks against the final timeline.
        let remainingCohere = session.bufferedCohereChunks
        session.bufferedCohereChunks.removeAll(keepingCapacity: false)
        for chunk in remainingCohere {
            guard activeSession?.generation == generation else { throw CancellationError() }
            await transcribeAndCommitCohereChunk(
                chunk,
                timeline: finalTimeline,
                transcriber: transcriber,
                session: session,
                entries: entries
            )
            guard activeSession?.generation == generation else { throw CancellationError() }
        }

        let mergedAligned = SpeakerAligner.mergeTurns(session.finalizedTurns)
        let finalTurns = mergedAligned.map(Self.toMeetingTurn)
        for turn in finalTurns {
            session.registerSpeaker(turn.speaker)
        }

        let maxTurnEnd = finalTurns.map(\.endSeconds).max() ?? 0
        let totalDuration = max(capturedElapsed, maxTurnEnd)

        let document = MeetingDocument(
            id: session.documentID,
            title: session.title,
            date: session.startedAt,
            durationSeconds: totalDuration,
            speechModel: session.speechModelName,
            diarizerModel: session.diarizerModelName,
            participants: session.participants(),
            turns: finalTurns,
            fileURL: session.draftFileURL
        )

        do {
            var saved = try store.save(document)
            if session.draftFileURL != nil, session.titleChangedSinceDraft, let currentURL = saved.fileURL {
                let desiredURL = store.uniqueFileURL(
                    forDate: saved.date,
                    title: saved.title,
                    in: currentURL.deletingLastPathComponent(),
                    excluding: currentURL
                )
                if desiredURL.lastPathComponent != currentURL.lastPathComponent {
                    do {
                        try FileManager.default.moveItem(at: currentURL, to: desiredURL)
                        saved.fileURL = desiredURL
                    } catch {
                        DiagnosticLog.log(.meeting, "final title rename skipped: \(DiagnosticLog.describe(error))")
                    }
                }
            }

            // Final Markdown is safely persisted; delete temporary WAV crash-recovery scratch immediately.
            do {
                try session.capture.deleteScratch()
            } catch {
                DiagnosticLog.log(.meeting, "capture scratch delete warning: \(DiagnosticLog.describe(error))")
            }
            Self.removeDirectoryQuietly(session.scratchDirectory)

            if activeSession?.generation == generation {
                activeSession = nil
                currentSnapshot = nil
                isMicMuted = false
            }
            if sessionGeneration == generation {
                await releaseExternalBusy()
                if sessionGeneration == generation {
                    setState(.idle)
                }
            }
            DiagnosticLog.log(
                .meeting,
                "meeting saved · turns=\(saved.turns.count) · participants=\(saved.participants.count) · duration=\(String(format: "%.1f", saved.durationSeconds))s · \(DiagnosticLog.memory())"
            )
            return saved
        } catch {
            // Keep the scratch WAV folder intact if saving Markdown failed so no recording is lost.
            if activeSession?.generation == generation {
                activeSession = nil
                currentSnapshot = nil
                isMicMuted = false
            }
            if sessionGeneration == generation {
                await releaseExternalBusy()
                if sessionGeneration == generation {
                    setState(.error(error.localizedDescription))
                }
            }
            DiagnosticLog.log(.meeting, "meeting save failed: \(DiagnosticLog.describe(error))")
            throw error
        }
    }

    public func cancelAndDiscard() async {
        sessionGeneration &+= 1
        let generation = sessionGeneration
        guard let session = activeSession else {
            await releaseExternalBusy()
            guard sessionGeneration == generation else { return }
            levelEvents.send(.zero)
            alertEvents.send(.cleared)
            currentSnapshot = nil
            isMicMuted = false
            if currentState != .idle {
                setState(.idle)
            }
            return
        }

        activeSession = nil
        currentSnapshot = nil
        isMicMuted = false

        session.checkpointTask?.cancel()
        session.intakeContinuation.finish()
        session.asrContinuation.finish()
        session.intakeTask?.cancel()
        session.asrTask?.cancel()

        _ = await session.capture.stop()
        try? session.capture.deleteScratch()
        Self.removeDirectoryQuietly(session.scratchDirectory)

        if let draftURL = session.draftFileURL {
            try? FileManager.default.removeItem(at: draftURL)
        }

        guard sessionGeneration == generation else { return }
        levelEvents.send(.zero)
        alertEvents.send(.cleared)
        await releaseExternalBusy()
        guard sessionGeneration == generation else { return }
        setState(.idle)
        DiagnosticLog.log(.meeting, "meeting cancelled and discarded")
    }

    /// Removes leftover temporary scratch WAV folders from an earlier abnormal termination.
    @discardableResult
    public static func cleanupOrphanedScratch(
        in directory: URL = AppStorage.shared.meetingScratchDirectory()
    ) -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let items = try? fm.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var removed = 0
        for item in items {
            do {
                try fm.removeItem(at: item)
                removed += 1
            } catch {
                DiagnosticLog.log(.meeting, "failed to remove orphaned scratch item: \(DiagnosticLog.describe(error))")
            }
        }
        if removed > 0 {
            DiagnosticLog.log(.meeting, "cleaned orphaned meeting scratch folders count=\(removed)")
        }
        return removed
    }

    // MARK: - Background Intake & Serialized ASR Workers

    private static func runIntakeLoop(
        stream: AsyncStream<IntakeEvent>,
        chunkerConfig: StreamingChunker.Config,
        diarizer: any MeetingDiarizing,
        asrContinuation: AsyncStream<ASRJob>.Continuation,
        pipeline: MeetingPipeline?,
        generation: Int
    ) async {
        var micChunker = StreamingChunker(config: chunkerConfig)
        var remoteChunker = StreamingChunker(config: chunkerConfig)
        var micMapper = SampleTimelineMapper(sampleRate: chunkerConfig.sampleRate)
        var remoteMapper = SampleTimelineMapper(sampleRate: chunkerConfig.sampleRate)
        var lastCoveredSeconds: TimeInterval = 0
        // Batch tiny 10 ms remote chunks into ~100 ms slices before actor-hopping to the diarizer (10x fewer hops).
        let diarizerBatchTarget = max(160, chunkerConfig.sampleRate / 10)
        var pendingDiarizerSamples: [Float] = []
        pendingDiarizerSamples.reserveCapacity(diarizerBatchTarget * 2)

        func flushDiarizerBatch() async {
            guard !pendingDiarizerSamples.isEmpty else { return }
            let batch = pendingDiarizerSamples
            pendingDiarizerSamples.removeAll(keepingCapacity: true)
            do {
                let covered = try await diarizer.appendRemoteAudio(batch)
                if covered > lastCoveredSeconds + 1e-9 {
                    lastCoveredSeconds = covered
                    let timeline = await diarizer.currentTimelineSnapshot()
                    if let pipeline {
                        let readyCohere = await pipeline.handleDiarizerAdvance(
                            timeline: timeline,
                            generation: generation
                        )
                        for ready in readyCohere {
                            asrContinuation.yield(.cohereReady(ready, timeline))
                        }
                    }
                }
            } catch {
                DiagnosticLog.log(.meeting, "diarizer append failed: \(DiagnosticLog.describe(error))")
            }
        }

        for await event in stream {
            if Task.isCancelled { break }
            switch event {
            case .mic(let chunk):
                micMapper.record(sampleCount: chunk.samples.count, startSeconds: chunk.startSeconds)
                for emitted in micChunker.append(chunk.samples) {
                    let tagged = makeTaggedChunk(from: emitted, mapper: micMapper, sampleRate: chunkerConfig.sampleRate)
                    asrContinuation.yield(.mic(tagged))
                }

            case .remote(let chunk):
                remoteMapper.record(sampleCount: chunk.samples.count, startSeconds: chunk.startSeconds)
                for emitted in remoteChunker.append(chunk.samples) {
                    let tagged = makeTaggedChunk(from: emitted, mapper: remoteMapper, sampleRate: chunkerConfig.sampleRate)
                    asrContinuation.yield(.remote(tagged))
                }

                pendingDiarizerSamples.append(contentsOf: chunk.samples)
                if pendingDiarizerSamples.count >= diarizerBatchTarget {
                    await flushDiarizerBatch()
                }
            }
        }

        if !Task.isCancelled {
            await flushDiarizerBatch()
            if let finalMic = micChunker.finish() {
                let tagged = makeTaggedChunk(from: finalMic, mapper: micMapper, sampleRate: chunkerConfig.sampleRate)
                asrContinuation.yield(.mic(tagged))
            }
            if let finalRemote = remoteChunker.finish() {
                let tagged = makeTaggedChunk(from: finalRemote, mapper: remoteMapper, sampleRate: chunkerConfig.sampleRate)
                asrContinuation.yield(.remote(tagged))
            }
        }
        asrContinuation.finish()
    }

    private static func runASRLoop(
        stream: AsyncStream<ASRJob>,
        transcriber: any MeetingTranscribing,
        isCohere: Bool,
        pipeline: MeetingPipeline?,
        generation: Int
    ) async {
        for await job in stream {
            if Task.isCancelled { break }
            guard let pipeline else { break }

            switch job {
            case .mic(let chunk):
                guard chunk.samples.count >= PipelineRules.minimumSamples else { continue }
                do {
                    let result = try await transcriber.transcribeForMeeting(chunk.samples)
                    if Task.isCancelled { break }
                    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    await pipeline.handleMicTranscription(
                        rawText: trimmed,
                        chunk: chunk,
                        generation: generation
                    )
                } catch {
                    DiagnosticLog.log(.meeting, "mic chunk ASR failed: \(DiagnosticLog.describe(error))")
                }

            case .remote(let chunk):
                guard chunk.samples.count >= PipelineRules.minimumSamples else { continue }
                if isCohere {
                    let buffered = BufferedCohereChunk(
                        chunk: chunk,
                        fallbackRawText: nil
                    )
                    if let readyTimeline = await pipeline.registerOrImmediateCohereChunk(buffered, generation: generation) {
                        await pipeline.transcribeAndCommitCohereLive(
                            buffered,
                            timeline: readyTimeline,
                            transcriber: transcriber,
                            generation: generation
                        )
                    }
                    continue
                }

                do {
                    let result = try await transcriber.transcribeForMeeting(chunk.samples)
                    if Task.isCancelled { break }
                    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let hasWords = result.words.contains {
                        !$0.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    guard !trimmed.isEmpty || hasWords else { continue }

                    if hasWords {
                        await pipeline.handleRemoteParakeetTranscription(
                            rawText: trimmed,
                            words: result.words,
                            chunk: chunk,
                            generation: generation
                        )
                    } else {
                        // Speech engine returned text without word timings (Cohere or fallback): use diarizer-sliced path.
                        let buffered = BufferedCohereChunk(
                            chunk: chunk,
                            fallbackRawText: trimmed
                        )
                        if let readyTimeline = await pipeline.registerOrImmediateCohereChunk(buffered, generation: generation) {
                            await pipeline.transcribeAndCommitCohereLive(
                                buffered,
                                timeline: readyTimeline,
                                transcriber: transcriber,
                                generation: generation
                            )
                        }
                    }
                } catch {
                    DiagnosticLog.log(.meeting, "remote chunk ASR failed: \(DiagnosticLog.describe(error))")
                }

            case .cohereReady(let buffered, let timeline):
                await pipeline.transcribeAndCommitCohereLive(
                    buffered,
                    timeline: timeline,
                    transcriber: transcriber,
                    generation: generation
                )
            }
        }
    }

    // MARK: - Actor-Isolated Transcript & Alignment State Updates

    private func handleDiarizerAdvance(
        timeline: DiarizationTimeline,
        generation: Int
    ) async -> [BufferedCohereChunk] {
        guard let session = activeSession, session.generation == generation else { return [] }
        session.currentTimeline = timeline

        if !session.pendingParakeetChunks.isEmpty {
            let entries = await currentDictionaryEntries()
            guard activeSession?.generation == generation else { return [] }

            let resolvedAny = resolvePendingParakeetChunks(
                in: session,
                timeline: session.currentTimeline,
                entries: entries,
                forceFinalize: false
            )
            if resolvedAny {
                emitSnapshot(for: session)
            }
        }

        // Pop any buffered Cohere chunks now covered by the diarizer timeline so ASR can slice and transcribe them.
        var ready: [BufferedCohereChunk] = []
        var stillWaiting: [BufferedCohereChunk] = []
        for item in session.bufferedCohereChunks {
            if session.currentTimeline.coveredDurationSeconds + 1e-9 >= item.chunk.diarizerEndSeconds {
                ready.append(item)
            } else {
                stillWaiting.append(item)
            }
        }
        session.bufferedCohereChunks = stillWaiting
        return ready
    }

    private func handleMicTranscription(
        rawText: String,
        chunk: TaggedAudioChunk,
        generation: Int
    ) async {
        guard let session = activeSession, session.generation == generation else { return }

        let preRevision = session.remoteEchoCandidatesRevision
        let preStrip = EchoGate.stripEchoedSpans(
            micText: rawText,
            micStart: chunk.sessionStartSeconds,
            micEnd: chunk.sessionEndSeconds,
            micRMS: chunk.rms,
            remoteUtterances: session.remoteEchoCandidates
        )
        if preStrip.droppedEntirely {
            DiagnosticLog.log(
                .meeting,
                "dropped echoed mic utterance matched=\(preStrip.matchedTokenCount)/\(preStrip.totalTokenCount)"
            )
            return
        }

        let entries = await currentDictionaryEntries()
        guard activeSession?.generation == generation else { return }

        var strip = preStrip
        if session.remoteEchoCandidatesRevision != preRevision {
            strip = EchoGate.stripEchoedSpans(
                micText: rawText,
                micStart: chunk.sessionStartSeconds,
                micEnd: chunk.sessionEndSeconds,
                micRMS: chunk.rms,
                remoteUtterances: session.remoteEchoCandidates
            )
            if strip.droppedEntirely {
                DiagnosticLog.log(
                    .meeting,
                    "dropped echoed mic utterance matched=\(strip.matchedTokenCount)/\(strip.totalTokenCount)"
                )
                return
            }
        }

        let effectiveRawText = strip.text
        if strip.wasModified {
            DiagnosticLog.log(
                .meeting,
                "stripped echoed span from mic utterance matched=\(strip.matchedTokenCount)/\(strip.totalTokenCount)"
            )
        }

        let cleaned = applyDictionary(effectiveRawText, entries: entries, fuzzy: session.fuzzyDictionaryMatching)
        guard !cleaned.isEmpty else { return }

        let turn = AlignedTurn(
            speaker: .you,
            startSeconds: chunk.sessionStartSeconds,
            endSeconds: chunk.sessionEndSeconds,
            text: cleaned,
            isTentative: false
        )
        session.finalizedTurns.append(turn)
        // Preserve the original untrimmed ASR text so multi-chunk remote splits (e.g. 4 + 2 words)
        // continue to match contiguously once subsequent remote chunks arrive.
        session.recentYouEchoRecords.append(YouEchoRecord(
            turnID: turn.id,
            rawText: rawText,
            startSeconds: chunk.sessionStartSeconds,
            endSeconds: chunk.sessionEndSeconds,
            rms: chunk.rms
        ))
        session.pruneEchoHistory(currentTime: chunk.sessionEndSeconds)
        session.registerSpeaker(.you)
        session.hasUnsavedChanges = true
        emitSnapshot(for: session)
    }

    private func handleRemoteParakeetTranscription(
        rawText: String,
        words: [TimedWord],
        chunk: TaggedAudioChunk,
        generation: Int
    ) async {
        guard let session = activeSession, session.generation == generation else { return }

        let entries = await currentDictionaryEntries()
        guard activeSession?.generation == generation else { return }

        recordRemoteEchoCandidate(
            rawText: rawText,
            startSeconds: chunk.sessionStartSeconds,
            endSeconds: chunk.sessionEndSeconds,
            rms: chunk.rms,
            entries: entries,
            in: session
        )

        let cleanedPreview = applyDictionary(rawText, entries: entries, fuzzy: session.fuzzyDictionaryMatching)
        let pending = PendingRemoteChunk(
            chunkStartSeconds: chunk.diarizerStartSeconds,
            chunkEndSeconds: chunk.diarizerEndSeconds,
            text: cleanedPreview,
            words: words
        )
        session.pendingParakeetChunks.append(PendingRemoteEntry(
            pending: pending,
            timeOffset: chunk.sessionStartSeconds - chunk.diarizerStartSeconds
        ))

        _ = resolvePendingParakeetChunks(
            in: session,
            timeline: session.currentTimeline,
            entries: entries,
            forceFinalize: false
        )
        emitSnapshot(for: session)
    }

    private func registerOrImmediateCohereChunk(
        _ chunk: BufferedCohereChunk,
        generation: Int
    ) async -> DiarizationTimeline? {
        guard let session = activeSession, session.generation == generation else { return nil }

        var fetchedEntries: [DictionaryEntry]?
        if let fallback = chunk.fallbackRawText, !fallback.isEmpty {
            let entries = await currentDictionaryEntries()
            guard activeSession?.generation == generation else { return nil }
            fetchedEntries = entries
            recordRemoteEchoCandidate(
                rawText: fallback,
                startSeconds: chunk.chunk.sessionStartSeconds,
                endSeconds: chunk.chunk.sessionEndSeconds,
                rms: chunk.chunk.rms,
                entries: entries,
                in: session
            )
        }

        if session.currentTimeline.coveredDurationSeconds + 1e-9 >= chunk.chunk.diarizerEndSeconds {
            return session.currentTimeline
        }

        if let fallback = chunk.fallbackRawText, !fallback.isEmpty {
            let entries = fetchedEntries ?? []
            var mutableChunk = chunk
            mutableChunk.tentativeDisplayText = applyDictionary(
                fallback,
                entries: entries,
                fuzzy: session.fuzzyDictionaryMatching
            )
            session.bufferedCohereChunks.append(mutableChunk)
            emitSnapshot(for: session)
        } else {
            session.bufferedCohereChunks.append(chunk)
        }
        return nil
    }

    private func transcribeAndCommitCohereLive(
        _ chunk: BufferedCohereChunk,
        timeline: DiarizationTimeline,
        transcriber: any MeetingTranscribing,
        generation: Int
    ) async {
        guard let session = activeSession, session.generation == generation else { return }
        let entries = await currentDictionaryEntries()
        guard activeSession?.generation == generation else { return }
        await transcribeAndCommitCohereChunk(
            chunk,
            timeline: timeline,
            transcriber: transcriber,
            session: session,
            entries: entries
        )
        guard activeSession?.generation == generation else { return }
        emitSnapshot(for: session)
    }

    private func transcribeAndCommitCohereChunk(
        _ buffered: BufferedCohereChunk,
        timeline: DiarizationTimeline,
        transcriber: any MeetingTranscribing,
        session: ActiveSession,
        entries: [DictionaryEntry]
    ) async {
        let generation = session.generation
        let chunk = buffered.chunk
        let timeOffset = chunk.sessionStartSeconds - chunk.diarizerStartSeconds
        let spans = timeline.segments(
            from: chunk.diarizerStartSeconds,
            to: chunk.diarizerEndSeconds,
            threshold: 0.45,
            minDurationSeconds: 0.25,
            mergeGapSeconds: 0.4
        )

        if spans.isEmpty {
            let rawText: String
            if let existing = buffered.fallbackRawText {
                rawText = existing
            } else {
                do {
                    let result = try await transcriber.transcribeForMeeting(chunk.samples)
                    rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    DiagnosticLog.log(.meeting, "cohere fallback ASR failed: \(DiagnosticLog.describe(error))")
                    return
                }
            }
            guard activeSession?.generation == generation, !rawText.isEmpty else { return }

            recordRemoteEchoCandidate(
                rawText: rawText,
                startSeconds: chunk.sessionStartSeconds,
                endSeconds: chunk.sessionEndSeconds,
                rms: chunk.rms,
                entries: entries,
                in: session
            )

            let cleaned = applyDictionary(rawText, entries: entries, fuzzy: session.fuzzyDictionaryMatching)
            if let aligned = SpeakerAligner.alignText(
                cleaned,
                startSeconds: chunk.diarizerStartSeconds,
                endSeconds: chunk.diarizerEndSeconds,
                timeline: timeline,
                lastKnownSpeaker: session.lastResolvedRemoteSpeaker
            ) {
                let shifted = AlignedTurn(
                    id: aligned.id,
                    speaker: aligned.speaker,
                    startSeconds: max(0, aligned.startSeconds + timeOffset),
                    endSeconds: max(0, aligned.endSeconds + timeOffset),
                    text: aligned.text,
                    isTentative: false
                )
                commitResolvedRemoteTurns([shifted], in: session)
            }
            return
        }

        let sampleRate = Double(chunkerConfig.sampleRate)
        var committedTurns: [AlignedTurn] = []

        for span in spans {
            guard activeSession?.generation == generation else { return }
            let relStart = max(0, span.startSeconds - chunk.diarizerStartSeconds)
            let relEnd = max(relStart, span.endSeconds - chunk.diarizerStartSeconds)
            let startIdx = max(0, min(chunk.samples.count, Int((relStart * sampleRate).rounded(.down))))
            let endIdx = max(startIdx, min(chunk.samples.count, Int((relEnd * sampleRate).rounded(.up))))
            guard endIdx > startIdx else { continue }

            let rawSlice = Array(chunk.samples[startIdx..<endIdx])
            let sliceRMS = WhisperGainNormalizer.rms(of: rawSlice)
            var asrSamples = rawSlice
            if asrSamples.count < PipelineRules.minimumSamples {
                // Zero-pad short speaker turns rather than pulling audio from an adjacent speaker.
                asrSamples.append(contentsOf: repeatElement(Float(0), count: PipelineRules.minimumSamples - asrSamples.count))
            }

            let rawText: String
            do {
                let result = try await transcriber.transcribeForMeeting(asrSamples)
                rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                DiagnosticLog.log(.meeting, "cohere speaker-slice ASR failed: \(DiagnosticLog.describe(error))")
                continue
            }
            guard activeSession?.generation == generation else { return }
            guard !rawText.isEmpty else { continue }

            let turnStart = max(0, span.startSeconds + timeOffset)
            let turnEnd = max(turnStart, span.endSeconds + timeOffset)
            recordRemoteEchoCandidate(
                rawText: rawText,
                startSeconds: turnStart,
                endSeconds: turnEnd,
                rms: sliceRMS,
                entries: entries,
                in: session
            )

            let cleaned = applyDictionary(rawText, entries: entries, fuzzy: session.fuzzyDictionaryMatching)
            guard !cleaned.isEmpty else { continue }
            committedTurns.append(AlignedTurn(
                speaker: .remote(span.speakerIndex),
                startSeconds: turnStart,
                endSeconds: turnEnd,
                text: cleaned,
                isTentative: false
            ))
        }

        guard activeSession?.generation == generation else { return }
        if !committedTurns.isEmpty {
            commitResolvedRemoteTurns(committedTurns, in: session)
        }
    }

    @discardableResult
    private func resolvePendingParakeetChunks(
        in session: ActiveSession,
        timeline: DiarizationTimeline,
        entries: [DictionaryEntry],
        forceFinalize: Bool
    ) -> Bool {
        guard !session.pendingParakeetChunks.isEmpty else { return false }

        let ordered = session.pendingParakeetChunks.sorted {
            $0.pending.chunkStartSeconds < $1.pending.chunkStartSeconds
        }
        var remaining: [PendingRemoteEntry] = []
        var newlyResolved: [AlignedTurn] = []

        for entry in ordered {
            let resolution = SpeakerAligner.resolveReadyChunks(
                [entry.pending],
                timeline: timeline,
                forceFinalize: forceFinalize,
                lastKnownSpeaker: session.lastResolvedRemoteSpeaker
            )
            if resolution.remainingPending.isEmpty {
                for turn in resolution.resolvedTurns {
                    let cleaned = applyDictionary(
                        turn.text,
                        entries: entries,
                        fuzzy: session.fuzzyDictionaryMatching
                    )
                    guard !cleaned.isEmpty else { continue }
                    let shifted = AlignedTurn(
                        id: turn.id,
                        speaker: turn.speaker,
                        startSeconds: max(0, turn.startSeconds + entry.timeOffset),
                        endSeconds: max(0, turn.endSeconds + entry.timeOffset),
                        text: cleaned,
                        isTentative: false
                    )
                    newlyResolved.append(shifted)
                    if case .remote(let spk) = shifted.speaker {
                        session.lastResolvedRemoteSpeaker = spk
                    }
                }
            } else {
                remaining.append(entry)
            }
        }

        session.pendingParakeetChunks = remaining
        guard !newlyResolved.isEmpty else { return false }
        commitResolvedRemoteTurns(newlyResolved, in: session)
        return true
    }

    private func commitResolvedRemoteTurns(_ turns: [AlignedTurn], in session: ActiveSession) {
        for turn in turns {
            session.finalizedTurns.append(turn)
            if case .remote(let spk) = turn.speaker {
                session.lastResolvedRemoteSpeaker = spk
                session.registerSpeaker(.remote(spk))
            }
        }
        session.hasUnsavedChanges = true
    }

    private func recordRemoteEchoCandidate(
        rawText: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        rms: Float,
        entries: [DictionaryEntry],
        in session: ActiveSession
    ) {
        let candidate = EchoCandidate(
            text: rawText,
            startSeconds: startSeconds,
            endSeconds: endSeconds,
            rms: rms
        )
        session.remoteEchoCandidates.append(candidate)
        session.remoteEchoCandidatesRevision &+= 1

        // Retroactively drop or monotonically trim recent `.you` turns using each turn's original untrimmed rawText
        // against all overlapping remote candidates so cross-chunk splits (e.g. 4 + 2 words) match contiguously.
        var droppedIDs = Set<UUID>()
        var trimmedCount = 0
        for record in session.recentYouEchoRecords {
            let strip = EchoGate.stripEchoedSpans(
                micText: record.rawText,
                micStart: record.startSeconds,
                micEnd: record.endSeconds,
                micRMS: record.rms,
                remoteUtterances: session.remoteEchoCandidates
            )
            if strip.droppedEntirely {
                droppedIDs.insert(record.turnID)
            } else if strip.wasModified {
                let cleaned = applyDictionary(strip.text, entries: entries, fuzzy: session.fuzzyDictionaryMatching)
                if cleaned.isEmpty {
                    droppedIDs.insert(record.turnID)
                } else if let turnIdx = session.finalizedTurns.firstIndex(where: { $0.id == record.turnID }) {
                    let existing = session.finalizedTurns[turnIdx]
                    if cleaned != existing.text, cleaned.count < existing.text.count {
                        session.finalizedTurns[turnIdx] = AlignedTurn(
                            id: existing.id,
                            speaker: existing.speaker,
                            startSeconds: existing.startSeconds,
                            endSeconds: existing.endSeconds,
                            text: cleaned,
                            isTentative: existing.isTentative
                        )
                        trimmedCount += 1
                    }
                }
            }
        }

        if !droppedIDs.isEmpty {
            session.finalizedTurns.removeAll { droppedIDs.contains($0.id) }
            session.recentYouEchoRecords.removeAll { droppedIDs.contains($0.turnID) }
            if !session.finalizedTurns.contains(where: { $0.speaker == .you }),
               session.customSpeakerNames[.you] == nil {
                session.participantOrder.removeAll { $0 == .you }
            }
            DiagnosticLog.log(.meeting, "retroactively dropped echoed mic turns count=\(droppedIDs.count)")
        }
        if trimmedCount > 0 {
            DiagnosticLog.log(.meeting, "retroactively trimmed echoed spans from mic turns count=\(trimmedCount)")
        }
        if !droppedIDs.isEmpty || trimmedCount > 0 {
            session.hasUnsavedChanges = true
            emitSnapshot(for: session)
        }

        session.pruneEchoHistory(currentTime: endSeconds)
    }

    // MARK: - Periodic Crash-Safe Draft Checkpoint

    private func saveDraftCheckpointIfNeeded(generation: Int) {
        guard currentState == .recording || currentState == .paused,
              let session = activeSession,
              session.generation == generation,
              session.hasUnsavedChanges,
              !session.finalizedTurns.isEmpty else {
            return
        }

        let merged = SpeakerAligner.mergeTurns(session.finalizedTurns).map(Self.toMeetingTurn)
        guard !merged.isEmpty else { return }

        let elapsed = max(session.capture.elapsedSeconds, merged.map(\.endSeconds).max() ?? 0)
        let draft = MeetingDocument(
            id: session.documentID,
            title: session.title,
            date: session.startedAt,
            durationSeconds: elapsed,
            speechModel: session.speechModelName,
            diarizerModel: session.diarizerModelName,
            participants: session.participants(),
            turns: merged,
            fileURL: session.draftFileURL
        )

        let store = self.store
        session.hasUnsavedChanges = false
        let turnCount = merged.count
        Task.detached(priority: .utility) { [weak self] in
            do {
                let saved = try store.save(draft)
                await self?.recordDraftCheckpointResult(savedFileURL: saved.fileURL, turnCount: turnCount, generation: generation)
            } catch {
                await self?.markDraftCheckpointFailed(generation: generation, error: error)
            }
        }
    }

    private func recordDraftCheckpointResult(savedFileURL: URL?, turnCount: Int, generation: Int) {
        guard let session = activeSession, session.generation == generation else { return }
        let urlChanged = savedFileURL != session.draftFileURL
        session.draftFileURL = savedFileURL
        DiagnosticLog.log(.meeting, "draft checkpoint saved turns=\(turnCount)")
        if urlChanged {
            emitSnapshot(for: session)
        }
    }

    private func markDraftCheckpointFailed(generation: Int, error: Error) {
        if let session = activeSession, session.generation == generation {
            session.hasUnsavedChanges = true
        }
        DiagnosticLog.log(.meeting, "draft checkpoint failed: \(DiagnosticLog.describe(error))")
    }

    // MARK: - Snapshots & Helpers

    private func emitSnapshot(for session: ActiveSession) {
        let snapshot = buildSnapshot(for: session)
        currentSnapshot = snapshot
        snapshotEvents.send(snapshot)
    }

    private func buildSnapshot(for session: ActiveSession) -> MeetingLiveSnapshot {
        var combined = session.finalizedTurns
        for entry in session.pendingParakeetChunks where !entry.pending.text.isEmpty {
            let tentative = entry.pending.tentativeTurn
            combined.append(AlignedTurn(
                id: tentative.id,
                speaker: .pendingRemote,
                startSeconds: max(0, tentative.startSeconds + entry.timeOffset),
                endSeconds: max(0, tentative.endSeconds + entry.timeOffset),
                text: tentative.text,
                isTentative: true
            ))
        }
        for buffered in session.bufferedCohereChunks {
            if let display = buffered.tentativeDisplayText, !display.isEmpty {
                combined.append(AlignedTurn(
                    id: buffered.id,
                    speaker: .pendingRemote,
                    startSeconds: buffered.chunk.sessionStartSeconds,
                    endSeconds: buffered.chunk.sessionEndSeconds,
                    text: display,
                    isTentative: true
                ))
            }
        }

        let merged = SpeakerAligner.mergeTurns(combined)
        let turns = merged.map(Self.toMeetingTurn)
        let elapsed = max(session.capture.elapsedSeconds, turns.map(\.endSeconds).max() ?? 0)

        return MeetingLiveSnapshot(
            documentID: session.documentID,
            title: session.title,
            startedAt: session.startedAt,
            elapsedSeconds: elapsed,
            participants: session.participants(),
            turns: turns,
            draftFileURL: session.draftFileURL
        )
    }

    private func currentDictionaryEntries() async -> [DictionaryEntry] {
        guard let store = dictionary else { return [] }
        return await MainActor.run { store.entries }
    }

    private func applyDictionary(_ text: String, entries: [DictionaryEntry], fuzzy: Bool) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !entries.isEmpty else { return trimmed }
        return DictionaryReplacer.apply(trimmed, entries: entries, fuzzyMatching: fuzzy)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func toMeetingTurn(_ aligned: AlignedTurn) -> MeetingTurn {
        let speaker: MeetingSpeakerID = switch aligned.speaker {
        case .you: .you
        case .remote(let index): .remote(index)
        case .pendingRemote: .remote(0)
        }
        return MeetingTurn(
            id: aligned.id,
            speaker: speaker,
            startSeconds: aligned.startSeconds,
            endSeconds: aligned.endSeconds,
            text: aligned.text,
            isTentative: aligned.isTentative
        )
    }

    private static func makeTaggedChunk(
        from emitted: AudioChunk,
        mapper: SampleTimelineMapper,
        sampleRate: Int
    ) -> TaggedAudioChunk {
        let rate = Double(max(1, sampleRate))
        let duration = Double(emitted.samples.count) / rate
        let diarizerStart = Double(emitted.startSampleOffset) / rate
        let sessionStart = mapper.sessionTime(forSampleOffset: emitted.startSampleOffset)
        return TaggedAudioChunk(
            samples: emitted.samples,
            diarizerStartSeconds: diarizerStart,
            diarizerEndSeconds: diarizerStart + duration,
            sessionStartSeconds: sessionStart,
            sessionEndSeconds: sessionStart + duration,
            rms: WhisperGainNormalizer.rms(of: emitted.samples)
        )
    }

    private func tearDownFailedStart(generation: Int) async {
        if let session = activeSession, session.generation == generation {
            activeSession = nil
            currentSnapshot = nil
            isMicMuted = false
            session.checkpointTask?.cancel()
            session.intakeContinuation.finish()
            session.asrContinuation.finish()
            session.intakeTask?.cancel()
            session.asrTask?.cancel()
            _ = await session.capture.stop()
            try? session.capture.deleteScratch()
            Self.removeDirectoryQuietly(session.scratchDirectory)
        }
        levelEvents.send(.zero)
        alertEvents.send(.cleared)
        await releaseExternalBusy()
    }

    private func acquireExternalBusy() async {
        guard !externalBusyAcquired else { return }
        externalBusyAcquired = true
        await transcriber.setExternalBusy(true)
    }

    private func releaseExternalBusy() async {
        guard externalBusyAcquired else { return }
        externalBusyAcquired = false
        await transcriber.setExternalBusy(false)
    }

    private func ensureGeneration(_ expected: Int) throws {
        try Task.checkCancellation()
        guard expected == sessionGeneration else {
            throw CancellationError()
        }
    }

    private var isErrorState: Bool {
        if case .error = currentState { return true }
        return false
    }

    private func setState(_ newState: MeetingState) {
        currentState = newState
        stateEvents.send(newState)
        if case .error = newState {
            DiagnosticLog.log(.meeting, "state error")
        } else {
            DiagnosticLog.log(.meeting, "state \(newState)")
        }
    }

    private static func removeDirectoryQuietly(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        try? fm.removeItem(at: url)
    }
}

// MARK: - Internal Session & Worker Types

private enum IntakeEvent: Sendable {
    case mic(MeetingAudioChunk)
    case remote(MeetingAudioChunk)
}

private struct TaggedAudioChunk: Sendable {
    let samples: [Float]
    let diarizerStartSeconds: TimeInterval
    let diarizerEndSeconds: TimeInterval
    let sessionStartSeconds: TimeInterval
    let sessionEndSeconds: TimeInterval
    let rms: Float
}

private enum ASRJob: Sendable {
    case mic(TaggedAudioChunk)
    case remote(TaggedAudioChunk)
    case cohereReady(BufferedCohereChunk, DiarizationTimeline)
}

private struct PendingRemoteEntry: Sendable {
    let pending: PendingRemoteChunk
    let timeOffset: TimeInterval
}

private struct BufferedCohereChunk: Sendable {
    let id: UUID
    let chunk: TaggedAudioChunk
    let fallbackRawText: String?
    var tentativeDisplayText: String?

    init(
        id: UUID = UUID(),
        chunk: TaggedAudioChunk,
        fallbackRawText: String?,
        tentativeDisplayText: String? = nil
    ) {
        self.id = id
        self.chunk = chunk
        self.fallbackRawText = fallbackRawText
        self.tentativeDisplayText = tentativeDisplayText
    }
}

private struct YouEchoRecord: Sendable {
    let turnID: UUID
    let rawText: String
    let startSeconds: TimeInterval
    let endSeconds: TimeInterval
    let rms: Float
}

@available(macOS 14.2, *)
private final class ActiveSession {
    let generation: Int
    let documentID: UUID
    var title: String
    let startedAt: Date
    let speechModelName: String
    let diarizerModelName: String
    let isCohereModel: Bool
    let fuzzyDictionaryMatching: Bool
    let capture: any MeetingAudioCapturing
    let scratchDirectory: URL
    let intakeContinuation: AsyncStream<IntakeEvent>.Continuation
    let asrContinuation: AsyncStream<ASRJob>.Continuation

    var intakeTask: Task<Void, Never>?
    var asrTask: Task<Void, Never>?
    var checkpointTask: Task<Void, Never>?

    var currentTimeline = DiarizationTimeline()
    var finalizedTurns: [AlignedTurn] = []
    var pendingParakeetChunks: [PendingRemoteEntry] = []
    var bufferedCohereChunks: [BufferedCohereChunk] = []
    var remoteEchoCandidates: [EchoCandidate] = []
    var remoteEchoCandidatesRevision: UInt64 = 0
    var recentYouEchoRecords: [YouEchoRecord] = []
    var lastResolvedRemoteSpeaker: Int?
    var participantOrder: [MeetingSpeakerID] = []
    var customSpeakerNames: [MeetingSpeakerID: String] = [:]
    var draftFileURL: URL?
    var titleChangedSinceDraft = false
    var hasUnsavedChanges = false

    init(
        generation: Int,
        documentID: UUID,
        title: String,
        startedAt: Date,
        speechModelName: String,
        diarizerModelName: String,
        isCohereModel: Bool,
        fuzzyDictionaryMatching: Bool,
        capture: any MeetingAudioCapturing,
        scratchDirectory: URL,
        intakeContinuation: AsyncStream<IntakeEvent>.Continuation,
        asrContinuation: AsyncStream<ASRJob>.Continuation
    ) {
        self.generation = generation
        self.documentID = documentID
        self.title = title
        self.startedAt = startedAt
        self.speechModelName = speechModelName
        self.diarizerModelName = diarizerModelName
        self.isCohereModel = isCohereModel
        self.fuzzyDictionaryMatching = fuzzyDictionaryMatching
        self.capture = capture
        self.scratchDirectory = scratchDirectory
        self.intakeContinuation = intakeContinuation
        self.asrContinuation = asrContinuation
    }

    func registerSpeaker(_ speaker: MeetingSpeakerID) {
        if !participantOrder.contains(speaker) {
            participantOrder.append(speaker)
        }
    }

    func participants() -> [MeetingParticipant] {
        participantOrder.map { speaker in
            MeetingParticipant(
                id: speaker,
                name: customSpeakerNames[speaker] ?? speaker.defaultDisplayName
            )
        }
    }

    func pruneEchoHistory(currentTime: TimeInterval) {
        let cutoff = currentTime - 35.0
        let beforeCount = remoteEchoCandidates.count
        remoteEchoCandidates.removeAll { $0.endSeconds < cutoff }
        if remoteEchoCandidates.count != beforeCount {
            remoteEchoCandidatesRevision &+= 1
        }
        recentYouEchoRecords.removeAll { $0.endSeconds < cutoff }
    }
}

/// Maps sample offsets emitted by `StreamingChunker` back onto session-relative `MeetingAudioClock` seconds,
/// absorbing gaps from microphone mute or hardware route changes without drifting from `DiarizationTimeline`.
private struct SampleTimelineMapper: Sendable {
    private struct Anchor: Sendable {
        let sampleOffset: Int
        let startSeconds: TimeInterval
    }

    private let sampleRate: Double
    private var anchors: [Anchor] = []
    private var totalSamples = 0

    init(sampleRate: Int = MeetingAudioConstants.sampleRate) {
        self.sampleRate = Double(max(1, sampleRate))
    }

    mutating func record(sampleCount: Int, startSeconds: TimeInterval) {
        guard sampleCount > 0 else { return }
        if let last = anchors.last {
            let expected = last.startSeconds + Double(totalSamples - last.sampleOffset) / sampleRate
            if abs(startSeconds - expected) > 0.05 {
                anchors.append(Anchor(sampleOffset: totalSamples, startSeconds: startSeconds))
            }
        } else {
            anchors.append(Anchor(sampleOffset: totalSamples, startSeconds: startSeconds))
        }
        totalSamples += sampleCount
        if anchors.count > 64 {
            anchors.removeFirst(anchors.count - 64)
        }
    }

    func sessionTime(forSampleOffset offset: Int) -> TimeInterval {
        guard !anchors.isEmpty else {
            return Double(offset) / sampleRate
        }
        var chosen = anchors[0]
        for anchor in anchors where anchor.sampleOffset <= offset {
            chosen = anchor
        }
        return max(0, chosen.startSeconds + Double(offset - chosen.sampleOffset) / sampleRate)
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func setIfClear() -> Bool {
        lock.withLock {
            guard !value else { return false }
            value = true
            return true
        }
    }

    func clearIfSet() -> Bool {
        lock.withLock {
            guard value else { return false }
            value = false
            return true
        }
    }
}
#endif
