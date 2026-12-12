#if os(macOS)
import AVFoundation
import CoreAudio
import Foundation

/// Outcome of probing Core Audio Process Tap creation (also triggers the macOS TCC prompt on first run).
public enum SystemAudioProbeResult: Sendable, Equatable {
    case available
    case denied(OSStatus)
    case failed(OSStatus)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

public enum SystemAudioTapError: Error, LocalizedError, Sendable, Equatable {
    case tapCreationFailed(OSStatus)
    case tapUIDUnavailable(OSStatus)
    case tapFormatUnavailable(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status):
            "Could not create system audio tap (OSStatus \(status))."
        case .tapUIDUnavailable(let status):
            "Could not read system audio tap UID (OSStatus \(status))."
        case .tapFormatUnavailable(let status):
            "Could not read system audio tap format (OSStatus \(status))."
        case .aggregateDeviceCreationFailed(let status):
            "Could not create private aggregate audio device (OSStatus \(status))."
        case .ioProcCreationFailed(let status):
            "Could not attach system audio IO callback (OSStatus \(status))."
        case .deviceStartFailed(let status):
            "Could not start system audio capture (OSStatus \(status))."
        case .unsupportedFormat:
            "Unsupported system audio tap stream format."
        }
    }
}

/// Detects macOS's silent TCC denial trap where a Process Tap opens without error but yields strictly digital zeros.
struct SilentTapDetector: Sendable {
    let thresholdSeconds: TimeInterval
    private(set) var hasSeenNonZeroAudio = false
    private(set) var consecutiveSilentSeconds: TimeInterval = 0
    private(set) var didTrigger = false

    init(thresholdSeconds: TimeInterval = 8.0) {
        self.thresholdSeconds = thresholdSeconds
    }

    /// Returns `true` once per session when unbroken exact digital silence exceeds `thresholdSeconds` before any
    /// non-zero audio has ever arrived.
    mutating func record(durationSeconds: TimeInterval, isAllZero: Bool) -> Bool {
        guard durationSeconds > 0 else { return false }
        if !isAllZero {
            hasSeenNonZeroAudio = true
            consecutiveSilentSeconds = 0
            return false
        }
        guard !hasSeenNonZeroAudio, !didTrigger else { return false }
        consecutiveSilentSeconds += durationSeconds
        if consecutiveSilentSeconds > thresholdSeconds {
            didTrigger = true
            return true
        }
        return false
    }

    mutating func reset() {
        hasSeenNonZeroAudio = false
        consecutiveSilentSeconds = 0
        didTrigger = false
    }
}

/// Decodes arbitrary Linear PCM Core Audio tap buffers (interleaved/non-interleaved Float32/Float64/Int16/Int32,
/// any channel count), downmixes to mono, and resamples to 16 kHz mono Float32 PCM.
final class SystemAudioConverter {
    static let targetSampleRate: Double = 16_000
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    private var cachedSampleRate: Double = 0
    private var monoSourceFormat: AVAudioFormat?
    private var resampler: AVAudioConverter?
    private var cachedInputBuffer: AVAudioPCMBuffer?
    private var cachedOutputBuffer: AVAudioPCMBuffer?

    struct Output {
        let samples: [Float]
        let isAllZero: Bool
        let sourceDurationSeconds: TimeInterval
    }

    func convert(bufferList: UnsafePointer<AudioBufferList>, format asbd: AudioStreamBasicDescription) -> Output? {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else { return nil }

        guard let (mono, isAllZero) = Self.extractMonoFloat32(from: bufferList, format: asbd),
              !mono.isEmpty else { return nil }

        let duration = Double(mono.count) / asbd.mSampleRate
        if abs(asbd.mSampleRate - Self.targetSampleRate) < 0.5 {
            return Output(samples: mono, isAllZero: isAllZero, sourceDurationSeconds: duration)
        }

        guard let resampled = resampleTo16kHz(mono: mono, sampleRate: asbd.mSampleRate) else { return nil }
        return Output(samples: resampled, isAllZero: isAllZero, sourceDurationSeconds: duration)
    }

