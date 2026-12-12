import Foundation
import Accelerate

/// Pure decision rules for enabling Apple's hardware voice processing (`AVAudioInputNode.setVoiceProcessingEnabled`)
/// without crashing or losing audio on Bluetooth, virtual, or multi-channel external inputs.
public enum VoiceIsolationPolicy {
    public struct InputCharacteristics: Sendable, Equatable {
        public let transport: String
        public let channelCount: Int
        public let sampleRate: Double

        public init(transport: String, channelCount: Int, sampleRate: Double) {
            self.transport = transport
            self.channelCount = channelCount
            self.sampleRate = sampleRate
        }
    }

    public enum FallbackReason: String, Sendable, Equatable {
        case disabled
        case invalidFormat
        case unsupportedTransport
        case multiChannelInput
        case engineRejected
    }

    public enum Decision: Sendable, Equatable {
        case enable
        case fallback(FallbackReason)
    }

    /// Transports where macOS VoiceProcessingIO frequently conflicts with HFP switching, loopback drivers,
    /// or aggregate devices and can fail or drop audio.
    private static let unsupportedTransports: Set<String> = [
        "bluetooth",
        "airplay",
        "virtual",
        "aggregate"
    ]

    public static func supportsHardwareVoiceProcessing(transport: String) -> Bool {
        !unsupportedTransports.contains(transport.lowercased())
    }

    /// Built-in Mac microphones expose 1–2 channel HAL arrays that support VPIO natively.
    /// Multi-channel USB/Thunderbolt interfaces often have the mic on input 2+, which VPIO can drop.
    public static func maxSupportedChannels(transport: String) -> Int {
        transport.lowercased() == "built-in" ? 2 : 1
    }

    public static func decide(enabled: Bool, input: InputCharacteristics) -> Decision {
        guard enabled else { return .fallback(.disabled) }
        guard input.sampleRate > 0, input.channelCount > 0 else { return .fallback(.invalidFormat) }
        guard supportsHardwareVoiceProcessing(transport: input.transport) else { return .fallback(.unsupportedTransport) }
        guard input.channelCount <= maxSupportedChannels(transport: input.transport) else { return .fallback(.multiChannelInput) }
        return .enable
    }
}

/// Runtime outcome of starting microphone capture with optional voice isolation.
public enum VoiceIsolationStatus: Sendable, Equatable {
    case disabled
    case hardwareAndSoftGain
    case softGainFallback(VoiceIsolationPolicy.FallbackReason)

    public var usesSoftGain: Bool {
        switch self {
        case .disabled: false
        case .hardwareAndSoftGain, .softGainFallback: true
        }
    }

    public var isHardwareActive: Bool {
        self == .hardwareAndSoftGain
    }
}

/// Gentle automatic gain normalizer for quiet / whispered speech on 16 kHz mono Float32 buffers.
/// Keeps background hiss below `noiseFloorRMS` unamplified, smoothly tracks gain across buffers,
/// and soft-limits peaks so ASR input never hard-clips.
public struct WhisperGainNormalizer: Sendable {
    public struct Config: Sendable, Equatable {
        public let targetRMS: Float
        public let noiseFloorRMS: Float
        public let maxGain: Float
        public let attackAlpha: Float
        public let releaseAlpha: Float
        public let softClipKnee: Float

        public init(
            targetRMS: Float = 0.08,
            noiseFloorRMS: Float = 0.002,
            maxGain: Float = 6.0,
            attackAlpha: Float = 0.35,
            releaseAlpha: Float = 0.15,
            softClipKnee: Float = 0.85
        ) {
            self.targetRMS = max(0.001, targetRMS)
            self.noiseFloorRMS = max(0, noiseFloorRMS)
            self.maxGain = max(1.0, maxGain)
            self.attackAlpha = min(1.0, max(0.01, attackAlpha))
            self.releaseAlpha = min(1.0, max(0.01, releaseAlpha))
            self.softClipKnee = min(0.95, max(0.5, softClipKnee))
        }

        /// Full whisper boost when software normalization is carrying the gain stage alone.
        public static let standard = Config()

        /// Gentler boost when Apple's hardware VPIO AGC is already active upstream.
        public static let withHardwareAGC = Config(
            targetRMS: 0.08,
            noiseFloorRMS: 0.002,
            maxGain: 2.5,
            attackAlpha: 0.30,
            releaseAlpha: 0.15,
            softClipKnee: 0.85
        )
    }

    public let config: Config
    public private(set) var currentGain: Float = 1.0

    public init(config: Config = .standard, initialGain: Float = 1.0) {
        self.config = config
        self.currentGain = min(config.maxGain, max(1.0, initialGain))
    }

    public mutating func reset() {
        currentGain = 1.0
    }

    /// Normalizes `samples` in place and returns the post-processing RMS.
    @discardableResult
    public mutating func process(_ samples: inout [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let inputRMS = Self.rms(of: samples)
        let desiredGain: Float
        if inputRMS < config.noiseFloorRMS || inputRMS >= config.targetRMS {
            desiredGain = 1.0
        } else {
            desiredGain = min(config.maxGain, max(1.0, config.targetRMS / inputRMS))
        }

        let alpha = desiredGain > currentGain ? config.attackAlpha : config.releaseAlpha
        currentGain += alpha * (desiredGain - currentGain)
        currentGain = min(config.maxGain, max(1.0, currentGain))

        guard currentGain > 1.001 else { return inputRMS }

        let gain = currentGain
        let knee = config.softClipKnee
        var sumSq: Float = 0
        for i in samples.indices {
            let boosted = Self.softLimit(samples[i] * gain, knee: knee)
            samples[i] = boosted
            sumSq += boosted * boosted
        }
        return sqrt(sumSq / Float(samples.count))
    }

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return samples.withUnsafeBufferPointer { rms(of: $0) }
    }

    public static func rms(of samples: UnsafeBufferPointer<Float>) -> Float {
        guard let base = samples.baseAddress, !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(base, 1, &result, vDSP_Length(samples.count))
        return result
    }

    /// Linear passthrough below `knee`, smooth `tanh` compression above `knee` capped below 0.98.
    public static func softLimit(_ sample: Float, knee: Float = 0.85) -> Float {
        guard sample.isFinite else { return 0 }
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let ceiling: Float = 0.98
        let headroom = max(0.01, ceiling - knee)
        let limited = knee + headroom * Foundation.tanh((magnitude - knee) / headroom)
        return sample >= 0 ? limited : -limited
    }
}
