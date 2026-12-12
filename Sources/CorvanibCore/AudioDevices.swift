#if os(macOS)
import Foundation
import CoreAudio

/// What kind of microphone and speaker the Mac is using, for the diagnostic log. Deliberately never the device's name,
/// which is often the owner's ("Sam's AirPods"); the transport and sample rate are what explain a route change.
public enum AudioDevices {
    public static func summary() -> String {
        "input \(describe(selector: kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeInput)) · output \(describe(selector: kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeOutput))"
    }

    /// The input devices that can record, with the one macOS would use by default marked. Aggregate devices that
    /// CoreAudio creates for itself are hidden, so they never show up here.
    public static func inputDevices() -> [AudioInputDevice] {
        let defaultInput = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        return deviceIDs().compactMap { id in
            guard inputChannels(of: id) > 0, !isHidden(id), let uid = string(of: id, kAudioDevicePropertyDeviceUID) else { return nil }
            let transport: UInt32 = value(of: id, kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
            return AudioInputDevice(uid: uid, name: string(of: id, kAudioObjectPropertyName) ?? uid, transport: transportName(transport), isDefault: id == defaultInput)
        }
    }

    /// The device with this UID if it is connected and can record, otherwise nil.
    public static func inputDeviceID(forUID uid: String) -> AudioDeviceID? {
        var cfUID = uid as CFString
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        guard status == noErr, id != kAudioObjectUnknown, inputChannels(of: id) > 0 else { return nil }
        return id
    }

    /// Calls `handler` on the main queue whenever a device is plugged in or removed, or the default input changes.
    /// The listeners stay registered until the returned observer is released.
    public static func observeChanges(_ handler: @escaping @Sendable () -> Void) -> AudioDeviceObserver { AudioDeviceObserver(handler) }

    static func describe(device: AudioDeviceID, scope: AudioObjectPropertyScope) -> String {
        let transport: UInt32 = value(of: device, kAudioDevicePropertyTransportType, scope: scope) ?? 0
        let rate: Float64 = value(of: device, kAudioDevicePropertyNominalSampleRate, scope: scope) ?? 0
        return "\(transportName(transport)) @ \(Int(rate)) Hz"
    }

    private static func describe(selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> String {
        guard let device = defaultDevice(selector) else { return "none" }
        return describe(device: device, scope: scope)
    }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        guard let device: AudioDeviceID = value(of: AudioObjectID(kAudioObjectSystemObject), selector, scope: kAudioObjectPropertyScopeGlobal), device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func deviceIDs() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func inputChannels(of device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func isHidden(_ device: AudioDeviceID) -> Bool {
        (value(of: device, kAudioDevicePropertyIsHidden, scope: kAudioObjectPropertyScopeGlobal) as UInt32? ?? 0) != 0
    }

    private static func string(of object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }

    static func value<T>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
            guard let base = buffer.baseAddress,
                  AudioObjectGetPropertyData(object, &address, 0, nil, &size, base) == noErr else { return nil }
            return base.pointee
        }
    }

    private static func transportName(_ type: UInt32) -> String {
        switch type {
        case kAudioDeviceTransportTypeBuiltIn: "built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "bluetooth"
        case kAudioDeviceTransportTypeUSB: "usb"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        case kAudioDeviceTransportTypeAggregate: "aggregate"
        case kAudioDeviceTransportTypeAirPlay: "airplay"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: "display"
        case kAudioDeviceTransportTypeThunderbolt: "thunderbolt"
        case 0: "unknown"
        default: "other(\(fourCC(type)))"
        }
    }

    private static func fourCC(_ value: UInt32) -> String {
        let b0 = UInt8((value >> 24) & 0xFF)
        let b1 = UInt8((value >> 16) & 0xFF)
        let b2 = UInt8((value >> 8) & 0xFF)
        let b3 = UInt8(value & 0xFF)
        guard b0 >= 32 && b0 < 127 && b1 >= 32 && b1 < 127 && b2 >= 32 && b2 < 127 && b3 >= 32 && b3 < 127 else {
            return String(value)
        }
        return String(decoding: [b0, b1, b2, b3], as: UTF8.self)
    }
}

/// A microphone macOS can record from. The name is for the settings screen only; it never reaches the diagnostic log.
public struct AudioInputDevice: Sendable, Identifiable, Equatable {
    public let uid: String
    public let name: String
    public let transport: String
    public let isDefault: Bool
    public var id: String { uid }
    public init(uid: String, name: String, transport: String, isDefault: Bool) { self.uid = uid; self.name = name; self.transport = transport; self.isDefault = isDefault }
}

/// Which microphone a recording should open, decided without touching CoreAudio so it can be tested.
public enum InputDeviceChoice: Equatable, Sendable {
    /// Follow whatever macOS has as the default input.
    case systemDefault
    /// The pinned device is connected.
    case preferred(uid: String)
    /// A device was pinned but is not connected, so the system default is used instead.
    case unavailable

    public static func resolve(preferredUID: String?, availableUIDs: some Collection<String>) -> InputDeviceChoice {
        guard let preferredUID else { return .systemDefault }
        return availableUIDs.contains(preferredUID) ? .preferred(uid: preferredUID) : .unavailable
    }
}

/// Keeps CoreAudio listeners for device changes registered for as long as it lives.
public final class AudioDeviceObserver: @unchecked Sendable {
    private static let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
    private let block: AudioObjectPropertyListenerBlock
    init(_ handler: @escaping @Sendable () -> Void) {
        block = { _, _ in handler() }
        for selector in Self.selectors {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
    }
    deinit {
        for selector in Self.selectors {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
    }
}
#endif
