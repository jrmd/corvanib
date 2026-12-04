import AVFoundation
import MicrophoneBridge

public enum MicrophoneInput {
    /// Opens the microphone, pinned to `preferredDeviceUID` when that device is connected and the system default
    /// otherwise. A pinned device that is gone, or refuses to open, must never cost the user their dictation.
    public static func start(_ engine: AVAudioEngine, bufferSize: AVAudioFrameCount, preferredDeviceUID: String? = nil, tap: @escaping AVAudioNodeTapBlock) throws {
        var pinned: AudioDeviceID?
        switch InputDeviceChoice.resolve(preferredUID: preferredDeviceUID, availableUIDs: AudioDevices.inputDevices().map(\.uid)) {
        case .systemDefault: break
        case .unavailable: DiagnosticLog.log(.audio, "preferred input unavailable; using system default")
        case .preferred(let uid):
            pinned = AudioDevices.inputDeviceID(forUID: uid)
            DiagnosticLog.log(.audio, pinned.map { "using preferred input · \(AudioDevices.describe(device: $0, scope: kAudioObjectPropertyScopeInput))" } ?? "preferred input unavailable; using system default")
        }
        do {
            do {
                try CorvanibMicrophone.start(engine, bufferSize: bufferSize, deviceID: pinned ?? AudioDeviceID(kAudioObjectUnknown), tap: tap)
            } catch let error as NSError where pinned != nil && error.domain == "CorvanibMicrophone" && error.code == 3 {
                DiagnosticLog.log(.audio, "preferred input could not be opened; using system default")
                try CorvanibMicrophone.start(engine, bufferSize: bufferSize, deviceID: AudioDeviceID(kAudioObjectUnknown), tap: tap)
            }
        } catch let error as NSError where error.domain == "CorvanibMicrophone" && error.code == 1 {
            throw DictationError(.noMicrophone, error.localizedDescription)
        }
    }
}
