import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import CorvanibCore

@Suite struct MeetingAudioSpoolTests {
    private static func makeTempDir(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-spool-test-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    @Test func writesValidIncrementalIEEEFloatWAVHeadersAndRoundTripsViaAVAudioFile() throws {
        let dir = Self.makeTempDir("roundtrip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spool = try MeetingAudioSpool(directory: dir, sampleRate: 16_000)
        let micChunkA: [Float] = (0..<1_600).map { sin(Float($0) * 0.05) * 0.5 }
        let micChunkB: [Float] = (0..<800).map { cos(Float($0) * 0.08) * 0.25 }
        let remoteChunk: [Float] = (0..<2_000).map { sin(Float($0) * 0.03) * 0.4 }

        spool.appendMic(micChunkA)
        spool.appendMic(micChunkB)
        spool.appendRemote(remoteChunk)
        spool.finish()

        #expect(spool.micSampleCount == micChunkA.count + micChunkB.count)
        #expect(spool.remoteSampleCount == remoteChunk.count)

        let expectedMic = micChunkA + micChunkB
        let micData = try Data(contentsOf: spool.micFileURL)
        #expect(micData.count == 44 + expectedMic.count * 4)
        #expect(String(decoding: micData[0..<4], as: UTF8.self) == "RIFF")
        #expect(Self.readUInt32LE(micData, offset: 4) == UInt32(36 + expectedMic.count * 4))
        #expect(String(decoding: micData[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: micData[12..<16], as: UTF8.self) == "fmt ")
        #expect(Self.readUInt32LE(micData, offset: 16) == 16)
        #expect(Self.readUInt16LE(micData, offset: 20) == 3) // WAVE_FORMAT_IEEE_FLOAT
        #expect(Self.readUInt16LE(micData, offset: 22) == 1) // mono
        #expect(Self.readUInt32LE(micData, offset: 24) == 16_000)
        #expect(Self.readUInt32LE(micData, offset: 28) == 64_000)
        #expect(Self.readUInt16LE(micData, offset: 32) == 4)
        #expect(Self.readUInt16LE(micData, offset: 34) == 32)
        #expect(String(decoding: micData[36..<40], as: UTF8.self) == "data")
        #expect(Self.readUInt32LE(micData, offset: 40) == UInt32(expectedMic.count * 4))

        // Verify AVAudioFile reads both WAVs cleanly and sample values match exactly.
        let micFile = try AVAudioFile(forReading: spool.micFileURL)
        #expect(micFile.fileFormat.sampleRate == 16_000)
        #expect(micFile.fileFormat.channelCount == 1)
        #expect(Int(micFile.length) == expectedMic.count)

        let micBuffer = AVAudioPCMBuffer(pcmFormat: micFile.processingFormat, frameCapacity: AVAudioFrameCount(micFile.length))!
        try micFile.read(into: micBuffer)
        let readMic = Array(UnsafeBufferPointer(start: micBuffer.floatChannelData![0], count: Int(micBuffer.frameLength)))
        #expect(readMic.count == expectedMic.count)
        for (a, b) in zip(readMic, expectedMic) {
            #expect(abs(a - b) < 1e-6)
        }

        let remoteFile = try AVAudioFile(forReading: spool.remoteFileURL)
        #expect(Int(remoteFile.length) == remoteChunk.count)
    }

    @Test func periodicHeaderPatchingKeepsWAVReadableBeforeFinish() throws {
        let dir = Self.makeTempDir("crash-safe")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spool = try MeetingAudioSpool(directory: dir, sampleRate: 16_000)
        // Write > 2 seconds of audio (exceeding the 32,000-sample periodic patch interval) and flush without finish().
        let samples = [Float](repeating: 0.125, count: 36_000)
        spool.appendMic(samples)
        spool.flush()

        let file = try AVAudioFile(forReading: spool.micFileURL)
        #expect(Int(file.length) == samples.count)
        spool.finish()
    }

    @Test func deleteScratchRemovesDirectoryCleanlyAndIsIdempotent() throws {
        let dir = Self.makeTempDir("delete")
        let spool = try MeetingAudioSpool(directory: dir)
        spool.appendMic([0.1, 0.2, 0.3])
        spool.appendRemote([0.4, 0.5])

        try spool.deleteScratch()
        #expect(!FileManager.default.fileExists(atPath: dir.path))

        // Calling deleteScratch again or appending after close is a safe no-op.
        spool.appendMic([0.9])
        try spool.deleteScratch()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func monotonicClockTracksElapsedTimeAcrossMultiplePauses() {
        // Apple Silicon timebase: 125 / 3 ns per tick -> 24_000_000 ticks per second.
        let ticksPerSecond: UInt64 = 24_000_000
        let t0: UInt64 = 1_000_000_000
        var clock = MeetingAudioClock(startHostTime: t0, timebaseNumer: 125, timebaseDenom: 3)

        #expect(abs(clock.elapsedSeconds(at: t0) - 0.0) < 1e-9)
        #expect(abs(clock.elapsedSeconds(at: t0 + 10 * ticksPerSecond) - 10.0) < 1e-6)

        // Pause at t = 15 s; elapsed stays frozen at 15 s even as wall time advances.
        clock.pause(at: t0 + 15 * ticksPerSecond)
        #expect(clock.isPaused)
        #expect(abs(clock.elapsedSeconds(at: t0 + 25 * ticksPerSecond) - 15.0) < 1e-6)
        // Double pause is idempotent.
        clock.pause(at: t0 + 30 * ticksPerSecond)
        #expect(abs(clock.elapsedSeconds(at: t0 + 40 * ticksPerSecond) - 15.0) < 1e-6)
        // An audio timestamp stamped just before pause keeps its exact pre-pause offset.
        #expect(abs(clock.elapsedSeconds(at: t0 + 12 * ticksPerSecond) - 12.0) < 1e-6)

        // Resume at t = 35 s (paused for 20 s). At t = 40 s active duration is 20 s.
        clock.resume(at: t0 + 35 * ticksPerSecond)
        #expect(!clock.isPaused)
        #expect(abs(clock.elapsedSeconds(at: t0 + 40 * ticksPerSecond) - 20.0) < 1e-6)
        // Double resume is idempotent.
        clock.resume(at: t0 + 42 * ticksPerSecond)
        #expect(abs(clock.elapsedSeconds(at: t0 + 45 * ticksPerSecond) - 25.0) < 1e-6)

        // Second pause cycle: pause at 45 s, resume at 55 s (10 s paused). At 60 s -> 30 s active.
        clock.pause(at: t0 + 45 * ticksPerSecond)
        clock.resume(at: t0 + 55 * ticksPerSecond)
        #expect(abs(clock.elapsedSeconds(at: t0 + 60 * ticksPerSecond) - 30.0) < 1e-6)
    }

    @Test func silentTapDetectorFiresOnceAfterThresholdAndCancelsOnRealAudio() {
        var detector = SilentTapDetector(thresholdSeconds: 8.0)
        for _ in 0..<8 {
            let triggered = detector.record(durationSeconds: 1.0, isAllZero: true)
            #expect(!triggered)
        }
        // Crossing > 8.0 s triggers exactly once.
        let crossed = detector.record(durationSeconds: 0.1, isAllZero: true)
        #expect(crossed)
        let repeated = detector.record(durationSeconds: 5.0, isAllZero: true)
        #expect(!repeated)

        // If non-zero audio arrives first, subsequent quiet periods do not falsely trigger TCC warning.
        var activeDetector = SilentTapDetector(thresholdSeconds: 8.0)
        let beforeAudio = activeDetector.record(durationSeconds: 3.0, isAllZero: true)
        #expect(!beforeAudio)
        let onAudio = activeDetector.record(durationSeconds: 0.1, isAllZero: false)
        #expect(!onAudio)
        let afterAudio = activeDetector.record(durationSeconds: 15.0, isAllZero: true)
        #expect(!afterAudio)
    }

    @Test func systemAudioConverterDownmixesAndResamplesStereoFormats() {
        let converter = SystemAudioConverter()

        // 48 kHz interleaved Float32 stereo (L = 0.5, R = -0.1 -> mono = 0.2)
        let frames = 4_800 // 100 ms
        var interleaved = [Float]()
        interleaved.reserveCapacity(frames * 2)
        for _ in 0..<frames {
            interleaved.append(0.5)
            interleaved.append(-0.1)
        }
        let asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let convertOnce: () -> SystemAudioConverter.Output? = {
            interleaved.withUnsafeMutableBytes { raw -> SystemAudioConverter.Output? in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                return converter.convert(bufferList: &abl, format: asbd)
            }
        }

        let first = convertOnce()
        let second = convertOnce()
        #expect(first != nil)
        #expect(second != nil)
        if let first, let second {
            #expect(!first.isAllZero)
            #expect(abs(first.sourceDurationSeconds - 0.1) < 1e-6)
            // First buffer reflects AVAudioConverter's initial FIR priming delay; steady-state buffer yields ~1,600 samples.
            #expect(first.samples.count >= 1_200 && first.samples.count <= 1_650)
            #expect(second.samples.count >= 1_550 && second.samples.count <= 1_650)
            let mid = second.samples[second.samples.count / 2]
            #expect(abs(mid - 0.2) < 0.02)
        }

        // 16 kHz non-interleaved Float32 3-channel (ch0 = 0.6, ch1 = 0.3, ch2 = -0.3 -> mono = 0.2)
        var ch0 = [Float](repeating: 0.6, count: 160)
        var ch1 = [Float](repeating: 0.3, count: 160)
        var ch2 = [Float](repeating: -0.3, count: 160)
        let multiASBD = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 3,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let multiOutput: SystemAudioConverter.Output? = ch0.withUnsafeMutableBytes { r0 in
            ch1.withUnsafeMutableBytes { r1 in
                ch2.withUnsafeMutableBytes { r2 in
                    let abl = AudioBufferList.allocate(maximumBuffers: 3)
                    defer { free(abl.unsafeMutablePointer) }
                    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r0.count), mData: r0.baseAddress)
                    abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r1.count), mData: r1.baseAddress)
                    abl[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r2.count), mData: r2.baseAddress)
                    return converter.convert(bufferList: abl.unsafePointer, format: multiASBD)
                }
            }
        }
        #expect(multiOutput?.isAllZero == false)
        #expect(multiOutput?.samples.count == 160)
        if let sample = multiOutput?.samples.first {
            #expect(abs(sample - 0.2) < 1e-5)
        }

        // 16 kHz interleaved Int16 stereo all-zeros -> exact digital silence detected.
        var zeros = [Int16](repeating: 0, count: 640)
        let int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let zeroOutput = zeros.withUnsafeMutableBytes { raw -> SystemAudioConverter.Output? in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            return converter.convert(bufferList: &abl, format: int16ASBD)
        }
        #expect(zeroOutput?.isAllZero == true)
        #expect(zeroOutput?.samples.count == 320)
    }
}