    private func resampleTo16kHz(mono: [Float], sampleRate: Double) -> [Float]? {
        if cachedSampleRate != sampleRate || resampler == nil || monoSourceFormat == nil {
            guard let srcFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: srcFormat, to: Self.targetFormat) else {
                return nil
            }
            cachedSampleRate = sampleRate
            monoSourceFormat = srcFormat
            resampler = converter
            cachedInputBuffer = nil
        }

        guard let srcFormat = monoSourceFormat, let resampler else { return nil }
        let frameCount = AVAudioFrameCount(mono.count)
        let inputBuffer: AVAudioPCMBuffer
        if let existing = cachedInputBuffer, existing.frameCapacity >= frameCount {
            inputBuffer = existing
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: max(frameCount, 2048)) else {
                return nil
            }
            cachedInputBuffer = allocated
            inputBuffer = allocated
        }
        guard let dst = inputBuffer.floatChannelData?[0] else { return nil }
        inputBuffer.frameLength = frameCount
        mono.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                dst.update(from: base, count: mono.count)
            }
        }

        let capacity = AVAudioFrameCount(ceil(Double(frameCount) * Self.targetSampleRate / sampleRate)) + 32
        let outputBuffer: AVAudioPCMBuffer
        if let existing = cachedOutputBuffer, existing.frameCapacity >= capacity {
            outputBuffer = existing
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: max(capacity, 1024)) else {
                return nil
            }
            cachedOutputBuffer = allocated
            outputBuffer = allocated
        }
        outputBuffer.frameLength = 0

        var supplied = false
        var error: NSError?
        let status = resampler.convert(to: outputBuffer, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, let outChannel = outputBuffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: outChannel, count: Int(outputBuffer.frameLength)))
    }

    static func extractMonoFloat32(
        from bufferList: UnsafePointer<AudioBufferList>,
        format asbd: AudioStreamBasicDescription
    ) -> (samples: [Float], isAllZero: Bool)? {
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard !list.isEmpty else { return nil }

        if isFloat && bits == 32 {
            return isNonInterleaved
                ? decodeFloat32NonInterleaved(list: list, channels: channels)
                : decodeFloat32Interleaved(list: list, channels: channels)
        }
        if isSignedInt && bits == 16 {
            return isNonInterleaved
                ? decodeInt16NonInterleaved(list: list, channels: channels)
                : decodeInt16Interleaved(list: list, channels: channels)
        }
        if isSignedInt && bits == 32 {
            return isNonInterleaved
                ? decodeInt32NonInterleaved(list: list, channels: channels)
                : decodeInt32Interleaved(list: list, channels: channels)
        }
        if isFloat && bits == 64 {
            return isNonInterleaved
                ? decodeFloat64NonInterleaved(list: list, channels: channels)
                : decodeFloat64Interleaved(list: list, channels: channels)
        }
        return nil
    }

    private static func decodeFloat32NonInterleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        let count = min(channels, list.count)
        guard count > 0, let first = list[0].mData else { return nil }
        let frames = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
        guard frames > 0 else { return ([], true) }
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        if count == 1 {
            let src = first.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let s = src[i]
                if s != 0 { allZero = false }
                mono[i] = s.isFinite ? s : 0
            }
            return (mono, allZero)
        }
        let scale = 1.0 / Float(count)
        for c in 0..<count {
            guard let ptr = list[c].mData else { continue }
            let bufFrames = min(frames, Int(list[c].mDataByteSize) / MemoryLayout<Float>.size)
            let src = ptr.assumingMemoryBound(to: Float.self)
            for i in 0..<bufFrames {
                let s = src[i]
                if s != 0 { allZero = false }
                mono[i] += (s.isFinite ? s : 0) * scale
            }
        }
        return (mono, allZero)
    }

    private static func decodeFloat32Interleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        guard let ptr = list[0].mData else { return nil }
        let totalSamples = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
        let frames = totalSamples / channels
        guard frames > 0 else { return ([], true) }
        let src = ptr.assumingMemoryBound(to: Float.self)
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            let base = i * channels
            for c in 0..<channels {
                let s = src[base + c]
                if s != 0 { allZero = false }
                sum += s.isFinite ? s : 0
            }
            mono[i] = sum * scale
        }
        return (mono, allZero)
    }

    private static func decodeInt16NonInterleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        let count = min(channels, list.count)
        guard count > 0, list[0].mData != nil else { return nil }
        let frames = Int(list[0].mDataByteSize) / MemoryLayout<Int16>.size
        guard frames > 0 else { return ([], true) }
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / (32768.0 * Float(count))
        for c in 0..<count {
            guard let ptr = list[c].mData else { continue }
            let bufFrames = min(frames, Int(list[c].mDataByteSize) / MemoryLayout<Int16>.size)
            let src = ptr.assumingMemoryBound(to: Int16.self)
            for i in 0..<bufFrames {
                let s = src[i]
                if s != 0 { allZero = false }
                mono[i] += Float(s) * scale
            }
        }
        return (mono, allZero)
    }

    private static func decodeInt16Interleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        guard let ptr = list[0].mData else { return nil }
        let totalSamples = Int(list[0].mDataByteSize) / MemoryLayout<Int16>.size
        let frames = totalSamples / channels
        guard frames > 0 else { return ([], true) }
        let src = ptr.assumingMemoryBound(to: Int16.self)
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / (32768.0 * Float(channels))
        for i in 0..<frames {
            var sum: Float = 0
            let base = i * channels
            for c in 0..<channels {
                let s = src[base + c]
                if s != 0 { allZero = false }
                sum += Float(s)
            }
            mono[i] = sum * scale
        }
        return (mono, allZero)
    }

    private static func decodeInt32NonInterleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        let count = min(channels, list.count)
        guard count > 0, list[0].mData != nil else { return nil }
        let frames = Int(list[0].mDataByteSize) / MemoryLayout<Int32>.size
        guard frames > 0 else { return ([], true) }
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / (2_147_483_648.0 * Float(count))
        for c in 0..<count {
            guard let ptr = list[c].mData else { continue }
            let bufFrames = min(frames, Int(list[c].mDataByteSize) / MemoryLayout<Int32>.size)
            let src = ptr.assumingMemoryBound(to: Int32.self)
            for i in 0..<bufFrames {
                let s = src[i]
                if s != 0 { allZero = false }
                mono[i] += Float(s) * scale
            }
        }
        return (mono, allZero)
    }

    private static func decodeInt32Interleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        guard let ptr = list[0].mData else { return nil }
        let totalSamples = Int(list[0].mDataByteSize) / MemoryLayout<Int32>.size
        let frames = totalSamples / channels
        guard frames > 0 else { return ([], true) }
        let src = ptr.assumingMemoryBound(to: Int32.self)
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / (2_147_483_648.0 * Float(channels))
        for i in 0..<frames {
            var sum: Float = 0
            let base = i * channels
            for c in 0..<channels {
                let s = src[base + c]
                if s != 0 { allZero = false }
                sum += Float(s)
            }
            mono[i] = sum * scale
        }
        return (mono, allZero)
    }

    private static func decodeFloat64NonInterleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        let count = min(channels, list.count)
        guard count > 0, list[0].mData != nil else { return nil }
        let frames = Int(list[0].mDataByteSize) / MemoryLayout<Double>.size
        guard frames > 0 else { return ([], true) }
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / Double(count)
        for c in 0..<count {
            guard let ptr = list[c].mData else { continue }
            let bufFrames = min(frames, Int(list[c].mDataByteSize) / MemoryLayout<Double>.size)
            let src = ptr.assumingMemoryBound(to: Double.self)
            for i in 0..<bufFrames {
                let s = src[i]
                if s != 0 { allZero = false }
                mono[i] += Float((s.isFinite ? s : 0) * scale)
            }
        }
        return (mono, allZero)
    }

    private static func decodeFloat64Interleaved(
        list: UnsafeMutableAudioBufferListPointer,
        channels: Int
    ) -> ([Float], Bool)? {
        guard let ptr = list[0].mData else { return nil }
        let totalSamples = Int(list[0].mDataByteSize) / MemoryLayout<Double>.size
        let frames = totalSamples / channels
        guard frames > 0 else { return ([], true) }
        let src = ptr.assumingMemoryBound(to: Double.self)
        var mono = [Float](repeating: 0, count: frames)
        var allZero = true
        let scale = 1.0 / Double(channels)
        for i in 0..<frames {
            var sum: Double = 0
            let base = i * channels
            for c in 0..<channels {
                let s = src[base + c]
                if s != 0 { allZero = false }
                sum += s.isFinite ? s : 0
            }
            mono[i] = Float(sum * scale)
        }
        return (mono, allZero)
    }
}

