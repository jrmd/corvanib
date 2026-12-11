import AVFoundation
import Darwin
import Foundation

public enum MeetingAudioConstants {
    public static let sampleRate = 16_000
}

/// A 16 kHz mono Float32 PCM audio chunk stamped on the shared meeting timeline.
public struct MeetingAudioChunk: Sendable, Equatable {
    public let samples: [Float]
    public let startSeconds: TimeInterval
    public let rms: Float

    public var durationSeconds: TimeInterval {
        Double(samples.count) / Double(MeetingAudioConstants.sampleRate)
    }

    public var endSeconds: TimeInterval {
        startSeconds + durationSeconds
    }

    public init(samples: [Float], startSeconds: TimeInterval, rms: Float) {
        self.samples = samples
        self.startSeconds = startSeconds
        self.rms = rms
    }
}

/// Real-time normalized `[0, 1]` audio levels for the dual-channel meter strip.
public struct MeetingAudioLevels: Sendable, Equatable {
    public let mic: Float
    public let remote: Float

    public static let zero = MeetingAudioLevels(mic: 0, remote: 0)

    public init(mic: Float, remote: Float) {
        self.mic = mic
        self.remote = remote
    }
}

/// Shared monotonic, pause-aware meeting clock backed by `mach_absolute_time()` and `mach_timebase_info`.
public struct MeetingAudioClock: Sendable, Equatable {
    public let startHostTime: UInt64
    public let timebaseNumer: UInt32
    public let timebaseDenom: UInt32
    private(set) var pausedAtHostTime: UInt64?
    private(set) var accumulatedPausedTicks: UInt64 = 0

    public var isPaused: Bool { pausedAtHostTime != nil }

    public init(
        startHostTime: UInt64 = mach_absolute_time(),
        timebaseNumer: UInt32? = nil,
        timebaseDenom: UInt32? = nil
    ) {
        self.startHostTime = startHostTime
        if let numer = timebaseNumer, let denom = timebaseDenom, denom > 0 {
            self.timebaseNumer = numer
            self.timebaseDenom = denom
        } else {
            var info = mach_timebase_info_data_t()
            mach_timebase_info(&info)
            self.timebaseNumer = info.numer == 0 ? 1 : info.numer
            self.timebaseDenom = info.denom == 0 ? 1 : info.denom
        }
    }

    public mutating func pause(at hostTime: UInt64 = mach_absolute_time()) {
        guard pausedAtHostTime == nil else { return }
        pausedAtHostTime = max(hostTime, startHostTime)
    }

    public mutating func resume(at hostTime: UInt64 = mach_absolute_time()) {
        guard let pausedAt = pausedAtHostTime else { return }
        if hostTime > pausedAt {
            accumulatedPausedTicks &+= (hostTime - pausedAt)
        }
        pausedAtHostTime = nil
    }

    /// Session-relative active seconds (excluding paused intervals) at `hostTime`.
    public func elapsedSeconds(at hostTime: UInt64 = mach_absolute_time()) -> TimeInterval {
        let effective = pausedAtHostTime.map { min(hostTime, $0) } ?? hostTime
        guard effective > startHostTime else { return 0 }
        let rawElapsed = effective - startHostTime
        let activeTicks = rawElapsed > accumulatedPausedTicks ? rawElapsed - accumulatedPausedTicks : 0
        return Self.seconds(fromMachTicks: activeTicks, numer: timebaseNumer, denom: timebaseDenom)
    }

    public static func seconds(fromMachTicks ticks: UInt64, numer: UInt32, denom: UInt32) -> TimeInterval {
        guard denom > 0 else { return 0 }
        return (Double(ticks) * Double(numer) / Double(denom)) / 1_000_000_000.0
    }
}

/// Streams incoming 16 kHz mono Float32 mic and remote PCM samples incrementally into crash-recovery
/// WAV files (`mic.wav`, `remote.wav`) on a dedicated serial IO queue so RAM stays flat over multi-hour meetings.
public final class MeetingAudioSpool: @unchecked Sendable {
    private static let ioQueueKey = DispatchSpecificKey<UInt8>()
    private static let wavHeaderSize = 44
    /// Patch the 44-byte RIFF/data sizes roughly every 2 seconds of audio so an abrupt crash leaves readable WAVs.
    private static let headerPatchIntervalSamples = 32_000

