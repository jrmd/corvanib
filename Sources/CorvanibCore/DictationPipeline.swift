import Foundation
import AVFoundation
import FluidAudio

/// A single transcribed word with chunk-relative timestamps in seconds.
public struct TimedWord: Sendable, Equatable {
    public let word: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(word: String, startTime: TimeInterval, endTime: TimeInterval) {
        self.word = word
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// Transcription result carrying full text and optional word-level timings (populated for Parakeet; empty for Cohere).
public struct TimedTranscription: Sendable, Equatable {
    public let text: String
    public let words: [TimedWord]

    public init(text: String, words: [TimedWord] = []) {
        self.text = text
        self.words = words
    }
}

public struct DictationResult: Sendable {
    public let raw: String
    /// Post-dictionary transcript, non-nil only when dictionary replacement changed `raw`.
    public let afterDictionary: String?
    public let final: String
    /// Why clean-up failed when the raw transcript had to be used instead (nil when clean-up ran, was skipped cleanly, or was switched off).
    public let cleanupFailure: String?
    /// How long the tidy step took, when it ran.
    public let cleanupDuration: TimeInterval?
    /// Non-error reason clean-up was skipped or handled elsewhere (for example, non-English language routing).
    public let cleanupSkippedReason: String?
    /// The language routing decision made during clean-up, when clean-up was enabled.
    public let routingOutcome: LanguageRoutingOutcome?
    /// Which clean-up model actually produced `final` (`nil` when clean-up was off, skipped, or failed).
    public let cleanupModelUsed: CleanupModel?
    public init(
        raw: String,
        afterDictionary: String? = nil,
        final: String,
        cleanupFailure: String? = nil,
        cleanupDuration: TimeInterval? = nil,
        cleanupSkippedReason: String? = nil,
        routingOutcome: LanguageRoutingOutcome? = nil,
        cleanupModelUsed: CleanupModel? = nil
    ) {
        self.raw = raw
        self.afterDictionary = afterDictionary
        self.final = final
        self.cleanupFailure = cleanupFailure
        self.cleanupDuration = cleanupDuration
        self.cleanupSkippedReason = cleanupSkippedReason
        self.routingOutcome = routingOutcome
        self.cleanupModelUsed = cleanupModelUsed
    }
}
public enum DictationState: Sendable, Equatable { case idle, preparing, listening, transcribing, tidying, rewriting, error(DictationError) }
/// Something the app has to react to while a recording is running.
public enum PipelineEvent: Sendable, Equatable { case maxDurationReached }
public struct PrepareProgress: Sendable, Equatable, CustomStringConvertible {
    public enum Target: Sendable, Equatable {
        case speech(SpeechModel)
        case cleanup(CleanupModel)
        case ready
    }
    public enum Stage: Sendable, Equatable {
        case preparing, downloading, loading, ready
    }
    public let phase: String
    public let fractionCompleted: Double?
    public let target: Target?
    public let stage: Stage?
    public init(phase: String, fractionCompleted: Double? = nil, target: Target? = nil, stage: Stage? = nil) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted
        self.target = target
        self.stage = stage
    }
    public var description: String { fractionCompleted.map { "\(phase) — \(Int($0 * 100))%" } ?? phase }
}

/// Mixes multi-channel microphone buffers into mono so audio interfaces with the mic on input 2+ are not dropped
/// when `AVAudioConverter` converts to 1-channel 16 kHz.
enum AudioDownmixer {
    static func mixToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = buffer.format
        let channels = Int(format.channelCount)
        guard channels > 1 else { return buffer }
        let frames = Int(buffer.frameLength)
        guard frames > 0, let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false) else { return nil }
        let source: AVAudioPCMBuffer
        if format.commonFormat == .pcmFormatFloat32 && !format.isInterleaved {
            source = buffer
        } else {
            guard let floatFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: format.channelCount, interleaved: false),
                  let converter = AVAudioConverter(from: format, to: floatFormat),
                  let converted = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: buffer.frameLength) else { return nil }
            var supplied = false, error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, inputStatus in
                if supplied { inputStatus.pointee = .noDataNow; return nil }
                supplied = true; inputStatus.pointee = .haveData; return buffer
            }
            guard status != .error else { return nil }
            source = converted
        }
        guard let srcChannels = source.floatChannelData,
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: source.frameLength),
              let dst = mono.floatChannelData?[0] else { return nil }
        let count = Int(source.frameLength)
        mono.frameLength = source.frameLength
        let scale = 1.0 / Float(channels)
        for i in 0..<count {
            var sum: Float = 0
            for c in 0..<channels { sum += srcChannels[c][i] }
            dst[i] = sum * scale
        }
        return mono
    }
}

/// The decisions the pipeline makes about a recording, kept pure so they can be tested without a microphone or a model.
enum PipelineRules {
    static let sampleRate = 16_000
    /// FluidAudio rejects anything shorter than 0.3 s (`ASRConstants.minimumRequiredSamples`), so a stray tap is dropped instead.
    static let minimumSamples = 4_800
    /// Five minutes of audio; non-streaming fallback cap.
    static let maximumSamples = 5 * 60 * sampleRate
    /// Thirty minutes of audio; safety cap when chunked streaming continuously flushes transcribed buffers.
    static let streamingMaximumSamples = 30 * 60 * sampleRate
    /// Active sample cap based on whether chunked streaming is enabled.
    static func maximumSamples(streaming: Bool) -> Int { streaming ? streamingMaximumSamples : maximumSamples }
    /// Whether a start that was waiting for the microphone is still the recording the app wants.
    static func isCurrent(start: Int, current: Int) -> Bool { start == current }
    /// Whether the captured audio is long enough for the speech model.
    static func isTranscribable(_ sampleCount: Int) -> Bool { sampleCount >= minimumSamples }
    /// Whether the capture may keep appending samples.
    static func accepts(_ sampleCount: Int) -> Bool { sampleCount < maximumSamples }
    /// Maps `ModelHub.download`'s 0–0.5 download range onto 0–0.95 so the progress bar fills smoothly before Core ML load.
    static func cohereDownloadFraction(_ raw: Double) -> Double {
        min(0.95, max(0, raw * 1.9))
    }
    /// Whether the models may be freed: only when nothing is being recorded, transcribed or loaded.
    static func canUnload(in state: DictationState, externalBusy: Bool = false) -> Bool {
        guard !externalBusy else { return false }
        return switch state {
        case .idle, .error: true
        case .preparing, .listening, .transcribing, .tidying, .rewriting: false
        }
    }
    /// `kAudioUnitErr_FormatNotSupported`: the engine was started against a format the hardware no longer has,
    /// which is what a Bluetooth headset switching to its hands-free profile looks like.
    static let formatNotSupported = -10868
    /// Whether a failure to open the microphone was the input changing under the engine rather than a broken device.
    static func isRouteChange(_ error: Error) -> Bool {
        if error is DictationError { return false }
        let error = error as NSError
        return error.domain == "com.apple.coreaudio.avfaudio" && error.code == formatNotSupported
    }
    /// What the user is told when the microphone could not be opened: a route change gets the app's own wording.
    static func startFailure(_ error: Error) -> Error {
        isRouteChange(error) ? DictationError(.microphoneChanged, "The microphone changed while it was opening.") : error
    }
}

/// What the listening timer shows: a count-up, then a countdown for the last seconds before the recording limit cuts in.
public struct ListeningCountdown: Equatable, Sendable {
    public static let warningThreshold: TimeInterval = 30
    public let isWarning: Bool
    /// Whole seconds until the limit, rounded up and never negative.
    public let remainingSeconds: Int
    /// `m:ss` counting up, then `-0:ss` counting down so it fits the island's right wing.
    public let formatted: String

    public init(elapsed: TimeInterval, limit: TimeInterval = DictationPipeline.maximumDuration, warningThreshold: TimeInterval = ListeningCountdown.warningThreshold) {
        let elapsed = max(0, elapsed)
        remainingSeconds = Int(max(0, limit - elapsed).rounded(.up))
        isWarning = limit - elapsed <= warningThreshold
        let whole = Int(elapsed)
        formatted = isWarning ? String(format: "-%d:%02d", remainingSeconds / 60, remainingSeconds % 60) : String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

final class Broadcast<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var latest: Value?
    init(_ initial: Value? = nil) { latest = initial }
    func stream() -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { c in
            let id = UUID(); lock.lock(); continuations[id] = c; if let latest { c.yield(latest) }; lock.unlock()
            c.onTermination = { [weak self] _ in self?.remove(id) }
        }
    }
    private func remove(_ id: UUID) { lock.lock(); continuations.removeValue(forKey: id); lock.unlock() }
    func send(_ value: Value) { lock.lock(); latest = value; let targets = Array(continuations.values); lock.unlock(); targets.forEach { $0.yield(value) } }
}

