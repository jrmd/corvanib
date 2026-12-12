import Foundation
import XCTest
import zlib
@testable import CorvanibCore

final class ZipExtractorTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-zip-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    #if os(macOS)
    private func runZip(arguments: [String], in workingDirectory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTFail("zip failed (\(process.terminationStatus)): \(err)")
            throw NSError(domain: "ZipExtractorTests", code: Int(process.terminationStatus))
        }
    }

    func testExtractsStoredFilesByteForByte() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)

        let textData = Data("Hello Corvanib stored ZIP — café naïve 🚀\n".utf8)
        let binaryData = Data((0..<4096).map { UInt8(($0 &* 73 &+ 19) & 0xFF) })
        let emptyData = Data()

        try textData.write(to: src.appendingPathComponent("hello.txt"))
        try binaryData.write(to: src.appendingPathComponent("weights.bin"))
        try emptyData.write(to: src.appendingPathComponent("empty.dat"))

        let zipURL = root.appendingPathComponent("stored.zip")
        try runZip(arguments: ["-0", "-q", "-r", zipURL.path, "."], in: src)

        try ZipExtractor.extract(zipURL: zipURL, to: dst)

        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("hello.txt")), textData)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("weights.bin")), binaryData)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("empty.dat")), emptyData)
    }

    func testExtractsDeflatedTextAndLargeBinaryFilesByteForByte() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)

        // Highly compressible payload (> 256 KB) that expands across multiple 64 KB output buffers per input read.
        let highlyCompressible = Data(repeating: 0x41, count: 300_000)
        // Multi-chunk UTF-8 text.
        let repeatedText = Data(String(repeating: "Corvanib dictation cleanup tagger test line 12345.\n", count: 4000).utf8)
        // Pseudo-random binary (> 150 KB) spanning multiple 64 KB compressed input chunks.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        var randomBinary = Data(count: 180_000)
        randomBinary.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<180_000 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                ptr[i] = UInt8((state >> 33) & 0xFF)
            }
        }
        let emptyFile = Data()

        try highlyCompressible.write(to: src.appendingPathComponent("zeros_like.bin"))
        try repeatedText.write(to: src.appendingPathComponent("corpus.txt"))
        try randomBinary.write(to: src.appendingPathComponent("random.bin"))
        try emptyFile.write(to: src.appendingPathComponent("empty.txt"))

        let zipURL = root.appendingPathComponent("deflated.zip")
        try runZip(arguments: ["-9", "-q", "-r", zipURL.path, "."], in: src)

        try ZipExtractor.extract(zipURL: zipURL, to: dst)

        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("zeros_like.bin")), highlyCompressible)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("corpus.txt")), repeatedText)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("random.bin")), randomBinary)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("empty.txt")), emptyFile)
    }

    func testExtractsNestedMLPackageDirectoryTree() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)

        let weightsDir = src.appendingPathComponent("Tagger.mlpackage/Data/com.apple.CoreML/weights", isDirectory: true)
        let emptyNestedDir = src.appendingPathComponent("Tagger.mlpackage/Metadata/EmptyDir", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyNestedDir, withIntermediateDirectories: true)

        let runtimeJSON = Data("{\"version\":1,\"maxSeqLen\":512}\n".utf8)
        let tokenizerJSON = Data("{\"model\":{\"vocab\":{\"[CLS]\":101,\"[SEP]\":102}}}\n".utf8)
        let manifestJSON = Data("{\"fileFormatVersion\":\"1.0.0\"}\n".utf8)
        let modelProto = Data((0..<8192).map { UInt8(($0 * 17 + 3) % 251) })
        let weightBlob = Data((0..<16384).map { UInt8(($0 * 31 + 7) % 256) })

        try runtimeJSON.write(to: src.appendingPathComponent("runtime.json"))
        try tokenizerJSON.write(to: src.appendingPathComponent("tokenizer.json"))
        try manifestJSON.write(to: src.appendingPathComponent("Tagger.mlpackage/Manifest.json"))
        try modelProto.write(to: src.appendingPathComponent("Tagger.mlpackage/Data/com.apple.CoreML/model.mlmodel"))
        try weightBlob.write(to: weightsDir.appendingPathComponent("weight.bin"))

        let zipURL = root.appendingPathComponent("tagger-bundle.zip")
        try runZip(arguments: ["-q", "-r", zipURL.path, "."], in: src)

        try ZipExtractor.extract(zipURL: zipURL, to: dst)

        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("runtime.json")), runtimeJSON)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("tokenizer.json")), tokenizerJSON)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("Tagger.mlpackage/Manifest.json")), manifestJSON)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("Tagger.mlpackage/Data/com.apple.CoreML/model.mlmodel")), modelProto)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("Tagger.mlpackage/Data/com.apple.CoreML/weights/weight.bin")), weightBlob)

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.appendingPathComponent("Tagger.mlpackage/Metadata/EmptyDir").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }
    #endif

    func testRejectsPathTraversalEntries() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let dst = root.appendingPathComponent("extract-here", isDirectory: true)

        for evilPath in ["../escape.txt", "nested/../../escape.txt", "/etc/passwd", "a\\..\\escape.txt"] {
            let zipURL = root.appendingPathComponent("evil-\(UUID().uuidString).zip")
            try buildSyntheticStoredZip(entries: [(name: evilPath, payload: Data("pwned".utf8))]).write(to: zipURL)

            XCTAssertThrowsError(try ZipExtractor.extract(zipURL: zipURL, to: dst), "Expected unsafe path rejection for \(evilPath)") { error in
                guard case ZipExtractorError.unsafePath = error else {
                    XCTFail("Expected ZipExtractorError.unsafePath for \(evilPath), got \(error)")
                    return
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
        }
    }

    func testRejectsCorruptedCRC32() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        let zipURL = root.appendingPathComponent("bad-crc.zip")

        try buildSyntheticStoredZip(
            entries: [(name: "model.bin", payload: Data("good-payload".utf8))],
            overrideCRC: 0xDEAD_BEEF
        ).write(to: zipURL)

        XCTAssertThrowsError(try ZipExtractor.extract(zipURL: zipURL, to: dst)) { error in
            guard case ZipExtractorError.checksumMismatch = error else {
                XCTFail("Expected ZipExtractorError.checksumMismatch, got \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("model.bin").path))
    }

    func testRejectsInvalidAndTruncatedArchive() throws {
        let root = try makeTempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        let bogusURL = root.appendingPathComponent("not-a-zip.zip")
        try Data("<html>404 Not Found</html>".utf8).write(to: bogusURL)

        XCTAssertThrowsError(try ZipExtractor.extract(zipURL: bogusURL, to: dst)) { error in
            guard case ZipExtractorError.invalidArchive = error else {
                XCTFail("Expected ZipExtractorError.invalidArchive, got \(error)")
                return
            }
        }
    }

    func testPlatformModelSupportMetadata() {
        #if os(macOS)
        for model in SpeechModel.allCases {
            XCTAssertTrue(model.isSupportedOnCurrentPlatform)
        }
        for model in CleanupModel.allCases {
            XCTAssertTrue(model.isSupportedOnCurrentPlatform)
        }
        #else
        XCTAssertTrue(SpeechModel.parakeetV3.isSupportedOnCurrentPlatform)
        XCTAssertTrue(SpeechModel.parakeetV2.isSupportedOnCurrentPlatform)
        XCTAssertTrue(SpeechModel.parakeetUltra.isSupportedOnCurrentPlatform)
        XCTAssertTrue(SpeechModel.cohereTranscribe2Nano.isSupportedOnCurrentPlatform)
        XCTAssertFalse(SpeechModel.cohereTranscribe2.isSupportedOnCurrentPlatform)
        XCTAssertTrue(CleanupModel.corvanibTagger68M.isSupportedOnCurrentPlatform)
        XCTAssertTrue(CleanupModel.corvanibTagger32M.isSupportedOnCurrentPlatform)
        XCTAssertFalse(CleanupModel.corvanibClean1_7B.isSupportedOnCurrentPlatform)
        XCTAssertFalse(CleanupModel.custom.isSupportedOnCurrentPlatform)
        #endif
    }

    // MARK: - Synthetic ZIP Builder

    private func buildSyntheticStoredZip(
        entries: [(name: String, payload: Data)],
        overrideCRC: UInt32? = nil
    ) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localHeaderOffset = UInt32(archive.count)
            let computedCRC: UInt32 = entry.payload.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(truncatingIfNeeded: zlib.crc32(0, base, uInt(raw.count)))
            }
            let crc = overrideCRC ?? computedCRC
            let size = UInt32(entry.payload.count)

            // Local file header
            appendUInt32(&archive, 0x0403_4b50)
            appendUInt16(&archive, 20) // version needed
            appendUInt16(&archive, 0x0800) // UTF-8 flag
            appendUInt16(&archive, 0) // stored
            appendUInt16(&archive, 0) // mod time
            appendUInt16(&archive, 0) // mod date
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, UInt16(nameData.count))
            appendUInt16(&archive, 0) // extra length
            archive.append(nameData)
            archive.append(entry.payload)

            // Central directory header
            appendUInt32(&centralDirectory, 0x0201_4b50)
            appendUInt16(&centralDirectory, 0x0314) // Unix, version 2.0
            appendUInt16(&centralDirectory, 20) // version needed
            appendUInt16(&centralDirectory, 0x0800) // UTF-8 flag
            appendUInt16(&centralDirectory, 0) // stored
            appendUInt16(&centralDirectory, 0) // mod time
            appendUInt16(&centralDirectory, 0) // mod date
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, size)
            appendUInt32(&centralDirectory, size)
            appendUInt16(&centralDirectory, UInt16(nameData.count))
            appendUInt16(&centralDirectory, 0) // extra
            appendUInt16(&centralDirectory, 0) // comment
            appendUInt16(&centralDirectory, 0) // disk start
            appendUInt16(&centralDirectory, 0) // internal attrs
            appendUInt32(&centralDirectory, 0) // external attrs
            appendUInt32(&centralDirectory, localHeaderOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory
        appendUInt32(&archive, 0x0605_4b50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0)

        return archive
    }

    private func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