    public let directory: URL
    public let sampleRate: Int
    public var micFileURL: URL { directory.appendingPathComponent("mic.wav") }
    public var remoteFileURL: URL { directory.appendingPathComponent("remote.wav") }

    private let ioQueue: DispatchQueue
    private let stateLock = NSLock()
    private var closed = false
    private var _micSampleCount = 0
    private var _remoteSampleCount = 0

    // Owned exclusively by `ioQueue`.
    private var micFD: Int32 = -1
    private var remoteFD: Int32 = -1
    private var micWrittenBytes: UInt64 = 0
    private var remoteWrittenBytes: UInt64 = 0
    private var micSamplesSincePatch = 0
    private var remoteSamplesSincePatch = 0

    public var micSampleCount: Int { stateLock.withLock { _micSampleCount } }
    public var remoteSampleCount: Int { stateLock.withLock { _remoteSampleCount } }

    public init(directory: URL, sampleRate: Int = MeetingAudioConstants.sampleRate) throws {
        self.directory = directory
        self.sampleRate = max(1, sampleRate)
        let queue = DispatchQueue(label: "corvanib.meeting.spool", qos: .utility)
        queue.setSpecific(key: Self.ioQueueKey, value: 1)
        self.ioQueue = queue

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let mic = try Self.createWAVFile(at: directory.appendingPathComponent("mic.wav"), sampleRate: self.sampleRate)
        do {
            let remote = try Self.createWAVFile(at: directory.appendingPathComponent("remote.wav"), sampleRate: self.sampleRate)
            self.micFD = mic
            self.remoteFD = remote
        } catch {
            Darwin.close(mic)
            throw error
        }
    }

    deinit {
        finish()
    }

    public func appendMic(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let accepted = stateLock.withLock { () -> Bool in
            guard !closed else { return false }
            _micSampleCount += samples.count
            return true
        }
        guard accepted else { return }
        ioQueue.async { [self] in
            appendLocked(samples, fd: micFD, writtenBytes: &micWrittenBytes, sincePatch: &micSamplesSincePatch)
        }
    }

    public func appendRemote(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let accepted = stateLock.withLock { () -> Bool in
            guard !closed else { return false }
            _remoteSampleCount += samples.count
            return true
        }
        guard accepted else { return }
        ioQueue.async { [self] in
            appendLocked(samples, fd: remoteFD, writtenBytes: &remoteWrittenBytes, sincePatch: &remoteSamplesSincePatch)
        }
    }

    /// Waits for all queued writes to hit disk and updates both WAV headers without closing the spool.
    public func flush() {
        runOnIOQueue {
            patchHeaderLocked(fd: micFD, dataBytes: micWrittenBytes)
            patchHeaderLocked(fd: remoteFD, dataBytes: remoteWrittenBytes)
            micSamplesSincePatch = 0
            remoteSamplesSincePatch = 0
        }
    }

    /// Drains pending writes, patches both WAV headers with final sizes, and closes file descriptors. Idempotent.
    public func finish() {
        let shouldClose = stateLock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else {
            // Even if already marked closed, ensure queued IO drained if caller expects closed handles.
            runOnIOQueue {}
            return
        }
        runOnIOQueue {
            if micFD >= 0 {
                patchHeaderLocked(fd: micFD, dataBytes: micWrittenBytes)
                Darwin.close(micFD)
                micFD = -1
            }
            if remoteFD >= 0 {
                patchHeaderLocked(fd: remoteFD, dataBytes: remoteWrittenBytes)
                Darwin.close(remoteFD)
                remoteFD = -1
            }
        }
    }