private final class Capture: @unchecked Sendable {
    struct Output: Sendable {
        let samples: [Float]
        let finalChunk: AudioChunk?
        let totalSamples: Int
    }
    /// A new engine per start attempt: after a route change the old engine's input node keeps the previous format,
    /// and starting it against the new hardware fails with -10868 every time. Accessed only on `control`.
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples = [Float]()
    private var chunker: StreamingChunker?
    private var normalizer: WhisperGainNormalizer?
    private var totalSamplesCaptured = 0
    private var failure: Error?
    private var observer: NSObjectProtocol?
    private var stopped = false
    private var limitSent = false
    private var tapInstalled = false // Accessed only on control.
    private var hardwareVoiceIsolationDisabled = false // Accessed only on control.
    private var restarts = 0
    private var loggedConversionFailure = false
    private let startedAt = Date()
    /// Serializes starting, restarting and stopping the engine, which a route change would otherwise race with.
    private let control = DispatchQueue(label: "corvanib.capture.control")
    private static let maxRestarts = 8
    private static let restartAttempts = 5
    private static let restartDelay: TimeInterval = 0.2
    private let levels: Broadcast<Float>
    private let onLimit: @Sendable () -> Void
    private let onChunk: (@Sendable (AudioChunk) -> Void)?
    private let onSamples: (@Sendable ([Float]) -> Void)?
    private let shortFallbackLimit: Int
    private let preferredDeviceUID: String?
    private let voiceIsolationEnabled: Bool
    private let sampleCap: Int
    init(
        levels: Broadcast<Float>,
        preferredDeviceUID: String?,
        voiceIsolationEnabled: Bool = false,
        streaming: Bool = false,
        onChunk: (@Sendable (AudioChunk) -> Void)? = nil,
        onSamples: (@Sendable ([Float]) -> Void)? = nil,
        onLimit: @escaping @Sendable () -> Void
    ) {
        self.levels = levels
        self.preferredDeviceUID = preferredDeviceUID
        self.voiceIsolationEnabled = voiceIsolationEnabled
        self.onChunk = onChunk
        self.onSamples = onSamples
        self.shortFallbackLimit = 3 * PipelineRules.sampleRate
        self.onLimit = onLimit
        self.sampleCap = PipelineRules.maximumSamples(streaming: streaming || onSamples != nil)
        if onSamples != nil {
            self.samples.reserveCapacity(self.shortFallbackLimit)
        } else if streaming {
            self.chunker = StreamingChunker()
        } else {
            self.samples.reserveCapacity(PipelineRules.sampleRate * 10)
        }
    }
    /// Starts the engine and keeps it running across route changes. Bluetooth headsets switch from their output
    /// profile to the hands-free one the moment the microphone opens, which changes the format and stops the engine;
    /// that is expected, so the capture restarts itself on the new format instead of failing.
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            control.async { [self] in
                #if os(macOS)
                DiagnosticLog.log(.audio, "capture starting · \(AudioDevices.summary())")
                #else
                DiagnosticLog.log(.audio, "capture starting · \(MicrophoneInput.currentRouteSummary())")
                #endif
                do {
                    try startWhenInputSettles()
                    continuation.resume()
                } catch {
                    DiagnosticLog.log(.audio, "capture failed to start: \(DiagnosticLog.describe(error))")
                    lock.lock(); stopped = true; lock.unlock()
                    tearDownEngine()
                    #if os(iOS)
                    MicrophoneInput.deactivateSession()
                    #endif
                    continuation.resume(throwing: PipelineRules.startFailure(error))
                }
            }
        }
    }
    /// Builds a fresh engine, reads the input's current format, taps it and starts it. Must run on `control`.
    private func installTapAndStart() throws {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            throw DictationError(.other, "Could not create the transcription audio format.")
        }
        tearDownEngine()
        let tryVoiceIsolation = voiceIsolationEnabled && !hardwareVoiceIsolationDisabled
        #if os(iOS)
        // Activate AVAudioSession before allocating AVAudioEngine and observing route changes
        // so initial session activation does not trigger a spurious engine restart.
        try MicrophoneInput.prepareSession(preferredDeviceUID: preferredDeviceUID, voiceIsolation: tryVoiceIsolation)
        #endif
        let engine = AVAudioEngine()
        self.engine = engine
        let obs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            #if os(macOS)
            DiagnosticLog.log(.audio, "engine configuration change · \(AudioDevices.summary())")
            #else
            DiagnosticLog.log(.audio, "engine configuration change · \(MicrophoneInput.currentRouteSummary())")
            #endif
            self?.control.async {
                // A change from an engine that was already replaced is stale; the current one gets its own.
                guard let self, let engine, self.engine === engine else { return }
                self.restart()
            }
        }
        lock.lock(); observer = obs; lock.unlock()
        var converter: AVAudioConverter?
        var lastFormat: AVAudioFormat?
        var cachedResampledBuffer: AVAudioPCMBuffer?
        let isolationStatus: VoiceIsolationStatus
        let tapBlock: AVAudioNodeTapBlock = { [weak self] buffer, _ in
                guard let self else { return }
                let source = buffer.format
                // Route changes can briefly deliver 0-frame or 0 Hz buffers before the new format settles.
                guard buffer.frameLength > 0, source.sampleRate > 0 else { return }
                let inputBuffer: AVAudioPCMBuffer
                if source.channelCount > 1 {
                    guard let mixed = AudioDownmixer.mixToMono(buffer) else { return }
                    inputBuffer = mixed
                } else {
                    inputBuffer = buffer
                }
                let inputFormat = inputBuffer.format
                let converted: AVAudioPCMBuffer
                if inputFormat.sampleRate == 16000,
                   inputFormat.channelCount == 1,
                   inputFormat.commonFormat == .pcmFormatFloat32,
                   !inputFormat.isInterleaved {
                    if lastFormat != source {
                        lastFormat = source
                        self.control.async { [rate = source.sampleRate, channels = source.channelCount] in
                            DiagnosticLog.log(.audio, "tap format \(rate) Hz, \(channels) ch")
                        }
                    }
                    converted = inputBuffer
                } else {
                    if lastFormat != source {
                        lastFormat = source
                        converter = AVAudioConverter(from: inputFormat, to: target)
                        self.control.async { [rate = source.sampleRate, channels = source.channelCount] in
                            DiagnosticLog.log(.audio, "tap format \(rate) Hz, \(channels) ch")
                        }
                    }
                    guard let converter else {
                        self.lock.lock(); self.failure = DictationError(.other, "Unsupported microphone format."); self.lock.unlock()
                        return
                    }
                    let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * 16000 / inputFormat.sampleRate)) + 32
                    let resampled: AVAudioPCMBuffer
                    if let existing = cachedResampledBuffer, existing.frameCapacity >= capacity {
                        resampled = existing
                    } else {
                        guard let allocated = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(capacity, 2048)) else { return }
                        cachedResampledBuffer = allocated
                        resampled = allocated
                    }
                    resampled.frameLength = 0
                    var supplied = false, error: NSError?
                    let status = converter.convert(to: resampled, error: &error) { _, inputStatus in
                        if supplied { inputStatus.pointee = .noDataNow; return nil }
                        supplied = true; inputStatus.pointee = .haveData; return inputBuffer
                    }
                    if status == .error {
                        self.lock.lock(); self.failure = DictationError(.other, error?.localizedDescription ?? "Audio conversion failed."); let first = !self.loggedConversionFailure; self.loggedConversionFailure = true; self.lock.unlock()
                        if first {
                            self.control.async { [error] in
                                DiagnosticLog.log(.audio, "audio conversion failed: \(error?.localizedDescription ?? "unknown")")
                            }
                        }
                        return
                    }
                    converted = resampled
                }
                guard let channel = converted.floatChannelData?[0] else { return }
                var data = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
                self.lock.lock()
                if self.stopped {
                    self.lock.unlock()
                    return
                }
                let normalizedRMS: Float?
                if self.normalizer != nil {
                    normalizedRMS = self.normalizer?.process(&data)
                } else {
                    normalizedRMS = nil
                }
                let room = self.sampleCap - self.totalSamplesCaptured
                if room > 0 {
                    let accepted = data.count <= room ? data : Array(data.prefix(room))
                    self.totalSamplesCaptured += accepted.count
                    if let onSamples = self.onSamples {
                        // Forward while holding `lock` so no sample buffer can ever race past `Capture.stop()`.
                        onSamples(accepted)
                        // Retain a tiny bounded prefix (<= 3 s) for batch fallback if sliding-window returns empty on ultra-short clips.
                        if self.totalSamplesCaptured <= self.shortFallbackLimit {
                            self.samples.append(contentsOf: accepted)
                        } else if !self.samples.isEmpty {
                            self.samples.removeAll(keepingCapacity: false)
                        }
                    } else if self.chunker != nil {
                        // Enqueue while holding `lock` so no live chunk can ever race past `Capture.stop()`'s `finalChunk`.
                        for chunk in self.chunker!.append(accepted) {
                            self.onChunk?(chunk)
                        }
                    } else {
                        self.samples.append(contentsOf: accepted)
                    }
                }
                let reachedLimit = self.totalSamplesCaptured >= self.sampleCap && !self.limitSent
                if reachedLimit { self.limitSent = true }
                self.lock.unlock()
                let rms = normalizedRMS ?? WhisperGainNormalizer.rms(of: data)
                if reachedLimit { self.onLimit() }
                self.levels.send(min(1, rms * 5))
            }
        do {
            #if os(iOS)
            isolationStatus = try MicrophoneInput.start(
                engine,
                bufferSize: onSamples != nil ? 1024 : 4096,
                preferredDeviceUID: preferredDeviceUID,
                voiceIsolation: tryVoiceIsolation,
                sessionAlreadyPrepared: true,
                tap: tapBlock
            )
            #else
            isolationStatus = try MicrophoneInput.start(
                engine,
                bufferSize: onSamples != nil ? 1024 : 4096,
                preferredDeviceUID: preferredDeviceUID,
                voiceIsolation: tryVoiceIsolation,
                tap: tapBlock
            )
            #endif
        } catch where tryVoiceIsolation && MicrophoneInput.isVoiceProcessingStartFailure(error) {
            DiagnosticLog.log(.audio, "voice processing start failed; retrying cleanly with soft gain fallback")
            hardwareVoiceIsolationDisabled = true
            tearDownEngine()
            try installTapAndStart()
            return
        }
        lock.lock()
        if voiceIsolationEnabled {
            let expectedConfig: WhisperGainNormalizer.Config = isolationStatus.isHardwareActive ? .withHardwareAGC : .standard
            if normalizer?.config != expectedConfig {
                let previousGain = normalizer?.currentGain ?? 1.0
                normalizer = WhisperGainNormalizer(config: expectedConfig, initialGain: previousGain)
            }
        }
        lock.unlock()
        tapInstalled = true
        DiagnosticLog.log(.audio, "engine running")
    }
    /// The route changed: rebuild the tap for the new format and carry on, keeping what was already recorded.
    /// The device can take a moment to settle (its format may read as 0 Hz meanwhile), so a failed attempt is retried.
    private func restart() {
        guard !isFinished else { return }
        lock.lock(); restarts += 1; let tooMany = restarts > Self.maxRestarts; lock.unlock()
        DiagnosticLog.log(.audio, "route change \(restarts): rebuilding the capture (engine running: \(engine?.isRunning ?? false))")
        guard !tooMany else { DiagnosticLog.log(.audio, "giving up: too many route changes"); fail(); return }
        tearDownEngine()
        do {
            try startWhenInputSettles()
        } catch {
            tearDownEngine()
            guard !isFinished else { return }
            DiagnosticLog.log(.audio, "giving up: the capture could not be restarted")
            fail()
        }
    }
    private func startWhenInputSettles() throws {
        var attempt = 1
        while true {
            guard !isFinished else { throw CancellationError() }
            do {
                try installTapAndStart()
                return
            } catch {
                DiagnosticLog.log(.audio, "capture attempt \(attempt) failed: \(DiagnosticLog.describe(error))")
                guard attempt < Self.restartAttempts else { throw error }
                attempt += 1
                Thread.sleep(forTimeInterval: Self.restartDelay)
            }
        }
    }
    /// Stops and drops the current engine, its tap and its route-change observer. Must run on `control`.
    private func tearDownEngine() {
        removeObserver()
        guard let engine else { return }
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        self.engine = nil
    }
    private var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return stopped || failure != nil }
    private func fail() {
        lock.lock(); if failure == nil { failure = DictationError(.microphoneChanged, "The microphone changed during recording.") }; lock.unlock()
    }
    func stop() async throws -> Output {
        let alreadyStopped = lock.withLock { let was = stopped; stopped = true; return was }
        removeObserver()
        if !alreadyStopped {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                control.async { [self] in
                    tearDownEngine()
                    #if os(iOS)
                    MicrophoneInput.deactivateSession()
                    #endif
                    continuation.resume()
                }
            }
            levels.send(0)
        }
        return try lock.withLock {
            let finalChunk = chunker?.finish()
            let total = totalSamplesCaptured
            DiagnosticLog.log(.audio, "capture stopped · \(total) samples (\(String(format: "%.1f", Double(total) / Double(PipelineRules.sampleRate))) s of audio) over \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) s · route changes: \(restarts) · failed: \(failure != nil)")
            if let failure { throw failure }
            return Output(samples: samples, finalChunk: finalChunk, totalSamples: total)
        }
    }
    private func removeObserver() {
        lock.lock(); let observer = self.observer; self.observer = nil; lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

public actor DictationPipeline {
    /// The longest non-streaming recording in seconds, so the UI and the capture limit cannot disagree.
    public static let maximumDuration = TimeInterval(PipelineRules.maximumSamples / PipelineRules.sampleRate)
    /// The longest streaming recording in seconds, when audio chunks are flushed as they finish transcribing.
    public static let streamingMaximumDuration = TimeInterval(PipelineRules.streamingMaximumSamples / PipelineRules.sampleRate)
    let progressEvents = Broadcast<PrepareProgress>()
    private let levelEvents = Broadcast<Float>(0)
    private let stateEvents = Broadcast<DictationState>(.idle)
    private let pipelineEvents = Broadcast<PipelineEvent>()
    private let partialTranscriptEvents = Broadcast<String>("")
    private let liveTranscriptEvents = Broadcast<LiveTranscriptUpdate>(.empty)
    var currentState: DictationState = .idle
    private enum SpeechEngine: Sendable {
        case parakeet(AsrManager, AsrModels)
        case cohere(CoherePipeline, CoherePipeline.LoadedModels)
    }
    private var speechEngine: SpeechEngine?
    private var speechReady = false
    private var tidierPrepared = false
    private var capture: Capture?
    private var pendingCapture: Capture?
    private var streamingSession: StreamingTranscriptionSession?
    private var liveRollingSession: LiveRollingTranscriptionSession?
    private var tidier: any TextTidying
    /// At most one secondary tidier kept warm for custom multilingual fallback or on-demand re-clean.
    var auxiliaryTidier: (model: CleanupModel, tidier: any TextTidying, prepared: Bool)?
    var auxiliaryGeneration = 0
    /// False when a tidier was injected (tests), in which case `setCleanupModel` leaves it alone.
    let swappableTidier: Bool
    /// Optional speech-loader override used by unit tests to exercise `prepare()` without downloading FluidAudio models.
    private let loadSpeechOverride: (@Sendable (SpeechModel) async throws -> Void)?
    /// Optional auxiliary tidier factory used by unit tests to exercise fallback routing and `reclean(rawText:using:)`.
    let tidierFactory: (@Sendable (CleanupModel) -> any TextTidying)?
    /// Optional override for whether the custom GGUF fallback is installed on disk (unit tests).
    let customFallbackInstalledOverride: Bool?
    let languageDetector: LanguageRouter.Detector
    /// Cached rewrite engine when rewriting does not reuse the active `tidier` (Apple Foundation Models or fallback custom GGUF).
    private var cachedRewriter: (backend: VoiceRewriteBackend, engine: any TextRewriting, prepared: Bool)?
    /// Injectable backend predicates and factory so unit tests can exercise resolution without Apple Intelligence or GGUF files on disk.
    private let appleRewriteAvailability: @Sendable () -> AppleFoundationModelsAvailability
    private let customRewriteModelInstalled: @Sendable () -> Bool
    private let makeRewriter: @Sendable (VoiceRewriteBackend) -> any TextRewriting
    var cleanupModel = CleanupModel.corvanibTagger68M
    let dictionary: DictionaryStore?
    var cleanupEnabled = true
    var cleanupLevel = CleanupLevel.balanced
    var autoRouteCleanupByLanguage = true
    var useCustomCleanupFallback = false
    private var preferredInputDeviceUID: String?
    private var voiceIsolationEnabled = false
    private var streamingEnabled = true
    private var liveInFieldStreaming = false
    private var activeCohereTranscriptMode: SpeechTranscriptMode?
    var speechModel = SpeechModel.parakeetV3
    private var transcriptMode = SpeechTranscriptMode.verbatim
    var speechLanguage = SpeechLanguage.auto
    var fuzzyDictionaryMatching = true
    /// Bumped whenever the loaded models change, so a prepare() that finishes late can tell it is stale.
    private var modelGeneration = 0
    /// Bumped by every start(), stop() and cancel(), so a start() still waiting for the microphone can tell it was overtaken.
    private var startToken = 0
    /// True while an external caller (such as Murder Mode) is actively sharing the speech engine or microphone.
    private var externalBusy = false
    /// Active `transcribeForMeeting` calls in flight, preventing idle unload mid-inference.
    private var activeExternalTranscriptions = 0
    private static let emptyResult = DictationResult(raw: "", final: "")
    public init(cleanupModel: CleanupModel = .corvanibTagger68M, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true, autoRouteCleanupByLanguage: Bool = true, useCustomCleanupFallback: Bool = false) {
        self.cleanupModel = cleanupModel; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled; self.autoRouteCleanupByLanguage = autoRouteCleanupByLanguage; self.useCustomCleanupFallback = useCustomCleanupFallback
        tidier = cleanupModel.makeTidier(); swappableTidier = true; dictionary = nil; loadSpeechOverride = nil; tidierFactory = nil; customFallbackInstalledOverride = nil; languageDetector = LanguageRouter.defaultDetector
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    public init(tidier: any TextTidying, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true) {
        self.tidier = tidier; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled
        swappableTidier = false; dictionary = nil; loadSpeechOverride = nil; tidierFactory = nil; customFallbackInstalledOverride = nil; languageDetector = LanguageRouter.defaultDetector
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    public init(dictionary: DictionaryStore, cleanupModel: CleanupModel = .corvanibTagger68M, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, preferredInputDeviceUID: String? = nil, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true, autoRouteCleanupByLanguage: Bool = true, useCustomCleanupFallback: Bool = false, fuzzyDictionaryMatching: Bool = true) {
        self.dictionary = dictionary; self.cleanupModel = cleanupModel; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.preferredInputDeviceUID = preferredInputDeviceUID; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled; self.autoRouteCleanupByLanguage = autoRouteCleanupByLanguage; self.useCustomCleanupFallback = useCustomCleanupFallback; self.fuzzyDictionaryMatching = fuzzyDictionaryMatching
        tidier = cleanupModel.makeTidier(); swappableTidier = true; loadSpeechOverride = nil; tidierFactory = nil; customFallbackInstalledOverride = nil; languageDetector = LanguageRouter.defaultDetector
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    public init(dictionary: DictionaryStore, tidier: any TextTidying, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true) {
        self.dictionary = dictionary; self.tidier = tidier; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled
        swappableTidier = false; loadSpeechOverride = nil; tidierFactory = nil; customFallbackInstalledOverride = nil; languageDetector = LanguageRouter.defaultDetector
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    init(tidier: any TextTidying, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true, loadSpeech: @escaping @Sendable (SpeechModel) async throws -> Void) {
        self.tidier = tidier; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled
        swappableTidier = false; dictionary = nil; loadSpeechOverride = loadSpeech; tidierFactory = nil; customFallbackInstalledOverride = nil; languageDetector = LanguageRouter.defaultDetector
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    init(routingTidier tidier: any TextTidying, cleanupModel: CleanupModel = .corvanibTagger68M, dictionary: DictionaryStore? = nil, speechModel: SpeechModel = .parakeetV3, cleanupEnabled: Bool = true, cleanupLevel: CleanupLevel = .balanced, transcriptMode: SpeechTranscriptMode = .verbatim, speechLanguage: SpeechLanguage = .auto, voiceIsolationEnabled: Bool = false, streamingEnabled: Bool = true, autoRouteCleanupByLanguage: Bool = true, useCustomCleanupFallback: Bool = false, customFallbackInstalled: Bool? = nil, languageDetector: @escaping LanguageRouter.Detector = LanguageRouter.defaultDetector, tidierFactory: (@Sendable (CleanupModel) -> any TextTidying)? = nil) {
        self.tidier = tidier; self.cleanupModel = cleanupModel; self.dictionary = dictionary; self.speechModel = speechModel; self.cleanupEnabled = cleanupEnabled; self.cleanupLevel = cleanupLevel; self.transcriptMode = transcriptMode; self.speechLanguage = speechLanguage; self.voiceIsolationEnabled = voiceIsolationEnabled; self.streamingEnabled = streamingEnabled; self.autoRouteCleanupByLanguage = autoRouteCleanupByLanguage; self.useCustomCleanupFallback = useCustomCleanupFallback; self.customFallbackInstalledOverride = customFallbackInstalled; self.languageDetector = languageDetector; self.tidierFactory = tidierFactory; self.loadSpeechOverride = nil
        swappableTidier = false
        appleRewriteAvailability = { VoiceRewriteModelResolver.currentAppleAvailability() }
        customRewriteModelInstalled = { VoiceRewriteModelResolver.isCustomModelInstalled() }
        makeRewriter = { VoiceRewriteModelResolver.makeRewriter(for: $0) }
    }
    init(
        cleanupModel: CleanupModel,
        tidier: any TextTidying,
        swappableTidier: Bool = true,
        appleRewriteAvailability: @escaping @Sendable () -> AppleFoundationModelsAvailability = { .deviceNotEligible },
        customRewriteModelInstalled: @escaping @Sendable () -> Bool = { false },
        makeRewriter: @escaping @Sendable (VoiceRewriteBackend) -> any TextRewriting
    ) {
        self.cleanupModel = cleanupModel; self.tidier = tidier; self.swappableTidier = swappableTidier
        self.dictionary = nil; self.loadSpeechOverride = nil; self.tidierFactory = nil; self.customFallbackInstalledOverride = nil; self.languageDetector = LanguageRouter.defaultDetector
        self.appleRewriteAvailability = appleRewriteAvailability
        self.customRewriteModelInstalled = customRewriteModelInstalled
        self.makeRewriter = makeRewriter
    }
    public var isSpeechLoaded: Bool { speechReady }
    /// The speech model currently configured on this pipeline.
    public var activeSpeechModel: SpeechModel { speechModel }
    /// Marks the pipeline as busy for an external consumer (such as Murder Mode) so idle unload skips freeing models
    /// and quick dictation avoids contending for the microphone.
    public func setExternalBusy(_ busy: Bool) {
        guard busy != externalBusy else { return }
        externalBusy = busy
        DiagnosticLog.log(.pipeline, "external busy \(busy ? "on" : "off")")
    }
    public var isExternalBusy: Bool { externalBusy }
    /// Switch the clean-up pass on or off; turning it off unloads the clean-up model to free GPU memory.
    public func setCleanupEnabled(_ enabled: Bool) async {
        guard enabled != cleanupEnabled else { return }
        cleanupEnabled = enabled
        if enabled {
            await unloadAuxiliaryCleanup(cleanupModel)
        } else {
            tidierPrepared = false
            await tidier.unload()
            await unloadAuxiliaryCleanup()
        }
    }
    public func setCleanupLevel(_ level: CleanupLevel) { cleanupLevel = level }
    /// Transcript mode for Cohere Transcribe 2.0 models (verbatim or clean). Takes effect on the next dictation without reloading.
    public func setTranscriptMode(_ mode: SpeechTranscriptMode) { transcriptMode = mode }
    /// Language hint for Cohere Transcribe 2.0 models (`.auto` detects the language). Takes effect on the next dictation without reloading.
    public func setSpeechLanguage(_ language: SpeechLanguage) { speechLanguage = language }
    /// Enables or disables phonetic/fuzzy dictionary matching for the next dictation.
    public func setFuzzyDictionaryMatching(_ enabled: Bool) { fuzzyDictionaryMatching = enabled }
    /// The microphone to pin, or nil for the system default. Takes effect from the next recording.
    public func setInputDeviceUID(_ uid: String?) { preferredInputDeviceUID = uid }
    /// Enables Voice Isolation / Whisper mode (hardware VPIO + AGC when supported, plus soft gain normalization). Takes effect from the next recording.
    public func setVoiceIsolationEnabled(_ enabled: Bool) { voiceIsolationEnabled = enabled }
    /// Enables or disables VAD-chunked background streaming transcription. Takes effect from the next recording.
    public func setStreamingEnabled(_ enabled: Bool) { streamingEnabled = enabled }
    /// Enables or disables low-latency live in-field streaming (rolling-tail ASR hypotheses + live `TaggerTidier` cleanup).
    /// Takes effect from the next recording unless overridden per call in `start(liveStreaming:)`.
    public func setLiveInFieldStreaming(_ enabled: Bool) { liveInFieldStreaming = enabled }
    /// Current recording duration ceiling based on whether streaming chunking is active.
    public var activeMaximumDuration: TimeInterval { (streamingEnabled || liveInFieldStreaming) ? Self.streamingMaximumDuration : Self.maximumDuration }
    /// Choosing a different speech model unloads the current one; call `prepare()` to load it.
    public func setSpeechModel(_ model: SpeechModel) { if model != speechModel { speechModel = model; speechEngine = nil; speechReady = false; modelGeneration &+= 1 } }
    /// Choosing a different clean-up model unloads the current one; call `prepare()` to download and load the new one.
    /// `reload` rebuilds the tidier even for the same model, for a custom model whose file changed.
    public func setCleanupModel(_ model: CleanupModel, reload: Bool = false) async {
        guard swappableTidier, reload || model != cleanupModel else { return }
        modelGeneration &+= 1
        tidierPrepared = false
        await tidier.unload()
        await unloadAuxiliaryCleanup(model)
        if model == .custom || reload {
            await unloadFallbackRewriter(ifMatching: .custom)
        }
        cleanupModel = model; tidier = model.makeTidier()
    }
    public func unloadSpeech() { speechEngine = nil; speechReady = false; modelGeneration &+= 1 }
    public func unloadCleanup() async {
        modelGeneration &+= 1; tidierPrepared = false
        await tidier.unload()
        await unloadAuxiliaryCleanup()
        await unloadFallbackRewriter()
    }
    /// Unloads the cached rewrite engine if it matches `model` (only `.custom` backs a GGUF rewriter),
    /// or unconditionally when `model` is `nil`.
    public func unloadFallbackRewriter(ifMatching model: CleanupModel? = nil) async {
        guard let current = cachedRewriter else { return }
        if let model {
            guard model == .custom, current.backend == .customModel else { return }
        }
        cachedRewriter = nil
        await current.engine.unload()
    }
    /// Whether an on-device rewrite backend (Apple Foundation Models or custom GGUF) is available for Voice Rewrite.
    public var canRewrite: Bool {
        if !swappableTidier, tidier is any TextRewriting { return true }
        return VoiceRewriteModelResolver.resolve(
            appleAvailability: appleRewriteAvailability(),
            customModelInstalled: customRewriteModelInstalled()
        ) != nil
    }
    /// Frees both models to give the memory back, but only while nothing is recording, transcribing or loading.
    /// The files stay on disk; `prepare()` loads them again. Returns whether anything was unloaded.
    @discardableResult
    public func unloadIfIdle(reason: String) async -> Bool {
        let busyExternally = externalBusy || activeExternalTranscriptions > 0
        guard PipelineRules.canUnload(in: currentState, externalBusy: busyExternally) else {
            DiagnosticLog.log(.models, "unload skipped (\(reason)): busy · state \(currentState) · external \(busyExternally)")
            return false
        }
        DiagnosticLog.log(.models, "unloading (\(reason)) · \(DiagnosticLog.memory())")
        // Cleared before the first await so a start() that gets in during the unload sees no models rather than half of them.
        speechEngine = nil; speechReady = false; tidierPrepared = false; modelGeneration &+= 1
        let fallback = cachedRewriter
        cachedRewriter = nil
        await tidier.unload()
        await unloadAuxiliaryCleanup()
        if let fallback { await fallback.engine.unload() }
        DiagnosticLog.log(.models, "unloaded · \(DiagnosticLog.memory())")
        return true
    }
    /// Whether the speech model is loaded, which is what `start()` needs.
    public var isLoaded: Bool { speechEngine != nil || speechReady }
    /// Whether both speech and any enabled clean-up model are already prepared in memory.
    public var isPrepared: Bool { speechReady && (!cleanupEnabled || tidierPrepared) }
    public var progress: AsyncStream<PrepareProgress> { progressEvents.stream() }
    public var audioLevel: AsyncStream<Float> { levelEvents.stream() }
    public var state: AsyncStream<DictationState> { stateEvents.stream() }
    /// Recording events the app has to act on, such as the recording hitting its maximum length.
    public var events: AsyncStream<PipelineEvent> { pipelineEvents.stream() }
    /// Live stitched partial transcript emitted as VAD chunks finish transcribing during recording.
    public var partialTranscriptStream: AsyncStream<String> { partialTranscriptEvents.stream() }
    /// Structured live transcript updates (committed prefix + volatile tail + refined full text) emitted during active recording.
    public var liveTranscriptStream: AsyncStream<LiveTranscriptUpdate> { liveTranscriptEvents.stream() }
    func setState(_ value: DictationState) {
        currentState = value; stateEvents.send(value)
        if case .error(let error) = value { DiagnosticLog.log(.pipeline, "state error · \(error.kind): \(error.message)") }
        else { DiagnosticLog.log(.pipeline, "state \(value)") }
    }
    /// A failure the app can switch on: our own errors keep their kind, anything from another layer becomes `.other`.
    private static func published(_ error: Error) -> DictationError {
        if let error = error as? DictationError { return error }
        return DictationError(.other, error.localizedDescription)
    }
    public func prepare() async throws {
        guard currentState == .idle || isError else { throw DictationError(.busy, "Dictation is busy.") }
        let needsSpeech = !speechReady
        let needsCleanup = cleanupEnabled && !tidierPrepared
        if !needsSpeech && !needsCleanup {
            if isError { setState(.idle) }
            return
        }
        let generation = modelGeneration
        setState(.preparing)
        let began = Date()
        func took() -> String { String(format: "%.1f s", Date().timeIntervalSince(began)) }
        let speechInstalled = speechModel.isInstalled
        let cleanupInstalled = cleanupModel.isInstalled
        DiagnosticLog.log(.models, "prepare begin · speech \(speechModel.shortName) (installed: \(speechInstalled)) · clean-up \(cleanupEnabled ? cleanupModel.shortName : "off") · \(DiagnosticLog.memory())")
        do {
            let events = progressEvents
            // When both speech and clean-up models are already on disk (or speech is overridden in tests),
            // load them concurrently so Core ML ANE speech load and CPU tagger load overlap instead of serializing.
            let canLoadInParallel = needsSpeech && needsCleanup && (loadSpeechOverride != nil || (speechInstalled && cleanupInstalled))
            if canLoadInParallel {
                let speech = speechModel
                let speechName = speech.shortName
                let cleanup = cleanupModel
                let cleanupName = cleanup.shortName
                let activeTidier = self.tidier
                let speechOverride = self.loadSpeechOverride

                progressEvents.send(.init(phase: "Preparing \(speechName)", target: .speech(speech), stage: .preparing))
                async let loadedSpeechEngine = Self.loadSpeechEngine(
                    for: speech,
                    loadSpeechOverride: speechOverride,
                    events: events,
                    began: began
                )
                async let cleanupLoad: Void = activeTidier.prepare(progress: {
                    events.send(.init(phase: "Downloading \(cleanupName)", fractionCompleted: $0, target: .cleanup(cleanup), stage: .downloading))
                })

                let engine = try await loadedSpeechEngine
                try await cleanupLoad
                try ensureCurrent(generation)
                if let engine {
                    self.speechEngine = engine
                }
                speechReady = true
                if cleanupEnabled {
                    tidierPrepared = true
                } else {
                    await tidier.unload()
                }
            } else {
                if needsSpeech {
                    let speech = speechModel
                    let speechName = speech.shortName
                    progressEvents.send(.init(phase: "Preparing \(speechName)", target: .speech(speech), stage: .preparing))
                    let engine = try await Self.loadSpeechEngine(
                        for: speech,
                        loadSpeechOverride: loadSpeechOverride,
                        events: events,
                        began: began
                    )
                    try ensureCurrent(generation)
                    if let engine {
                        self.speechEngine = engine
                    }
                    speechReady = true
                }
                if needsCleanup && cleanupEnabled && !tidierPrepared {
                    let cleanup = cleanupModel
                    let cleanupName = cleanup.shortName
                    progressEvents.send(.init(phase: "Loading \(cleanupName)", target: .cleanup(cleanup), stage: .loading))
                    try await tidier.prepare(progress: { events.send(.init(phase: "Downloading \(cleanupName)", fractionCompleted: $0, target: .cleanup(cleanup), stage: .downloading)) })
                    try ensureCurrent(generation)
                    if cleanupEnabled {
                        tidierPrepared = true
                    } else {
                        await tidier.unload()
                    }
                }
            }
            DiagnosticLog.log(.models, "prepare done after \(took()) · \(DiagnosticLog.memory())")
            progressEvents.send(.init(phase: "Ready", fractionCompleted: 1, target: .ready, stage: .ready)); setState(.idle)
        } catch let error as CancellationError {
            // A cancelled prepare is not a failure to show; the caller asked for it.
            DiagnosticLog.log(.models, "prepare cancelled after \(took())")
            setState(.idle); throw error
        } catch {
            if Task.isCancelled {
                DiagnosticLog.log(.models, "prepare cancelled after \(took())")
                setState(.idle); throw CancellationError()
            }
            // A model swapped out from under us is not a failure the user should see as an error.
            DiagnosticLog.log(.models, "prepare failed after \(took()): \(DiagnosticLog.describe(error))")
            guard generation == modelGeneration else { setState(.idle); throw DictationError(.modelChanged, "The model changed while it was loading.") }
            setState(.error(Self.published(error))); throw error
        }
    }

    private static func loadSpeechEngine(
        for speech: SpeechModel,
        loadSpeechOverride: (@Sendable (SpeechModel) async throws -> Void)?,
        events: Broadcast<PrepareProgress>,
        began: Date
    ) async throws -> SpeechEngine? {
        func took() -> String { String(format: "%.1f s", Date().timeIntervalSince(began)) }
        let speechName = speech.shortName
        if let loadSpeechOverride {
            try await loadSpeechOverride(speech)
            return nil
        } else if let asrVersion = speech.asrVersion {
            let models = try await AsrModels.downloadAndLoad(version: asrVersion, progressHandler: { p in
                events.send(.init(phase: "Preparing \(speechName)", fractionCompleted: p.fractionCompleted, target: .speech(speech), stage: .preparing))
            })
            try Task.checkCancellation()
            DiagnosticLog.log(.models, "speech model files ready after \(took()) · \(DiagnosticLog.memory())")
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            try Task.checkCancellation()
            DiagnosticLog.log(.models, "speech model loaded after \(took()) · \(DiagnosticLog.memory())")
            return .parakeet(manager, models)
        } else if let cohereModel = speech.cohereModel {
            let dir = speech.directory
            if !speech.isInstalled {
                try await ModelHub.download(cohereModel.repo, to: ModelStorage.speechFolder, progressHandler: { p in
                    events.send(.init(phase: "Preparing \(speechName)", fractionCompleted: PipelineRules.cohereDownloadFraction(p.fractionCompleted), target: .speech(speech), stage: .preparing))
                })
                try Task.checkCancellation()
            }
            DiagnosticLog.log(.models, "speech model files ready after \(took()) · \(DiagnosticLog.memory())")
            events.send(.init(phase: "Preparing \(speechName)", fractionCompleted: nil, target: .speech(speech), stage: .preparing))
            let models = try await CoherePipeline.loadModels(encoderDir: dir, decoderDir: dir, vocabDir: dir, model: cohereModel)
            try Task.checkCancellation()
            DiagnosticLog.log(.models, "speech model loaded after \(took()) · \(DiagnosticLog.memory())")
            return .cohere(CoherePipeline(), models)
        }
        return nil
    }
    /// Downloads and verifies the active clean-up model on disk without loading it into GPU memory when clean-up is off.
    public func downloadCleanupModel() async throws {
        guard currentState == .idle || isError else { throw DictationError(.busy, "Dictation is busy.") }
        let generation = modelGeneration
        let cleanup = cleanupModel
        let cleanupName = cleanup.shortName
        let events = progressEvents
        setState(.preparing)
        let began = Date()
        func took() -> String { String(format: "%.1f s", Date().timeIntervalSince(began)) }
        DiagnosticLog.log(.models, "cleanup download begin · \(cleanupName) · \(DiagnosticLog.memory())")
        do {
            progressEvents.send(.init(phase: "Downloading \(cleanupName)", target: .cleanup(cleanup), stage: .downloading))
            try await tidier.download(progress: { events.send(.init(phase: "Downloading \(cleanupName)", fractionCompleted: $0, target: .cleanup(cleanup), stage: .downloading)) })
            try ensureCurrent(generation)
            if cleanupEnabled && !tidierPrepared {
                progressEvents.send(.init(phase: "Loading \(cleanupName)", target: .cleanup(cleanup), stage: .loading))
                try await tidier.prepare(progress: { events.send(.init(phase: "Downloading \(cleanupName)", fractionCompleted: $0, target: .cleanup(cleanup), stage: .downloading)) })
                try ensureCurrent(generation)
                if cleanupEnabled { tidierPrepared = true } else { await tidier.unload() }
            }
            DiagnosticLog.log(.models, "cleanup download done after \(took()) · \(DiagnosticLog.memory())")
            progressEvents.send(.init(phase: "Ready", fractionCompleted: 1, target: .ready, stage: .ready)); setState(.idle)
        } catch let error as CancellationError {
            DiagnosticLog.log(.models, "cleanup download cancelled after \(took())")
            setState(.idle); throw error
        } catch {
            DiagnosticLog.log(.models, "cleanup download failed after \(took()): \(DiagnosticLog.describe(error))")
            guard generation == modelGeneration else { setState(.idle); throw DictationError(.modelChanged, "The model changed while it was loading.") }
            setState(.error(Self.published(error))); throw error
        }
    }
    private func ensureCurrent(_ generation: Int) throws {
        guard generation == modelGeneration else { throw DictationError(.modelChanged, "The model changed while it was loading.") }
    }
    var isError: Bool { if case .error = currentState { return true }; return false }
    public func start(liveStreaming: Bool? = nil) async throws {
        guard !externalBusy else { throw DictationError(.busy, "Cannot start dictation while a meeting recording is active.") }
        guard (currentState == .idle || isError), speechEngine != nil else { throw DictationError(.modelsNotReady, "Prepare models before recording, and wait for any current dictation to finish.") }
        startToken &+= 1
        let token = startToken
        setState(.listening)
        do {
            let granted: Bool
            #if os(iOS)
            let permission = AVAudioApplication.shared.recordPermission
            DiagnosticLog.log(.pipeline, "start · iOS record permission \(permission.rawValue) · \(DiagnosticLog.memory())")
            switch permission {
            case .granted:
                granted = true
            case .denied:
                granted = false
            case .undetermined:
                granted = await AVAudioApplication.requestRecordPermission()
            @unknown default:
                granted = await AVAudioApplication.requestRecordPermission()
            }
            #else
            let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
            DiagnosticLog.log(.pipeline, "start · microphone authorization \(authorization.rawValue) (3 = allowed) · \(DiagnosticLog.memory())")
            if authorization == .authorized { granted = true }
            else { granted = await AVCaptureDevice.requestAccess(for: .audio) }
            #endif
            // stop() or cancel() may have run while the permission prompt was up; then this recording is already over.
            guard PipelineRules.isCurrent(start: token, current: startToken) else { DiagnosticLog.log(.pipeline, "start overtaken by a stop or cancel"); return }
            guard granted else { throw DictationError(.microphoneDenied, "Microphone access was denied.") }
            guard let activeEngine = speechEngine else { throw DictationError(.modelsNotReady, "The speech model was unloaded before recording started.") }
            partialTranscriptEvents.send("")
            liveTranscriptEvents.send(.empty)
            let events = pipelineEvents
            let partials = partialTranscriptEvents
            let liveUpdates = liveTranscriptEvents
            let effectiveCohereMode = currentEffectiveCohereMode()
            let useLiveInField = liveStreaming ?? liveInFieldStreaming
            let needsLiveDictionary = streamingEnabled || useLiveInField
            let liveEntries: [DictionaryEntry] = if needsLiveDictionary, let selectedStore = dictionary {
                await MainActor.run { selectedStore.entries }
            } else {
                []
            }
            guard PipelineRules.isCurrent(start: token, current: startToken) else {
                DiagnosticLog.log(.pipeline, "start overtaken while loading dictionary for streaming")
                return
            }

            var session: StreamingTranscriptionSession?
            var liveSession: LiveRollingTranscriptionSession?
            var onChunk: (@Sendable (AudioChunk) -> Void)?
            var onSamples: (@Sendable ([Float]) -> Void)?

            if useLiveInField {
                let model = speechModel
                let mode = effectiveCohereMode
                let language = speechLanguage
                let activeTidier = self.tidier
                let canUseTagger = cleanupEnabled && cleanupModel.isTagger && tidierPrepared
                let tidyHandler: LiveTranscriptRefiner.TidyHandler?
                let seamAwareTidyHandler: LiveTranscriptRefiner.SeamAwareTidyHandler?
                if canUseTagger {
                    let fuzzy = self.fuzzyDictionaryMatching
                    tidyHandler = { @Sendable (text: String, dict: [DictionaryEntry], level: CleanupLevel) async throws -> String in
                        try await activeTidier.tidy(text, dictionary: dict, level: level, chunkSeamUTF16Offsets: [], fuzzyDictionaryMatching: fuzzy)
                    }
                    seamAwareTidyHandler = { @Sendable (text: String, dict: [DictionaryEntry], level: CleanupLevel, seams: [Int]) async throws -> String in
                        try await activeTidier.tidy(text, dictionary: dict, level: level, chunkSeamUTF16Offsets: seams, fuzzyDictionaryMatching: fuzzy)
                    }
                } else {
                    tidyHandler = nil
                    seamAwareTidyHandler = nil
                }
                let refiner = LiveTranscriptRefiner(
                    dictionary: liveEntries,
                    fuzzyDictionaryMatching: fuzzyDictionaryMatching,
                    cleanupEnabled: cleanupEnabled,
                    cleanupModel: cleanupModel,
                    cleanupLevel: cleanupLevel,
                    tidierPrepared: tidierPrepared,
                    speechModel: model,
                    speechLanguage: language,
                    autoRouteCleanupByLanguage: autoRouteCleanupByLanguage,
                    languageDetector: languageDetector,
                    tidyHandler: tidyHandler,
                    seamAwareTidyHandler: seamAwareTidyHandler
                )
                let rollingConfig = LiveRollingConfig.forSpeechModel(model)
                let startedLive = LiveRollingTranscriptionSession(
                    config: rollingConfig,
                    dictionary: liveEntries,
                    preserveLeadingCase: language == .german,
                    refiner: refiner,
                    transcribe: { chunkSamples in
                        try await Self.transcribeSamples(chunkSamples, using: activeEngine, model: model, mode: mode, language: language)
                    },
                    onUpdate: { update in
                        partials.send(update.fullText)
                        liveUpdates.send(update)
                    }
                )
                liveSession = startedLive
                onSamples = { @Sendable samples in startedLive.enqueue(samples) }
                DiagnosticLog.log(.pipeline, "live rolling streaming active · model \(model.shortName) · min \(rollingConfig.minimumHypothesisSamples) samples · step \(rollingConfig.hypothesisStepSamples) samples · tagger live: \(canUseTagger)")
            } else if streamingEnabled {
                let model = speechModel
                let mode = effectiveCohereMode
                let language = speechLanguage
                let chunkSession = StreamingTranscriptionSession(
                    minimumSamples: PipelineRules.minimumSamples,
                    dictionary: liveEntries,
                    preserveLeadingCase: language == .german,
                    transcribe: { chunkSamples in
                        try await Self.transcribeSamples(chunkSamples, using: activeEngine, model: model, mode: mode, language: language)
                    },
                    onPartialTranscript: { text in
                        partials.send(text)
                        liveUpdates.send(LiveTranscriptUpdate(committed: text, volatile: "", fullText: text, isFinal: false))
                    }
                )
                session = chunkSession
                onChunk = { @Sendable chunk in chunkSession.enqueue(chunk) }
            }

            let capture = Capture(
                levels: levelEvents,
                preferredDeviceUID: preferredInputDeviceUID,
                voiceIsolationEnabled: voiceIsolationEnabled,
                streaming: session != nil,
                onChunk: onChunk,
                onSamples: onSamples,
                onLimit: { events.send(.maxDurationReached) }
            )
            pendingCapture = capture
            do {
                try await capture.start()
            } catch {
                if pendingCapture === capture { pendingCapture = nil }
                session?.cancel()
                liveSession?.cancel()
                throw error
            }
            if pendingCapture === capture { pendingCapture = nil }
            // stop() or cancel() may have run while the microphone was opening; drop this capture cleanly.
            guard PipelineRules.isCurrent(start: token, current: startToken) else {
                DiagnosticLog.log(.pipeline, "start overtaken while microphone was opening")
                session?.cancel()
                liveSession?.cancel()
                _ = try? await capture.stop()
                return
            }
            self.streamingSession = session
            self.liveRollingSession = liveSession
            self.activeCohereTranscriptMode = effectiveCohereMode
            self.capture = capture
        } catch let error as CancellationError {
            if PipelineRules.isCurrent(start: token, current: startToken) { setState(.idle) }
            throw error
        } catch {
            guard PipelineRules.isCurrent(start: token, current: startToken) else { return }
            setState(.error(Self.published(error))); throw error
        }
    }
    public func stop() async throws -> DictationResult {
        do {
            guard let (transcribedRaw, chunks, effectiveCohereMode) = try await transcribeActiveRecording() else { return Self.emptyResult }
            let selectedStore = dictionary
            // A dictionary file that failed to load must not cost the user their dictation: carry on with what did load.
            let entries = await MainActor.run { (selectedStore ?? DictionaryStore(watchFile: false)).entries }
            let preserveLeadingCase = chunks.count > 1 ? shouldPreserveLeadingCase(for: transcribedRaw) : false
            let raw = chunks.count > 1
                ? TranscriptStitcher.stitchRaw(chunks, dictionary: entries, preserveLeadingCase: preserveLeadingCase)
                : transcribedRaw
            let corrected = DictionaryReplacer.apply(raw, entries: entries, fuzzyMatching: fuzzyDictionaryMatching)
            DiagnosticLog.log(.pipeline, "dictionary: \(entries.count) entries (fuzzy \(fuzzyDictionaryMatching ? "on" : "off")) · clean-up \(cleanupEnabled ? "on (\(cleanupLevel))" : "off")")
            let pass = try await runCleanupPass(
                corrected: corrected,
                chunks: chunks,
                entries: entries,
                effectiveCohereMode: effectiveCohereMode,
                preserveLeadingCase: preserveLeadingCase
            )
            let cleanupSummary: String
            if let failure = pass.failure { cleanupSummary = "failed: \(failure)" }
            else if let skipped = pass.skippedReason { cleanupSummary = "skipped (\(skipped))" }
            else if let duration = pass.duration { cleanupSummary = String(format: "finished in %.2f s", duration) }
            else { cleanupSummary = "skipped" }
            DiagnosticLog.log(.pipeline, "dictation finished · \(pass.final.count) characters · clean-up \(cleanupSummary)")
            setState(.idle)
            return DictationResult(
                raw: raw,
                afterDictionary: corrected != raw ? corrected : nil,
                final: pass.final,
                cleanupFailure: pass.failure,
                cleanupDuration: pass.duration,
                cleanupSkippedReason: pass.skippedReason,
                routingOutcome: pass.routingOutcome,
                cleanupModelUsed: pass.modelUsed
            )
        } catch let error as CancellationError {
            DiagnosticLog.log(.pipeline, "dictation cancelled")
            setState(.idle); throw error
        } catch { DiagnosticLog.log(.pipeline, "dictation failed: \(DiagnosticLog.describe(error))"); setState(.error(Self.published(error))); throw error }
    }
    /// Stops recording, transcribes the spoken instruction, and rewrites `selectedText` on-device.
    public func stopAndRewrite(selectedText: String) async throws -> DictationResult {
        do {
            guard let (rawInstruction, _, _) = try await transcribeActiveRecording() else { return Self.emptyResult }
            let selectedStore = dictionary
            let entries = await MainActor.run { (selectedStore ?? DictionaryStore(watchFile: false)).entries }
            let instruction = DictionaryReplacer.apply(rawInstruction, entries: entries, fuzzyMatching: fuzzyDictionaryMatching)
            guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DiagnosticLog.log(.pipeline, "voice rewrite skipped: empty instruction")
                setState(.idle)
                return Self.emptyResult
            }
            setState(.rewriting)
            let (rewritten, duration) = try await performRewrite(selectedText, instruction: instruction, entries: entries)
            DiagnosticLog.log(.pipeline, "voice rewrite finished · \(rewritten.count) characters · took \(String(format: "%.2f", duration)) s")
            setState(.idle)
            return DictationResult(raw: selectedText, final: rewritten, cleanupFailure: nil, cleanupDuration: duration)
        } catch let error as CancellationError {
            DiagnosticLog.log(.pipeline, "voice rewrite cancelled")
            setState(.idle); throw error
        } catch {
            DiagnosticLog.log(.pipeline, "voice rewrite failed: \(DiagnosticLog.describe(error))")
            setState(.error(Self.published(error))); throw error
        }
    }
    /// Rewrites `selectedText` according to `instruction` using the active GGUF LLM or an installed fallback GGUF LLM.
    public func rewrite(_ selectedText: String, instruction: String, dictionary explicitDictionary: [DictionaryEntry]? = nil) async throws -> String {
        guard currentState == .idle || isError else { throw DictationError(.busy, "Dictation is busy.") }
        setState(.rewriting)
        do {
            let entries: [DictionaryEntry]
            if let explicitDictionary {
                entries = explicitDictionary
            } else {
                let selectedStore = dictionary
                entries = await MainActor.run { (selectedStore ?? DictionaryStore(watchFile: false)).entries }
            }
            let (rewritten, duration) = try await performRewrite(selectedText, instruction: instruction, entries: entries)
            DiagnosticLog.log(.pipeline, "voice rewrite finished · \(rewritten.count) characters · took \(String(format: "%.2f", duration)) s")
            setState(.idle)
            return rewritten
        } catch let error as CancellationError {
            DiagnosticLog.log(.pipeline, "voice rewrite cancelled")
            setState(.idle); throw error
        } catch {
            DiagnosticLog.log(.pipeline, "voice rewrite failed: \(DiagnosticLog.describe(error))")
            setState(.error(Self.published(error))); throw error
        }
    }
    private func transcribeActiveRecording() async throws -> (raw: String, chunks: [TranscribedChunk], effectiveCohereMode: SpeechTranscriptMode)? {
        // A stop with nothing recording at all is a no-op, not an error.
        guard currentState == .listening else { return nil }
        // A stop can also arrive while start() is still waiting for the microphone; then there is nothing to transcribe.
        guard let capture else {
            startToken &+= 1
            let pending = pendingCapture
            pendingCapture = nil
            let pendingSession = self.streamingSession
            self.streamingSession = nil
            let pendingLiveSession = self.liveRollingSession
            self.liveRollingSession = nil
            self.activeCohereTranscriptMode = nil
            pendingSession?.cancel()
            pendingLiveSession?.cancel()
            partialTranscriptEvents.send("")
            liveTranscriptEvents.send(.empty)
            if let pending { _ = try? await pending.stop() }
            setState(.idle)
            return nil
        }
        setState(.transcribing); self.capture = nil
        let session = self.streamingSession
        self.streamingSession = nil
        let liveSession = self.liveRollingSession
        self.liveRollingSession = nil
        let effectiveCohereMode = self.activeCohereTranscriptMode ?? currentEffectiveCohereMode()
        self.activeCohereTranscriptMode = nil
        defer {
            session?.cancel()
            liveSession?.cancel()
            partialTranscriptEvents.send("")
            liveTranscriptEvents.send(.empty)
        }
        let captured = try await capture.stop()
        try Task.checkCancellation()
        // An accidental tap of the hotkey is not an error, it is just nothing to transcribe.
        guard PipelineRules.isTranscribable(captured.totalSamples) else {
            session?.cancel()
            liveSession?.cancel()
            DiagnosticLog.log(.pipeline, "recording too short to transcribe (\(captured.totalSamples) samples)")
            setState(.idle)
            return nil
        }
        let transcribeStart = Date()
        let raw: String
        let chunks: [TranscribedChunk]
        if let liveSession {
            DiagnosticLog.log(.pipeline, "finishing live rolling streaming · \(captured.totalSamples) total samples · \(DiagnosticLog.memory())")
            let result = try await withTaskCancellationHandler {
                try await liveSession.finishWithChunks()
            } onCancel: {
                liveSession.cancel()
            }
            if result.text.isEmpty, !captured.samples.isEmpty, let speechEngine {
                DiagnosticLog.log(.pipeline, "live rolling stream returned empty on short clip (\(captured.samples.count) samples); falling back to batch transcribe")
                raw = try await Self.transcribeSamples(captured.samples, using: speechEngine, model: speechModel, mode: effectiveCohereMode, language: speechLanguage)
                chunks = []
            } else {
                raw = result.text
                chunks = result.chunks
            }
            DiagnosticLog.log(.pipeline, "live rolling streaming finished in \(String(format: "%.2f", Date().timeIntervalSince(transcribeStart))) s · \(liveSession.chunksTranscribed) chunk(s) · \(raw.count) characters · \(DiagnosticLog.memory())")
        } else if let session {
            if let finalChunk = captured.finalChunk {
                session.enqueue(finalChunk)
            }
            DiagnosticLog.log(.pipeline, "finishing streaming transcription · \(captured.totalSamples) total samples · tail \(captured.finalChunk?.samples.count ?? 0) samples · \(DiagnosticLog.memory())")
            let result = try await withTaskCancellationHandler {
                try await session.finishWithChunks()
            } onCancel: {
                session.cancel()
            }
            raw = result.text
            chunks = result.chunks
            DiagnosticLog.log(.pipeline, "streaming finished in \(String(format: "%.2f", Date().timeIntervalSince(transcribeStart))) s · \(session.chunksTranscribed) chunk(s) · \(raw.count) characters · \(DiagnosticLog.memory())")
        } else {
            guard let speechEngine else { throw DictationError(.modelsNotReady, "The speech model was unloaded during recording.") }
            DiagnosticLog.log(.pipeline, "transcribing \(captured.samples.count) samples · \(DiagnosticLog.memory())")
            raw = try await Self.transcribeSamples(captured.samples, using: speechEngine, model: speechModel, mode: effectiveCohereMode, language: speechLanguage)
            chunks = []
            DiagnosticLog.log(.pipeline, "transcribed in \(String(format: "%.2f", Date().timeIntervalSince(transcribeStart))) s · \(raw.count) characters · \(DiagnosticLog.memory())")
        }
        try Task.checkCancellation()
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setState(.idle)
            return nil
        }
        return (raw, chunks, effectiveCohereMode)
    }
    private func shouldPreserveLeadingCase(for text: String) -> Bool {
        if speechLanguage == .german { return true }
        guard speechLanguage == .auto else { return false }
        guard let code = LanguageRouter.detectLanguage(in: text, explicitLanguage: .auto, detect: languageDetector)?.code.lowercased() else {
            return false
        }
        return code == "de" || code.hasPrefix("de-") || code.hasPrefix("de_")
    }
    private func currentEffectiveCohereMode() -> SpeechTranscriptMode {
        LanguageRouter.effectiveCohereTranscriptMode(
            configured: transcriptMode,
            speechModel: speechModel,
            speechLanguage: speechLanguage,
            cleanupEnabled: cleanupEnabled,
            cleanupModel: cleanupModel,
            autoRouteByLanguage: autoRouteCleanupByLanguage,
            customFallbackAvailable: isCustomFallbackAvailable
        )
    }
    /// Transcribes a 16 kHz mono meeting chunk using the shared speech engine without mutating quick-dictation state.
    /// Returns word-level timestamps for Parakeet models and text-only output for Cohere models.
    public func transcribeForMeeting(_ samples: [Float]) async throws -> TimedTranscription {
        guard currentState != .listening && currentState != .transcribing else {
            throw DictationError(.busy, "Quick dictation is currently active.")
        }
        if speechEngine == nil {
            guard currentState == .idle || isError else {
                throw DictationError(.modelsNotReady, "Speech model is not ready.")
            }
            try await prepare()
        }
        guard let activeEngine = speechEngine else {
            throw DictationError(.modelsNotReady, "Speech model is not loaded.")
        }
        guard PipelineRules.isTranscribable(samples.count) else {
            return TimedTranscription(text: "", words: [])
        }
        let model = speechModel
        let mode = currentEffectiveCohereMode()
        let language = speechLanguage
        activeExternalTranscriptions += 1
        defer { activeExternalTranscriptions -= 1 }
        return try await Self.transcribeSamplesTimed(
            samples,
            using: activeEngine,
            model: model,
            mode: mode,
            language: language
        )
    }
    private static func transcribeSamplesTimed(
        _ samples: [Float],
        using speechEngine: SpeechEngine,
        model: SpeechModel,
        mode: SpeechTranscriptMode,
        language: SpeechLanguage
    ) async throws -> TimedTranscription {
        switch speechEngine {
        case .parakeet(let manager, _):
            var decoderState = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(samples, decoderState: &decoderState)
            let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = (result.tokenTimings.map { buildWordTimings(from: $0) } ?? []).map {
                TimedWord(word: $0.word, startTime: $0.startTime, endTime: $0.endTime)
            }
            return TimedTranscription(text: trimmed, words: words)
        case .cohere(let coherePipeline, let models):
            DiagnosticLog.log(.pipeline, "cohere meeting transcribe · model \(model.shortName) · mode \(mode.rawValue) · language \(language.rawValue)")
            let result = try await coherePipeline.transcribeLong(
                audio: samples,
                models: models,
                language: language.cohereLanguage,
                transcriptMode: mode.cohereMode
            )
            if result.cappedWindows > 0 {
                DiagnosticLog.log(.pipeline, "cohere meeting transcribe hit decode cap on \(result.cappedWindows) window(s)")
            }
            return TimedTranscription(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), words: [])
        }
    }
    private static func transcribeSamples(
        _ samples: [Float],
        using speechEngine: SpeechEngine,
        model: SpeechModel,
        mode: SpeechTranscriptMode,
        language: SpeechLanguage
    ) async throws -> String {
        switch speechEngine {
        case .parakeet(let manager, _):
            var decoderState = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            return try await manager.transcribe(samples, decoderState: &decoderState).text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .cohere(let coherePipeline, let models):
            DiagnosticLog.log(.pipeline, "cohere transcribe · model \(model.shortName) · mode \(mode.rawValue) · language \(language.rawValue)")
            let result = try await coherePipeline.transcribeLong(
                audio: samples,
                models: models,
                language: language.cohereLanguage,
                transcriptMode: mode.cohereMode
            )
            if result.cappedWindows > 0 {
                DiagnosticLog.log(.pipeline, "cohere transcribe hit decode cap on \(result.cappedWindows) window(s)")
            }
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    private func performRewrite(_ selectedText: String, instruction: String, entries: [DictionaryEntry]) async throws -> (text: String, duration: TimeInterval) {
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationError(.noSelectedText, "Select some text before running Voice Rewrite.")
        }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (selectedText, 0)
        }
        let started = Date()
        let generation = modelGeneration
        if !swappableTidier, let rewriter = tidier as? any TextRewriting {
            if !tidierPrepared {
                try await rewriter.prepare(progress: { _ in })
                if generation == modelGeneration { tidierPrepared = true }
            }
            let output = try await rewriter.rewrite(selectedText, instruction: instruction, dictionary: entries)
            return (output, Date().timeIntervalSince(started))
        }
        let availability = appleRewriteAvailability()
        let customInstalled = customRewriteModelInstalled()
        guard let targetBackend = VoiceRewriteModelResolver.resolve(
            appleAvailability: availability,
            customModelInstalled: customInstalled
        ) else {
            throw VoiceRewriteModelResolver.unavailableError(for: availability)
        }
        do {
            let output = try await runRewrite(
                using: targetBackend,
                selectedText: selectedText,
                instruction: instruction,
                entries: entries,
                generation: generation
            )
            return (output, Date().timeIntervalSince(started))
        } catch let fallbackError as VoiceRewriteFallbackEligibleError {
            guard targetBackend == .appleFoundationModels, customInstalled else {
                throw fallbackError.underlying
            }
            DiagnosticLog.log(.cleanup, "voice rewrite: Apple Foundation Models failed (\(fallbackError.localizedDescription)); falling back to custom model")
            let output = try await runRewrite(
                using: .customModel,
                selectedText: selectedText,
                instruction: instruction,
                entries: entries,
                generation: generation
            )
            return (output, Date().timeIntervalSince(started))
        }
    }
    private func runRewrite(
        using backend: VoiceRewriteBackend,
        selectedText: String,
        instruction: String,
        entries: [DictionaryEntry],
        generation: Int
    ) async throws -> String {
        if backend == .customModel, cleanupModel == .custom, let rewriter = tidier as? any TextRewriting {
            if !tidierPrepared {
                try await rewriter.prepare(progress: { _ in })
                if generation == modelGeneration { tidierPrepared = true }
            }
            return try await rewriter.rewrite(selectedText, instruction: instruction, dictionary: entries)
        }
        let engine: any TextRewriting
        var isPrepared: Bool
        if let cached = cachedRewriter, cached.backend == backend {
            engine = cached.engine
            isPrepared = cached.prepared
        } else {
            await unloadFallbackRewriter()
            let created = makeRewriter(backend)
            cachedRewriter = (backend: backend, engine: created, prepared: false)
            engine = created
            isPrepared = false
        }
        if !isPrepared {
            DiagnosticLog.log(.models, "preparing rewrite backend \(backend.shortName) · \(DiagnosticLog.memory())")
            try await engine.prepare(progress: { _ in })
            if generation == modelGeneration, cachedRewriter?.backend == backend {
                cachedRewriter = (backend: backend, engine: engine, prepared: true)
            }
        }
        return try await engine.rewrite(selectedText, instruction: instruction, dictionary: entries)
    }
    /// Abandons the current recording without transcribing it.
    public func cancel() async {
        // Past this point the audio is already being transcribed; only a recording can be abandoned.
        guard currentState == .listening else { return }
        DiagnosticLog.log(.pipeline, "recording cancelled")
        startToken &+= 1
        let active = capture ?? pendingCapture
        capture = nil
        pendingCapture = nil
        let session = streamingSession
        streamingSession = nil
        let liveSession = liveRollingSession
        liveRollingSession = nil
        activeCohereTranscriptMode = nil
        session?.cancel()
        liveSession?.cancel()
        partialTranscriptEvents.send("")
        liveTranscriptEvents.send(.empty)
        if let active { _ = try? await active.stop() }
        if currentState == .listening { setState(.idle) }
    }
    /// Ensures the clean-up model is prepared before tidying; a failed load or tidy still falls back to `text`.
    func tidyPrepared(
        _ text: String,
        dictionary: [DictionaryEntry],
        level: CleanupLevel,
        chunkSeamUTF16Offsets: [Int] = [],
        fuzzyDictionaryMatching: Bool = true
    ) async throws -> (text: String, failure: String?, duration: TimeInterval) {
        if !tidierPrepared {
            let started = Date()
            let cleanup = cleanupModel
            let cleanupName = cleanup.shortName
            let events = progressEvents
            let generation = modelGeneration
            do {
                try await tidier.prepare(progress: { events.send(.init(phase: "Downloading \(cleanupName)", fractionCompleted: $0, target: .cleanup(cleanup), stage: .downloading)) })
                if generation == modelGeneration && cleanupEnabled { tidierPrepared = true }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return (text, error.localizedDescription, Date().timeIntervalSince(started))
            }
        }
        return try await Self.tidy(
            text,
            using: tidier,
            dictionary: dictionary,
            level: level,
            chunkSeamUTF16Offsets: chunkSeamUTF16Offsets,
            fuzzyDictionaryMatching: fuzzyDictionaryMatching
        )
    }
    /// A failed clean-up must never lose the dictation: fall back to the transcript and say why.
    static func tidy(
        _ text: String,
        using tidier: any TextTidying,
        dictionary: [DictionaryEntry],
        level: CleanupLevel,
        chunkSeamUTF16Offsets: [Int] = [],
        fuzzyDictionaryMatching: Bool = true
    ) async throws -> (text: String, failure: String?, duration: TimeInterval) {
        let started = Date()
        do {
            let cleaned = try await tidier.tidy(
                text,
                dictionary: dictionary,
                level: level,
                chunkSeamUTF16Offsets: chunkSeamUTF16Offsets,
                fuzzyDictionaryMatching: fuzzyDictionaryMatching
            )
            return (cleaned, nil, Date().timeIntervalSince(started))
        }
        catch is CancellationError { throw CancellationError() }
        catch { return (text, error.localizedDescription, Date().timeIntervalSince(started)) }
    }
}
