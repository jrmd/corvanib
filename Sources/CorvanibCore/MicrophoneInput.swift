import AVFoundation
#if os(macOS)
import MicrophoneBridge
#endif

public enum MicrophoneInput {
    /// Error code returned when starting with voice processing failed and should be retried on a clean engine without VPIO.
    static let voiceProcessingStartFailedCode = 4

    #if os(macOS)
    /// Opens the microphone, pinned to `preferredDeviceUID` when that device is connected and the system default
    /// otherwise. A pinned device that is gone, or refuses to open, must never cost the user their dictation.
    @discardableResult
    public static func start(
        _ engine: AVAudioEngine,
        bufferSize: AVAudioFrameCount,
        preferredDeviceUID: String? = nil,
        voiceIsolation: Bool = false,
        tap: @escaping AVAudioNodeTapBlock
    ) throws -> VoiceIsolationStatus {
        let devices = AudioDevices.inputDevices()
        var pinned: AudioDeviceID?
        var resolvedDevice: AudioInputDevice?
        switch InputDeviceChoice.resolve(preferredUID: preferredDeviceUID, availableUIDs: devices.map(\.uid)) {
        case .systemDefault:
            resolvedDevice = devices.first(where: \.isDefault)
        case .unavailable:
            resolvedDevice = devices.first(where: \.isDefault)
            DiagnosticLog.log(.audio, "preferred input unavailable; using system default")
        case .preferred(let uid):
            pinned = AudioDevices.inputDeviceID(forUID: uid)
            resolvedDevice = pinned != nil ? devices.first(where: { $0.uid == uid }) : devices.first(where: \.isDefault)
            DiagnosticLog.log(.audio, pinned.map { "using preferred input · \(AudioDevices.describe(device: $0, scope: kAudioObjectPropertyScopeInput))" } ?? "preferred input unavailable; using system default")
        }

        let transport = resolvedDevice?.transport ?? "unknown"
        let allowHardwareVPIO = voiceIsolation && VoiceIsolationPolicy.supportsHardwareVoiceProcessing(transport: transport)
        let maxVPChannels = AVAudioChannelCount(VoiceIsolationPolicy.maxSupportedChannels(transport: transport))

        var attemptedHardwareVPIO = allowHardwareVPIO
        var vpActive: ObjCBool = false
        var vpFallbackCode = 0
        do {
            do {
                try CorvanibMicrophone.start(
                    engine,
                    bufferSize: bufferSize,
                    deviceID: pinned ?? AudioDeviceID(kAudioObjectUnknown),
                    voiceProcessing: allowHardwareVPIO,
                    maxVoiceProcessingChannels: maxVPChannels,
                    voiceProcessingActive: &vpActive,
                    voiceProcessingFallbackCode: &vpFallbackCode,
                    tap: tap
                )
            } catch let error as NSError where pinned != nil && error.domain == "CorvanibMicrophone" && error.code == 3 {
                DiagnosticLog.log(.audio, "preferred input could not be opened; using system default")
                let defaultTransport = devices.first(where: \.isDefault)?.transport ?? "unknown"
                let defaultAllowVPIO = voiceIsolation && VoiceIsolationPolicy.supportsHardwareVoiceProcessing(transport: defaultTransport)
                let defaultMaxCh = AVAudioChannelCount(VoiceIsolationPolicy.maxSupportedChannels(transport: defaultTransport))
                attemptedHardwareVPIO = defaultAllowVPIO
                vpActive = false
                vpFallbackCode = 0
                try CorvanibMicrophone.start(
                    engine,
                    bufferSize: bufferSize,
                    deviceID: AudioDeviceID(kAudioObjectUnknown),
                    voiceProcessing: defaultAllowVPIO,
                    maxVoiceProcessingChannels: defaultMaxCh,
                    voiceProcessingActive: &vpActive,
                    voiceProcessingFallbackCode: &vpFallbackCode,
                    tap: tap
                )
            }
        } catch let error as NSError where error.domain == "CorvanibMicrophone" && error.code == 1 {
            throw DictationError(.noMicrophone, error.localizedDescription)
        }

        if !voiceIsolation {
            return .disabled
        }
        if vpActive.boolValue {
            DiagnosticLog.log(.audio, "voice isolation active · hardware VPIO + AGC + soft gain")
            return .hardwareAndSoftGain
        }
        let reason = Self.resolveFallbackReason(attemptedHardwareVPIO: attemptedHardwareVPIO, bridgeFallbackCode: vpFallbackCode)
        DiagnosticLog.log(.audio, "voice isolation fallback (\(reason.rawValue)) · using soft gain only")
        return .softGainFallback(reason)
    }
    #elseif os(iOS)
    /// Configures and activates `AVAudioSession` before creating `AVAudioEngine` so iOS does not emit
    /// a spurious `AVAudioEngineConfigurationChange` restart during engine startup.
    public static func prepareSession(
        preferredDeviceUID: String? = nil,
        voiceIsolation: Bool = false
    ) throws {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = [
            .defaultToSpeaker,
            .allowBluetoothHFP,
            .allowBluetoothA2DP,
        ]
        let mode: AVAudioSession.Mode = voiceIsolation ? .default : .measurement
        if session.category != .playAndRecord || session.mode != mode || session.categoryOptions != options {
            try session.setCategory(.playAndRecord, mode: mode, options: options)
        }

        if let preferredDeviceUID {
            if let matchingPort = session.availableInputs?.first(where: { $0.uid == preferredDeviceUID }) {
                if session.preferredInput?.uid != matchingPort.uid {
                    do {
                        try session.setPreferredInput(matchingPort)
                    } catch {
                        DiagnosticLog.log(.audio, "iOS preferred input could not be set; using system default")
                    }
                }
            } else {
                DiagnosticLog.log(.audio, "iOS preferred input unavailable; using system default")
            }
        }

        try session.setActive(true, options: [])
    }