    /// Closes the spool and removes the entire temporary scratch directory cleanly after final Markdown save.
    public func deleteScratch() throws {
        finish()
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            // Already removed.
        }
    }

    // MARK: - WAV IO Helpers

    private func appendLocked(
        _ samples: [Float],
        fd: Int32,
        writtenBytes: inout UInt64,
        sincePatch: inout Int
    ) {
        guard fd >= 0 else { return }
        var littleEndian = [UInt32]()
        littleEndian.reserveCapacity(samples.count)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            littleEndian.append(finite.bitPattern.littleEndian)
        }
        let byteCount = littleEndian.count * MemoryLayout<UInt32>.size
        let wrote = littleEndian.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return Self.writeAll(fd: fd, base: base, count: byteCount)
        }
        if wrote > 0 {
            writtenBytes += UInt64(wrote)
            sincePatch += samples.count
            if sincePatch >= Self.headerPatchIntervalSamples {
                patchHeaderLocked(fd: fd, dataBytes: writtenBytes)
                sincePatch = 0
            }
        }
    }

    private func patchHeaderLocked(fd: Int32, dataBytes: UInt64) {
        guard fd >= 0 else { return }
        let header = Self.wavHeader(sampleRate: sampleRate, dataByteCount: dataBytes)
        header.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Self.pwriteAll(fd: fd, base: base, count: header.count, offset: 0)
        }
    }

    private static func createWAVFile(at url: URL, sampleRate: Int) throws -> Int32 {
        // Open without O_APPEND so pwrite(..., offset: 0) safely updates the 44-byte header in place.
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let header = wavHeader(sampleRate: sampleRate, dataByteCount: 0)
        let wrote = header.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return writeAll(fd: fd, base: base, count: header.count)
        }
        guard wrote == wavHeaderSize else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }
        return fd
    }

    /// Standard 44-byte RIFF/WAVE header for mono 32-bit IEEE Float PCM (`WAVE_FORMAT_IEEE_FLOAT = 3`).
    static func wavHeader(sampleRate: Int, dataByteCount: UInt64) -> [UInt8] {
        let clampedData = UInt32(min(dataByteCount, UInt64(UInt32.max - 36)))
        let riffSize = clampedData &+ 36
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 32
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = UInt32(sampleRate) * UInt32(blockAlign)

        var header = [UInt8]()
        header.reserveCapacity(wavHeaderSize)
        func appendASCII(_ s: String) { header.append(contentsOf: s.utf8) }
        func appendLE(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        func appendLE(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(riffSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))           // PCM/IEEE fmt chunk size
        appendLE(UInt16(3))            // WAVE_FORMAT_IEEE_FLOAT
        appendLE(channels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        appendASCII("data")
        appendLE(clampedData)
        return header
    }

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Int {
        var total = 0
        while total < count {
            let n = Darwin.write(fd, base.advanced(by: total), count - total)
            if n < 0 {
                if errno == EINTR { continue }
                return total > 0 ? total : -1
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    private static func pwriteAll(fd: Int32, base: UnsafeRawPointer, count: Int, offset: off_t) -> Int {
        var total = 0
        while total < count {
            let n = Darwin.pwrite(fd, base.advanced(by: total), count - total, offset + off_t(total))
            if n < 0 {
                if errno == EINTR { continue }
                return total > 0 ? total : -1
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    private func runOnIOQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.ioQueueKey) != nil {
            work()
        } else {
            ioQueue.sync(execute: work)
        }
    }
}

/// Timestamp-indexed far-end ring buffer anchored to `MeetingAudioClock` seconds so `EchoGate`
/// always receives remote audio aligned to the microphone chunk's monotonic clock window despite
/// callback jitter between `AVAudioEngine` and the Core Audio Process Tap.
struct TimestampedRemoteAudioBuffer: Sendable {
    private struct Segment: Sendable {
        let startSeconds: TimeInterval
        let samples: [Float]
        let sampleRate: Double

        var endSeconds: TimeInterval {
            startSeconds + Double(samples.count) / sampleRate
        }
    }

    let sampleRate: Int
    let maxRetentionSeconds: TimeInterval
    private var segments: [Segment] = []
    private var totalSamples = 0

    var latestEndSeconds: TimeInterval? { segments.last?.endSeconds }
    var isEmpty: Bool { segments.isEmpty }

    init(
        sampleRate: Int = MeetingAudioConstants.sampleRate,
        maxRetentionSeconds: TimeInterval = 1.5
    ) {
        self.sampleRate = max(1, sampleRate)
        self.maxRetentionSeconds = max(0.2, maxRetentionSeconds)
    }

    mutating func append(samples: [Float], startSeconds: TimeInterval) {
        guard !samples.isEmpty else { return }
        let rate = Double(sampleRate)
        let segment = Segment(startSeconds: startSeconds, samples: samples, sampleRate: rate)
        segments.append(segment)
        totalSamples += samples.count

        let cutoff = segment.endSeconds - maxRetentionSeconds
        let maxStoredSamples = Int((maxRetentionSeconds * rate).rounded(.up)) + 4_000
        while let first = segments.first,
              (first.endSeconds < cutoff || totalSamples > maxStoredSamples),
              segments.count > 1 {
            totalSamples -= first.samples.count
            segments.removeFirst()
        }
    }

    /// Extracts `sampleCount` samples covering `[endSeconds - sampleCount / sampleRate, endSeconds]`,
    /// zero-padding any unrecorded gaps or pre-session lead-in.
    func slice(endingAt endSeconds: TimeInterval, sampleCount: Int) -> [Float] {
        guard sampleCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: sampleCount)
        guard !segments.isEmpty else { return output }

        let rate = Double(sampleRate)
        let windowDuration = Double(sampleCount) / rate
        let windowStart = endSeconds - windowDuration

        for segment in segments {
            let segStart = segment.startSeconds
            let segEnd = segment.endSeconds
            guard segEnd > windowStart, segStart < endSeconds else { continue }

            let overlapStart = max(windowStart, segStart)
            let overlapEnd = min(endSeconds, segEnd)
            guard overlapEnd > overlapStart else { continue }

            let srcStart = max(0, Int(((overlapStart - segStart) * rate).rounded()))
            let dstStart = max(0, Int(((overlapStart - windowStart) * rate).rounded()))
            let desiredCount = max(0, Int(((overlapEnd - overlapStart) * rate).rounded()))
            let copyCount = min(desiredCount, segment.samples.count - srcStart, sampleCount - dstStart)
            guard copyCount > 0 else { continue }

            output.replaceSubrange(
                dstStart..<(dstStart + copyCount),
                with: segment.samples[srcStart..<(srcStart + copyCount)]
            )
        }
        return output
    }

    mutating func reset(keepingCapacity: Bool = false) {
        segments.removeAll(keepingCapacity: keepingCapacity)
        totalSamples = 0
    }
}

/// Coordinates simultaneous microphone capture (`MicrophoneInput.start` + route-change auto-restart, never muting
/// system output) and `SystemAudioTap` capture on a single shared monotonic clock, running laptop-speaker bleed
/// suppression via `EchoGate` and incremental crash-recovery WAV spooling via `MeetingAudioSpool`.
@available(macOS 14.2, *)
public final class MeetingAudioCapture: @unchecked Sendable {
    public typealias ChunkHandler = @Sendable (MeetingAudioChunk) -> Void
    public typealias LevelsHandler = @Sendable (MeetingAudioLevels) -> Void
    public typealias SilentTapHandler = @Sendable () -> Void

    private static let controlQueueKey = DispatchSpecificKey<UInt8>()
    private static let maxMicRestarts = 16
    private static let micRestartAttempts = 5
    private static let micRestartDelay: TimeInterval = 0.2
    /// Keep 1.5 s of timestamp-indexed remote 16 kHz audio for aligned lag search and NLMS history.
    private static let remoteRetentionSeconds: TimeInterval = 1.5
    /// Cap mic alignment hold at 45 ms so callback jitter between AVAudioEngine and HAL tap is absorbed
    /// without noticeably delaying live transcription when remote audio is absent.
    private static let micAlignmentMaxHoldSeconds: TimeInterval = 0.045
    /// Small lookahead margin on the remote window so slight negative clock offsets remain inside `[0, maxLag]`.
    private static let remoteFutureMarginSeconds: TimeInterval = 0.020

    private struct PendingMicChunk: Sendable {
        let samples: [Float]
        let startSeconds: TimeInterval

        var durationSeconds: TimeInterval {
            Double(samples.count) / Double(MeetingAudioConstants.sampleRate)
        }

        var endSeconds: TimeInterval {
            startSeconds + durationSeconds
        }
    }

    private let control: DispatchQueue
    private let stateLock = NSLock()
    private let systemTap: SystemAudioTap

    // Owned exclusively by `control`.
    private var engine: AVAudioEngine?
    private var routeObserver: NSObjectProtocol?
    private var tapInstalled = false
    private var hardwareVoiceIsolationDisabled = false
    private var micRestarts = 0
    private var preferredMicUID: String?
    private var voiceIsolationEnabled = false

    // Shared across mic tap, system tap, and callers under `stateLock`.
    private var running = false
    private var paused = false
    private var micMuted = false
    private var clock = MeetingAudioClock()
    private var echoGate: EchoGate
    private var micNormalizer: WhisperGainNormalizer?
    private var remoteRingBuffer = TimestampedRemoteAudioBuffer(
        sampleRate: MeetingAudioConstants.sampleRate,
        maxRetentionSeconds: MeetingAudioCapture.remoteRetentionSeconds
    )
    private var pendingMicChunks: [PendingMicChunk] = []
    private var latestMicLevel: Float = 0
    private var latestRemoteLevel: Float = 0
    private var onMicChunk: ChunkHandler?
    private var onRemoteChunk: ChunkHandler?
    private var onLevels: LevelsHandler?
    private var spool: MeetingAudioSpool?
    private var scratchDirectory: URL?

    public init(
        echoGateConfig: EchoGate.Config = .default,
        silentTapThresholdSeconds: TimeInterval = 8.0
    ) {
        let queue = DispatchQueue(label: "corvanib.meeting.capture.control")
        queue.setSpecific(key: Self.controlQueueKey, value: 1)
        self.control = queue
        self.echoGate = EchoGate(config: echoGateConfig)
        self.systemTap = SystemAudioTap(silentTapThresholdSeconds: silentTapThresholdSeconds)
    }

    deinit {
        stopSynchronously()
    }

    public var isRunning: Bool { stateLock.withLock { running } }
    public var isPaused: Bool { stateLock.withLock { paused } }
    public var isMicMuted: Bool { stateLock.withLock { micMuted } }
    public var elapsedSeconds: TimeInterval { stateLock.withLock { clock.elapsedSeconds() } }

    /// Starts simultaneous microphone and system-output capture on a shared monotonic clock.
    public func start(
        preferredMicUID: String? = nil,
        voiceIsolation: Bool = false,
        scratchDirectory: URL? = nil,
        onMicChunk: @escaping ChunkHandler,
        onRemoteChunk: @escaping ChunkHandler,
        onLevels: LevelsHandler? = nil,
        onSilentTap: SilentTapHandler? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            control.async { [self] in
                do {
                    try startLocked(
                        preferredMicUID: preferredMicUID,
                        voiceIsolation: voiceIsolation,
                        scratchDirectory: scratchDirectory,
                        onMicChunk: onMicChunk,
                        onRemoteChunk: onRemoteChunk,
                        onLevels: onLevels,
                        onSilentTap: onSilentTap
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func pause() {
        let result: (didPause: Bool, callback: LevelsHandler?) = stateLock.withLock {
            guard running, !paused else { return (false, nil) }
            paused = true
            clock.pause()
            remoteRingBuffer.reset(keepingCapacity: true)
            pendingMicChunks.removeAll(keepingCapacity: true)
            echoGate.reset()
            latestMicLevel = 0
            latestRemoteLevel = 0
            return (true, onLevels)
        }
        guard result.didPause else { return }
        systemTap.setPaused(true)
        result.callback?(.zero)
        DiagnosticLog.log(.audio, "meeting capture paused")
    }

    public func resume() {
        let resumed = stateLock.withLock { () -> Bool in
            guard running, paused else { return false }
            paused = false
            clock.resume()
            remoteRingBuffer.reset(keepingCapacity: true)
            pendingMicChunks.removeAll(keepingCapacity: true)
            echoGate.reset()
            return true
        }
        guard resumed else { return }
        systemTap.setPaused(false)
        DiagnosticLog.log(.audio, "meeting capture resumed")
    }

    public func setMicMuted(_ muted: Bool) {
        let update: (LevelsHandler?, Float)? = stateLock.withLock {
            guard micMuted != muted else { return nil }
            micMuted = muted
            if muted {
                pendingMicChunks.removeAll(keepingCapacity: true)
                latestMicLevel = 0
            }
            return (onLevels, latestRemoteLevel)
        }
        if let (callback, remoteLevel) = update {
            if muted {
                callback?(MeetingAudioLevels(mic: 0, remote: remoteLevel))
            }
            DiagnosticLog.log(.audio, "meeting mic muted=\(muted)")
        }
    }

    /// Stops both audio streams and flushes/closes the crash-recovery spool, returning total active duration.
    /// Does not delete the scratch directory; call `deleteScratch()` once final Markdown persistence succeeds.
    @discardableResult
    public func stop() async -> TimeInterval {
        await withCheckedContinuation { (continuation: CheckedContinuation<TimeInterval, Never>) in
            control.async { [self] in
                let elapsed = stopLocked()
                continuation.resume(returning: elapsed)
            }
        }
    }

    /// Deletes the temporary WAV scratch directory after the final meeting Markdown file is safely saved.
    public func deleteScratch() throws {
        let (activeSpool, directory) = stateLock.withLock { (spool, scratchDirectory) }
        if let activeSpool {
            try activeSpool.deleteScratch()
        } else if let directory {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                // Already removed.
            }
        }
        stateLock.withLock {
            spool = nil
            scratchDirectory = nil
        }
    }

    // MARK: - Control Queue Implementation

    private func startLocked(
        preferredMicUID: String?,
        voiceIsolation: Bool,
        scratchDirectory: URL?,
        onMicChunk: @escaping ChunkHandler,
        onRemoteChunk: @escaping ChunkHandler,
        onLevels: LevelsHandler?,
        onSilentTap: SilentTapHandler?
    ) throws {
        _ = stopLocked()

        self.preferredMicUID = preferredMicUID
        self.voiceIsolationEnabled = voiceIsolation
        self.hardwareVoiceIsolationDisabled = false
        self.micRestarts = 0

        let newSpool = try scratchDirectory.map { try MeetingAudioSpool(directory: $0) }

        stateLock.withLock {
            self.clock = MeetingAudioClock()
            self.echoGate.reset()
            self.micNormalizer = nil
            self.remoteRingBuffer.reset(keepingCapacity: true)
            self.pendingMicChunks.removeAll(keepingCapacity: true)
            self.latestMicLevel = 0
            self.latestRemoteLevel = 0
            self.paused = false
            self.micMuted = false
            self.onMicChunk = onMicChunk
            self.onRemoteChunk = onRemoteChunk
            self.onLevels = onLevels
            self.spool = newSpool
            self.scratchDirectory = scratchDirectory
            self.running = true
        }

        DiagnosticLog.log(.audio, "meeting capture starting · \(AudioDevices.summary())")
        do {
            // Start mic first so Core Audio registers our PID before SystemAudioTap queries self-exclusion.
            try startMicWhenInputSettlesLocked()
            try systemTap.start(
                onAudio: { [weak self] samples, hostTime, rms in
                    self?.handleRemoteAudio(samples: samples, hostTime: hostTime, rms: rms)
                },
                onSilentTapDetected: {
                    onSilentTap?()
                }
            )
            DiagnosticLog.log(.audio, "meeting capture running")
        } catch {
            DiagnosticLog.log(.audio, "meeting capture failed to start: \(DiagnosticLog.describe(error))")
            _ = stopLocked()
            throw error
        }
    }

    private func stopSynchronously() {
        if DispatchQueue.getSpecific(key: Self.controlQueueKey) != nil {
            _ = stopLocked()
        } else {
            control.sync { _ = stopLocked() }
        }
    }

    private func stopLocked() -> TimeInterval {
        let (wasRunning, elapsed, levelsCallback, activeSpool) = stateLock.withLock { () -> (Bool, TimeInterval, LevelsHandler?, MeetingAudioSpool?) in
            let was = running
            let seconds = clock.elapsedSeconds()
            running = false
            paused = false
            latestMicLevel = 0
            latestRemoteLevel = 0
            let cb = onLevels
            onMicChunk = nil
            onRemoteChunk = nil
            onLevels = nil
            remoteRingBuffer.reset(keepingCapacity: false)
            pendingMicChunks.removeAll(keepingCapacity: false)
            echoGate.reset()
            return (was, seconds, cb, spool)
        }

        systemTap.stop()
        tearDownMicEngineLocked()
        activeSpool?.finish()

        if wasRunning {
            levelsCallback?(.zero)
            DiagnosticLog.log(
                .audio,
                "meeting capture stopped · \(String(format: "%.1f", elapsed)) s · mic route changes: \(micRestarts)"
            )
        }
        return elapsed
    }

    // MARK: - Microphone Engine & Route-Change Recovery (must run on `control`)

    private func startMicWhenInputSettlesLocked() throws {
        var attempt = 1
        while true {
            guard stateLock.withLock({ running }) else { throw CancellationError() }
            do {
                try installMicTapAndStartLocked()
                return
            } catch {
                DiagnosticLog.log(.audio, "meeting mic attempt \(attempt) failed: \(DiagnosticLog.describe(error))")
                guard attempt < Self.micRestartAttempts else { throw PipelineRules.startFailure(error) }
                attempt += 1
                Thread.sleep(forTimeInterval: Self.micRestartDelay)
            }
        }
    }

    private func installMicTapAndStartLocked() throws {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(MeetingAudioConstants.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw DictationError(.other, "Could not create the meeting audio format.")
        }

        tearDownMicEngineLocked()
        let engine = AVAudioEngine()
        self.engine = engine

        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            DiagnosticLog.log(.audio, "meeting mic engine configuration change · \(AudioDevices.summary())")
            self?.control.async {
                guard let self, let engine, self.engine === engine else { return }
                self.restartMicLocked()
            }
        }

        var converter: AVAudioConverter?
        var lastFormat: AVAudioFormat?
        let tryVoiceIsolation = voiceIsolationEnabled && !hardwareVoiceIsolationDisabled
        let isolationStatus: VoiceIsolationStatus

        do {
            isolationStatus = try MicrophoneInput.start(
                engine,
                bufferSize: 1024,
                preferredDeviceUID: preferredMicUID,
                voiceIsolation: tryVoiceIsolation
            ) { [weak self] buffer, time in
                guard let self else { return }
                let source = buffer.format
                guard buffer.frameLength > 0, source.sampleRate > 0 else { return }
                let inputBuffer: AVAudioPCMBuffer
                if source.channelCount > 1 {
                    guard let mixed = AudioDownmixer.mixToMono(buffer) else { return }
                    inputBuffer = mixed
                } else {
                    inputBuffer = buffer
                }
                let inputFormat = inputBuffer.format
                if lastFormat != source {
                    lastFormat = source
                    converter = AVAudioConverter(from: inputFormat, to: target)
                    self.control.async { [rate = source.sampleRate, channels = source.channelCount] in
                        DiagnosticLog.log(.audio, "meeting mic format \(Int(rate)) Hz, \(channels) ch")
                    }
                }
                guard let converter else { return }
                let capacity = AVAudioFrameCount(
                    ceil(Double(inputBuffer.frameLength) * Double(MeetingAudioConstants.sampleRate) / inputFormat.sampleRate)
                ) + 32
                guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                var supplied = false
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, inputStatus in
                    if supplied {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    inputStatus.pointee = .haveData
                    return inputBuffer
                }
                guard status != .error, let channel = converted.floatChannelData?[0] else { return }
                let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
                guard !samples.isEmpty else { return }
                let hostTime = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
                self.handleMicAudio(samples: samples, hostTime: hostTime)
            }
        } catch where tryVoiceIsolation && MicrophoneInput.isVoiceProcessingStartFailure(error) {
            DiagnosticLog.log(.audio, "meeting mic voice processing start failed; retrying with soft gain fallback")
            hardwareVoiceIsolationDisabled = true
            tearDownMicEngineLocked()
            try installMicTapAndStartLocked()
            return
        }

        stateLock.withLock {
            if voiceIsolationEnabled {
                let expectedConfig: WhisperGainNormalizer.Config = isolationStatus.isHardwareActive ? .withHardwareAGC : .standard
                if micNormalizer?.config != expectedConfig {
                    let previousGain = micNormalizer?.currentGain ?? 1.0
                    micNormalizer = WhisperGainNormalizer(config: expectedConfig, initialGain: previousGain)
                }
            }
        }
        tapInstalled = true
    }

    private func restartMicLocked() {
        guard stateLock.withLock({ running }) else { return }
        micRestarts += 1
        DiagnosticLog.log(.audio, "meeting mic route change \(micRestarts): rebuilding capture")
        guard micRestarts <= Self.maxMicRestarts else {
            DiagnosticLog.log(.audio, "meeting mic route change limit reached")
            return
        }
        tearDownMicEngineLocked()
        do {
            try startMicWhenInputSettlesLocked()
        } catch {
            tearDownMicEngineLocked()
            DiagnosticLog.log(.audio, "meeting mic could not restart after route change: \(DiagnosticLog.describe(error))")
        }
    }

    private func tearDownMicEngineLocked() {
        if let observer = routeObserver {
            NotificationCenter.default.removeObserver(observer)
            routeObserver = nil
        }
        guard let engine else { return }
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        self.engine = nil
    }

    // MARK: - Dual-Stream Audio Processing

    private func handleMicAudio(samples rawSamples: [Float], hostTime: UInt64) {
        enum Action {
            case ignore
            case muted(LevelsHandler?, MeetingAudioLevels)
            case emit([MeetingAudioChunk], ChunkHandler?, LevelsHandler?, MeetingAudioLevels, MeetingAudioSpool?)
        }

        let action: Action = stateLock.withLock {
            guard running, !paused else { return .ignore }
            if micMuted {
                latestMicLevel = 0
                return .muted(onLevels, MeetingAudioLevels(mic: 0, remote: latestRemoteLevel))
            }

            let startSeconds = clock.elapsedSeconds(at: hostTime)
            var working = rawSamples
            if micNormalizer != nil {
                micNormalizer?.process(&working)
            }
            pendingMicChunks.append(PendingMicChunk(samples: working, startSeconds: startSeconds))

            let leadSamples = echoGate.requiredRemoteLeadSamples
            var readyChunks: [MeetingAudioChunk] = []

            while let head = pendingMicChunks.first {
                let bufferedDuration = pendingMicChunks.reduce(0.0) { $0 + $1.durationSeconds }
                let targetRemoteEnd = head.endSeconds + Self.remoteFutureMarginSeconds
                let remoteCovered = (remoteRingBuffer.latestEndSeconds ?? -.infinity) >= targetRemoteEnd
                let holdExceeded = bufferedDuration >= Self.micAlignmentMaxHoldSeconds || pendingMicChunks.count > 4
                guard remoteCovered || holdExceeded else { break }

                pendingMicChunks.removeFirst()
                let neededRemoteSamples = head.samples.count + leadSamples
                let alignedRemote = remoteRingBuffer.slice(
                    endingAt: targetRemoteEnd,
                    sampleCount: neededRemoteSamples
                )
                let gated = echoGate.processMicSamples(head.samples, remoteHistory: alignedRemote)
                let rms = WhisperGainNormalizer.rms(of: gated)
                latestMicLevel = min(1, rms * 5)
                readyChunks.append(MeetingAudioChunk(samples: gated, startSeconds: head.startSeconds, rms: rms))
            }

            guard !readyChunks.isEmpty else { return .ignore }
            return .emit(
                readyChunks,
                onMicChunk,
                onLevels,
                MeetingAudioLevels(mic: latestMicLevel, remote: latestRemoteLevel),
                spool
            )
        }

        switch action {
        case .ignore:
            break
        case .muted(let levelsHandler, let levels):
            levelsHandler?(levels)
        case .emit(let chunks, let micHandler, let levelsHandler, let levels, let activeSpool):
            for chunk in chunks {
                activeSpool?.appendMic(chunk.samples)
                micHandler?(chunk)
            }
            levelsHandler?(levels)
        }
    }

    private func handleRemoteAudio(samples: [Float], hostTime: UInt64, rms: Float) {
        let delivery: (MeetingAudioChunk, ChunkHandler?, LevelsHandler?, MeetingAudioLevels, MeetingAudioSpool?)? = stateLock.withLock {
            guard running, !paused else { return nil }
            let startSeconds = clock.elapsedSeconds(at: hostTime)

            remoteRingBuffer.append(samples: samples, startSeconds: startSeconds)

            let remoteLevel = min(1, rms * 5)
            latestRemoteLevel = remoteLevel
            let chunk = MeetingAudioChunk(samples: samples, startSeconds: startSeconds, rms: rms)
            return (chunk, onRemoteChunk, onLevels, MeetingAudioLevels(mic: latestMicLevel, remote: remoteLevel), spool)
        }

        guard let (chunk, remoteHandler, levelsHandler, levels, activeSpool) = delivery else { return }
        activeSpool?.appendRemote(chunk.samples)
        remoteHandler?(chunk)
        levelsHandler?(levels)
    }
}
