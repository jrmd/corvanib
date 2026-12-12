#if os(macOS)
import Foundation
import CoreAudio
import AudioToolbox

/// The few things the muter needs from the system's output device, so the restore rules can be tested without touching a real speaker.
public protocol OutputAudioBackend {
    func defaultOutputDevice() -> UInt32?
    /// nil when the device has no settable mute.
    func isMuted(_ device: UInt32) -> Bool?
    func setMuted(_ device: UInt32, _ muted: Bool) -> Bool
    /// nil when the device has no settable volume.
    func volume(_ device: UInt32) -> Float?
    func setVolume(_ device: UInt32, _ volume: Float) -> Bool
}

/// Silences the default output while Corvanib listens, so music and video do not bleed into the microphone, and puts back exactly what it changed.
/// Not thread-safe: the app drives it from the main actor.
public final class OutputMuter {
    enum Held: Equatable {
        case muted(device: UInt32)
        case ducked(device: UInt32, volume: Float)
    }

    private let backend: OutputAudioBackend
    private(set) var held: Held?
    public var isMuting: Bool { held != nil }

    public init(backend: OutputAudioBackend = CoreAudioOutput()) { self.backend = backend }

    public func mute() {
        guard held == nil, let device = backend.defaultOutputDevice() else { return }
        if let muted = backend.isMuted(device) {
            // Already silent is the user's choice, so it is theirs to undo.
            if muted { DiagnosticLog.log(.audio, "output already muted"); return }
            if backend.setMuted(device, true) { held = .muted(device: device); DiagnosticLog.log(.audio, "output muted"); return }
        }
        guard let volume = backend.volume(device), volume > OutputMuter.silent else { return }
        if backend.setVolume(device, 0) { held = .ducked(device: device, volume: volume); DiagnosticLog.log(.audio, "output volume ducked") }
        else { DiagnosticLog.log(.audio, "output could not be muted") }
    }

    /// Safe to call any number of times, and from every way listening can end.
    public func restore() {
        guard let held else { return }
        self.held = nil
        switch held {
        case .muted(let device):
            // Unmuted behind our back means the user already took it back.
            if backend.isMuted(device) == true { _ = backend.setMuted(device, false) }
        case .ducked(let device, let volume):
            // Anything but our silence means the user moved the slider; leave their level alone.
            if let current = backend.volume(device), current <= OutputMuter.silent { _ = backend.setVolume(device, volume) }
        }
        DiagnosticLog.log(.audio, "output restored")
    }

    private static let silent: Float = 0.001
}

public struct CoreAudioOutput: OutputAudioBackend {
    public init() {}

    public func defaultOutputDevice() -> UInt32? {
        let device: AudioDeviceID? = AudioDevices.value(of: AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        return device.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    public func isMuted(_ device: UInt32) -> Bool? {
        guard settable(device, kAudioDevicePropertyMute) else { return nil }
        return AudioDevices.value(of: device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput).map { (flag: UInt32) in flag != 0 }
    }

    public func setMuted(_ device: UInt32, _ muted: Bool) -> Bool { set(device, kAudioDevicePropertyMute, muted ? UInt32(1) : UInt32(0)) }

    public func volume(_ device: UInt32) -> Float? {
        guard settable(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume) else { return nil }
        return AudioDevices.value(of: device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    }

    public func setVolume(_ device: UInt32, _ volume: Float) -> Bool { set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, volume) }

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    private func settable(_ device: UInt32, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = address(selector)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &address) && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private func set<T>(_ device: UInt32, _ selector: AudioObjectPropertySelector, _ value: T) -> Bool {
        var address = address(selector)
        return withUnsafeBytes(of: value) { buffer in
            guard let base = buffer.baseAddress else { return false }
            return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(buffer.count), base) == noErr
        }
    }
}
#endif
