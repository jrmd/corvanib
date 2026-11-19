import Foundation
import CoreAudio

/// What kind of microphone and speaker the Mac is using, for the diagnostic log. Deliberately never the device's name,
/// which is often the owner's ("Sam's AirPods"); the transport and sample rate are what explain a route change.
enum AudioDevices {
    static func summary() -> String {
        "input \(describe(selector: kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeInput)) · output \(describe(selector: kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeOutput))"
    }

    private static func describe(selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> String {
        guard let device: AudioDeviceID = value(of: AudioObjectID(kAudioObjectSystemObject), selector, scope: kAudioObjectPropertyScopeGlobal), device != kAudioObjectUnknown else { return "none" }
        let transport: UInt32 = value(of: device, kAudioDevicePropertyTransportType, scope: scope) ?? 0
        let rate: Float64 = value(of: device, kAudioDevicePropertyNominalSampleRate, scope: scope) ?? 0
        return "\(transportName(transport)) @ \(Int(rate)) Hz"
    }

    private static func value<T>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let result = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { result.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, result) == noErr else { return nil }
        return result.pointee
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
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        return bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) ? String(decoding: bytes, as: UTF8.self) : String(value)
    }
}