/// Core Audio Process Tap wrapper that captures global macOS system output (excluding Corvanib's own PID),
/// resamples to 16 kHz mono Float32 PCM, rebuilds cleanly on default-output route changes, and detects
/// sustained exact digital silence (macOS's silent TCC denial trap).
@available(macOS 14.2, *)
public final class SystemAudioTap: @unchecked Sendable {
    public typealias AudioHandler = @Sendable (_ samples: [Float], _ hostTime: UInt64, _ rms: Float) -> Void
    public typealias SilentTapHandler = @Sendable () -> Void

    private static let controlQueueKey = DispatchSpecificKey<UInt8>()
    private static let maxRebuildRestarts = 16
    private static let rebuildAttempts = 5
    private static let rebuildDelay: TimeInterval = 0.2

    private let control: DispatchQueue
    private let ioQueue = DispatchQueue(label: "corvanib.systemtap.io", qos: .userInteractive)
    private let stateLock = NSLock()

    // Owned exclusively by `control`.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var rebuildCount = 0

    // Shared with IO callback under `stateLock`.
    private var active = false
    private var paused = false
    private var onAudio: AudioHandler?
    private var onSilentTapDetected: SilentTapHandler?
    private var silenceDetector: SilentTapDetector

    public init(silentTapThresholdSeconds: TimeInterval = 8.0) {
        let queue = DispatchQueue(label: "corvanib.systemtap.control")
        queue.setSpecific(key: Self.controlQueueKey, value: 1)
        self.control = queue
        self.silenceDetector = SilentTapDetector(thresholdSeconds: silentTapThresholdSeconds)
    }

