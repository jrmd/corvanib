import AVFoundation
import MicrophoneBridge

public enum MicrophoneInput {
    /// Error code returned by `CorvanibMicrophone` when starting with voice processing failed and should be retried on a clean engine without VPIO.
    static let voiceProcessingStartFailedCode = 4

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