    /// Configures `AVAudioSession` for recording, installs an `AVAudioEngine` input tap resampled to 16 kHz mono
    /// Float32 PCM, and starts the engine.
    @discardableResult
    public static func start(
        _ engine: AVAudioEngine,
        bufferSize: AVAudioFrameCount,
        preferredDeviceUID: String? = nil,
        voiceIsolation: Bool = false,
        sessionAlreadyPrepared: Bool = false,
        onLevel: (@Sendable (Float) -> Void)? = nil,
        tap: @escaping AVAudioNodeTapBlock
    ) throws -> VoiceIsolationStatus {
        let session = AVAudioSession.sharedInstance()
        if !sessionAlreadyPrepared {
            try prepareSession(preferredDeviceUID: preferredDeviceUID, voiceIsolation: voiceIsolation)
        }

        let inputNode = engine.inputNode
        let transport = currentInputTransport(session: session)
        let allowHardwareVPIO = voiceIsolation && VoiceIsolationPolicy.supportsHardwareVoiceProcessing(transport: transport)
        var vpActive = false
        var vpFallbackCode = 0

        if allowHardwareVPIO {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                vpActive = true
            } catch {
                DiagnosticLog.log(.audio, "iOS voice processing enable failed: \(DiagnosticLog.describe(error))")
                vpFallbackCode = 2
            }
        }

        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            deactivateSession()
            throw DictationError(.noMicrophone, "No microphone input is available.")
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            deactivateSession()
            throw DictationError(.other, "Could not create the transcription audio format.")
        }

        var converter: AVAudioConverter?
        var lastSourceFormat: AVAudioFormat?
        var cachedResampledBuffer: AVAudioPCMBuffer?

        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, time in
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
            let delivered: AVAudioPCMBuffer
            if inputFormat.sampleRate == 16_000,
               inputFormat.channelCount == 1,
               inputFormat.commonFormat == .pcmFormatFloat32,
               !inputFormat.isInterleaved {
                delivered = inputBuffer
            } else {
                if lastSourceFormat != inputFormat {
                    lastSourceFormat = inputFormat
                    converter = AVAudioConverter(from: inputFormat, to: targetFormat)
                }
                guard let converter else { return }
                let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * 16_000.0 / inputFormat.sampleRate)) + 32
                let resampled: AVAudioPCMBuffer
                if let existing = cachedResampledBuffer, existing.frameCapacity >= capacity {
                    resampled = existing
                } else {
                    guard let allocated = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(capacity, 2048)) else { return }
                    cachedResampledBuffer = allocated
                    resampled = allocated
                }
                resampled.frameLength = 0
                var supplied = false
                var convertError: NSError?
                let status = converter.convert(to: resampled, error: &convertError) { _, inputStatus in
                    if supplied {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    inputStatus.pointee = .haveData
                    return inputBuffer
                }
                guard status != .error, resampled.frameLength > 0 else { return }
                delivered = resampled
            }

            if let onLevel, let channel = delivered.floatChannelData?[0] {
                let rms = WhisperGainNormalizer.rms(of: UnsafeBufferPointer(start: channel, count: Int(delivered.frameLength)))
                onLevel(min(1, rms * 5))
            }

            tap(delivered, time)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            if vpActive {
                throw NSError(
                    domain: "CorvanibMicrophone",
                    code: voiceProcessingStartFailedCode,
                    userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
                )
            }
            deactivateSession()
            throw error
        }

        if !voiceIsolation {
            return .disabled
        }
        if vpActive {
            DiagnosticLog.log(.audio, "voice isolation active · iOS hardware VPIO + soft gain")
            return .hardwareAndSoftGain
        }
        let reason = Self.resolveFallbackReason(attemptedHardwareVPIO: allowHardwareVPIO, bridgeFallbackCode: vpFallbackCode)
        DiagnosticLog.log(.audio, "voice isolation fallback (\(reason.rawValue)) · using soft gain only")
        return .softGainFallback(reason)
    }

    /// Stops the engine, removes the input tap, and cleanly deactivates `AVAudioSession`.
    public static func stop(_ engine: AVAudioEngine) {
        if engine.isRunning {
            engine.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
        deactivateSession()
    }

    /// Deactivates the shared `AVAudioSession`, notifying interrupted audio apps so playback can resume.
    public static func deactivateSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            DiagnosticLog.log(.audio, "iOS AVAudioSession deactivate failed: \(DiagnosticLog.describe(error))")
        }
    }

    /// Privacy-safe summary of the active iOS audio route (port types and sample rate, never user-identifying device names).
    public static func currentRouteSummary() -> String {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        let inputs = route.inputs.map { $0.portType.rawValue }.joined(separator: "+")
        let outputs = route.outputs.map { $0.portType.rawValue }.joined(separator: "+")
        return "input \(inputs.isEmpty ? "none" : inputs) (\(Int(session.sampleRate)) Hz, \(session.inputNumberOfChannels) ch) · output \(outputs.isEmpty ? "none" : outputs)"
    }

    private static func currentInputTransport(session: AVAudioSession) -> String {
        guard let portType = session.currentRoute.inputs.first?.portType else { return "unknown" }
        switch portType {
        case .builtInMic:
            return "built-in"
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            return "bluetooth"
        case .airPlay:
            return "airplay"
        case .usbAudio:
            return "usb"
        case .headsetMic:
            return "wired"
        default:
            return portType.rawValue.lowercased()
        }
    }
    #endif

    static func resolveFallbackReason(attemptedHardwareVPIO: Bool, bridgeFallbackCode: Int) -> VoiceIsolationPolicy.FallbackReason {
        guard attemptedHardwareVPIO else { return .unsupportedTransport }
        switch bridgeFallbackCode {
        case 1: return .multiChannelInput
        default: return .engineRejected
        }
    }

    static func isVoiceProcessingStartFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "CorvanibMicrophone" && nsError.code == voiceProcessingStartFailedCode
    }
}