    deinit {
        stop()
    }

    /// Probes Core Audio Process Tap availability by creating and immediately destroying a private tap.
    /// On first run this prompts macOS's "System Audio Recording Only" TCC dialog without leaking HAL objects.
    public static func probeAccess() -> SystemAudioProbeResult {
        let description = makeTapDescription()
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        if status == noErr {
            if tapID != kAudioObjectUnknown {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
            DiagnosticLog.log(.audio, "system audio tap probe succeeded")
            return .available
        }
        DiagnosticLog.log(.audio, "system audio tap probe failed (OSStatus \(status))")
        if isPermissionStatus(status) {
            return .denied(status)
        }
        return .failed(status)
    }

    /// Starts capturing system output audio, invoking `onAudio` with 16 kHz mono Float32 PCM chunks.
    public func start(
        onAudio: @escaping AudioHandler,
        onSilentTapDetected: SilentTapHandler? = nil
    ) throws {
        try runOnControl {
            tearDownTapResourcesLocked()
            removeRouteObserverLocked()
            rebuildCount = 0

            stateLock.withLock {
                self.onAudio = onAudio
                self.onSilentTapDetected = onSilentTapDetected
                self.silenceDetector.reset()
                self.paused = false
                self.active = true
            }

            do {
                try createAndStartTapLocked()
                installRouteObserverLocked()
                DiagnosticLog.log(.audio, "system audio tap started · \(AudioDevices.summary())")
            } catch {
                stateLock.withLock {
                    self.active = false
                    self.onAudio = nil
                    self.onSilentTapDetected = nil
                }
                tearDownTapResourcesLocked()
                removeRouteObserverLocked()
                DiagnosticLog.log(.audio, "system audio tap start failed: \(DiagnosticLog.describe(error))")
                throw error
            }
        }
    }

    /// Pauses or resumes callback delivery and silent-tap timing without tearing down the Core Audio tap.
    public func setPaused(_ paused: Bool) {
        stateLock.withLock {
            self.paused = paused
        }
    }

    /// Idempotently stops capture and destroys the IO proc, private aggregate device, process tap, and route listener.
    public func stop() {
        runOnControl {
            let wasActive = stateLock.withLock {
                let prev = active
                active = false
                paused = false
                onAudio = nil
                onSilentTapDetected = nil
                return prev
            }
            removeRouteObserverLocked()
            tearDownTapResourcesLocked()
            if wasActive {
                DiagnosticLog.log(.audio, "system audio tap stopped (route rebuilds: \(rebuildCount))")
            }
        }
    }

    // MARK: - Core Audio Tap Lifecycle (must run on `control`)

    private func createAndStartTapLocked() throws {
        let description = Self.makeTapDescription()
        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            throw SystemAudioTapError.tapCreationFailed(tapStatus)
        }
        tapID = newTapID

        let (uidStatus, tapUID) = Self.readTapUID(tapID: newTapID)
        guard uidStatus == noErr, let tapUID, !tapUID.isEmpty else {
            tearDownTapResourcesLocked()
            throw SystemAudioTapError.tapUIDUnavailable(uidStatus)
        }

        let (formatStatus, tapFormat) = Self.readTapFormat(tapID: newTapID)
        guard formatStatus == noErr, let tapFormat,
              tapFormat.mSampleRate > 0, tapFormat.mChannelsPerFrame > 0 else {
            tearDownTapResourcesLocked()
            throw SystemAudioTapError.tapFormatUnavailable(formatStatus)
        }

        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Corvanib Murder Mode Aggregate",
            kAudioAggregateDeviceUIDKey: "com.corvanib.murdermode.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &newAggregateID)
        guard aggStatus == noErr, newAggregateID != kAudioObjectUnknown else {
            tearDownTapResourcesLocked()
            throw SystemAudioTapError.aggregateDeviceCreationFailed(aggStatus)
        }
        aggregateDeviceID = newAggregateID

        let converter = SystemAudioConverter()
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, newAggregateID, ioQueue) {
            [weak self] inNow, inInputData, inInputTime, _, _ in
            guard let self else { return }
            self.handleIO(
                inNow: inNow,
                inInputData: inInputData,
                inInputTime: inInputTime,
                format: tapFormat,
                converter: converter
            )
        }
        guard ioStatus == noErr, let newIOProcID else {
            tearDownTapResourcesLocked()
            throw SystemAudioTapError.ioProcCreationFailed(ioStatus)
        }
        ioProcID = newIOProcID

