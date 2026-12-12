import AVFoundation
import Foundation
import CorvanibCore

/// Live input level meter for the onboarding microphone check. Measures across all channels so multi-channel audio
/// interfaces with a mic on input 2+ still light up the level bars.
@MainActor
final class MicrophoneMeter {
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?

    var isRunning: Bool { engine != nil }

    func start(
        preferredDeviceUID: String?,
        inputDevices: [AudioInputDevice],
        onDeviceName: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void
    ) {
        stop(onLevel: onLevel)
        let pinned = preferredDeviceUID.flatMap { uid in inputDevices.first { $0.uid == uid } }
        let name = pinned?.name
            ?? AVCaptureDevice.default(for: .audio)?.localizedName
            ?? String(localized: "Default microphone", comment: "Name shown for the microphone when macOS does not report a device name.")
        onDeviceName(name)
        let engine = AVAudioEngine()
        do {
            try MicrophoneInput.start(engine, bufferSize: 1024, preferredDeviceUID: preferredDeviceUID) { buffer, _ in
                guard let channels = buffer.floatChannelData else { return }
                let count = Int(buffer.frameLength)
                let channelCount = Int(buffer.format.channelCount)
                guard count > 0, channelCount > 0 else { return }
                // Take the loudest channel's RMS so an XLR mic on input 2 of a 2ch interface registers at full strength.
                var peakRMS: Float = 0
                for c in 0..<channelCount {
                    let samples = channels[c]
                    var sum: Float = 0
                    for i in 0..<count { sum += samples[i] * samples[i] }
                    peakRMS = max(peakRMS, sqrt(sum / Float(count)))
                }
                let scaled = min(1, max(0, peakRMS * 8))
                DispatchQueue.main.async { onLevel(scaled) }
            }
            self.engine = engine
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, let engine, self.engine === engine else { return }
                    self.start(preferredDeviceUID: preferredDeviceUID, inputDevices: AudioDevices.inputDevices(), onDeviceName: onDeviceName, onLevel: onLevel)
                }
            }
        } catch {
            onDeviceName(String(localized: "Microphone unavailable", comment: "Shown instead of the microphone name when the input device could not be opened."))
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    func stop(onLevel: (@MainActor (Float) -> Void)? = nil) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver); self.configObserver = nil }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        onLevel?(0)
    }
}