        let startStatus = AudioDeviceStart(newAggregateID, newIOProcID)
        guard startStatus == noErr else {
            tearDownTapResourcesLocked()
            throw SystemAudioTapError.deviceStartFailed(startStatus)
        }

        DiagnosticLog.log(
            .audio,
            "system audio tap format \(Int(tapFormat.mSampleRate)) Hz, \(tapFormat.mChannelsPerFrame) ch, \(tapFormat.mBitsPerChannel)-bit"
        )
    }

    private func handleIO(
        inNow: UnsafePointer<AudioTimeStamp>,
        inInputData: UnsafePointer<AudioBufferList>,
        inInputTime: UnsafePointer<AudioTimeStamp>,
        format: AudioStreamBasicDescription,
        converter: SystemAudioConverter
    ) {
        let (isActive, isPaused, handler, silentHandler) = stateLock.withLock {
            (active, paused, onAudio, onSilentTapDetected)
        }
        guard isActive, !isPaused, let handler else { return }

        guard let output = converter.convert(bufferList: inInputData, format: format),
              !output.samples.isEmpty else { return }

        let hostTime: UInt64
        if inInputTime.pointee.mFlags.contains(.hostTimeValid), inInputTime.pointee.mHostTime != 0 {
            hostTime = inInputTime.pointee.mHostTime
        } else if inNow.pointee.mFlags.contains(.hostTimeValid), inNow.pointee.mHostTime != 0 {
            hostTime = inNow.pointee.mHostTime
        } else {
            hostTime = mach_absolute_time()
        }

        let triggeredSilentTap = stateLock.withLock {
            guard active, !paused else { return false }
            return silenceDetector.record(durationSeconds: output.sourceDurationSeconds, isAllZero: output.isAllZero)
        }
        if triggeredSilentTap {
            DiagnosticLog.log(.audio, "system audio tap sustained digital silence detected (>8 s)")
            silentHandler?()
        }

        let rms = WhisperGainNormalizer.rms(of: output.samples)
        handler(output.samples, hostTime, rms)
    }

    private func installRouteObserverLocked() {
        removeRouteObserverLocked()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.rebuildForRouteChangeLocked()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            control,
            block
        )
        if status == noErr {
            routeListener = block
        } else {
            DiagnosticLog.log(.audio, "system audio tap output route listener failed (OSStatus \(status))")
        }
    }

    private func removeRouteObserverLocked() {
        guard let block = routeListener else { return }
        routeListener = nil
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            control,
            block
        )
    }

    private func rebuildForRouteChangeLocked() {
        let isActive = stateLock.withLock { active }
        guard isActive else { return }

        rebuildCount += 1
        DiagnosticLog.log(.audio, "system audio tap default output changed (#\(rebuildCount)) · \(AudioDevices.summary())")
        guard rebuildCount <= Self.maxRebuildRestarts else {
            DiagnosticLog.log(.audio, "system audio tap rebuild limit reached")
            return
        }

        tearDownTapResourcesLocked()
        for attempt in 1...Self.rebuildAttempts {
            guard stateLock.withLock({ active }) else { return }
            do {
                try createAndStartTapLocked()
                DiagnosticLog.log(.audio, "system audio tap rebuilt on attempt \(attempt)")
                return
            } catch {
                DiagnosticLog.log(.audio, "system audio tap rebuild attempt \(attempt) failed: \(DiagnosticLog.describe(error))")
                tearDownTapResourcesLocked()
                if attempt < Self.rebuildAttempts {
                    Thread.sleep(forTimeInterval: Self.rebuildDelay)
                }
            }
        }
    }

    private func tearDownTapResourcesLocked() {
        if aggregateDeviceID != kAudioObjectUnknown, let proc = ioProcID {
            _ = AudioDeviceStop(aggregateDeviceID, proc)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
        }
        ioProcID = nil

        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func runOnControl<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.controlQueueKey) != nil {
            return try work()
        }
        return try control.sync(execute: work)
    }

    // MARK: - Core Audio Property Helpers

    private static func makeTapDescription() -> CATapDescription {
        let excluded: [AudioObjectID]
        if let selfID = currentProcessAudioObjectID() {
            excluded = [selfID]
        } else {
            excluded = []
        }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "Corvanib Murder Mode Tap"
        return description
    }

    static func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &pid) { pidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                pidPtr,
                &size,
                &objectID
            )
        }
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }

    private static func readTapUID(tapID: AudioObjectID) -> (OSStatus, String?) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &result)
        guard status == noErr else { return (status, nil) }
        return (status, result?.takeRetainedValue() as String?)
    }

    private static func readTapFormat(tapID: AudioObjectID) -> (OSStatus, AudioStreamBasicDescription?) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else { return (status, nil) }
        return (status, format)
    }

    private static func isPermissionStatus(_ status: OSStatus) -> Bool {
        status == kAudioHardwareIllegalOperationError || status == -60006
    }
}
#endif
