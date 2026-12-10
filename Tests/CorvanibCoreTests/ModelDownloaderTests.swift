import CryptoKit
import XCTest
@testable import CorvanibCore

final class ModelDownloaderTests: XCTestCase {
    private let source = URL(string: "https://example.com/model.gguf")!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    // MARK: Success

    func testDownloadWritesTheFileAndReportsProgress() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let body = ggufBody(4096)
        StubURLProtocol.handler = { _ in .init(status: 200, body: body) }
        let progress = ProgressRecorder()
        let downloader = ModelDownloader(configuration: .stubbed, expectedBytes: Int64(body.count))

        try await downloader.download(from: source, to: destination, expectedSHA256: sha256(body), progress: { progress.record($0) })

        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ModelDownloader.partURL(for: destination).path), "the .part file is moved into place")
        XCTAssertEqual(progress.values.last, 1)
        XCTAssertTrue(progress.values.allSatisfy { (0...1).contains($0) })
        XCTAssertNil(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "Range"), "a fresh download asks for the whole file")
    }

    func testANonGGUFBodyIsRejectedAndDeleted() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        StubURLProtocol.handler = { _ in .init(status: 200, body: Data("<html>not a model</html>".utf8)) }

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)) { error in
            XCTAssertTrue(error.localizedDescription.contains("not a GGUF"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ModelDownloader.partURL(for: destination).path))
    }

    // MARK: Resume

    func testResumeSendsARangeHeaderAndAppendsToThePartFile() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let head = ggufBody(100), tail = Data(repeating: 2, count: 900)
        try head.write(to: ModelDownloader.partURL(for: destination))
        StubURLProtocol.handler = { _ in .init(status: 206, body: tail) }

        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination, expectedSHA256: sha256(head + tail))

        XCTAssertEqual(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=\(head.count)-")
        XCTAssertEqual(try Data(contentsOf: destination), head + tail)
    }

    func testUnvalidatedPartWithoutChecksumRestartsFromZeroInsteadOfSplicing() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let oldPrefix = ggufBody(100)
        let freshRemote = ggufBody(600)
        // A legacy `.part` with no `.etag` sidecar and no expectedSHA256 must restart from byte 0.
        try oldPrefix.write(to: ModelDownloader.partURL(for: destination))
        StubURLProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Range"), "unvalidated partial without checksum must not send Range")
            return .init(status: 200, body: freshRemote, headers: ["Content-Length": String(freshRemote.count), "ETag": "\"v2\""])
        }

        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), freshRemote)
    }

    func testMismatchedContentRangeStartIsRejectedInsteadOfSplicing() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let part = ModelDownloader.partURL(for: destination)
        let head = ggufBody(100)
        try head.write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        // Local offset is 104, but server responds with an overlapping range starting at byte 50.
        StubURLProtocol.handler = { _ in
            .init(status: 206, body: Data(repeating: 2, count: 450), headers: ["Content-Range": "bytes 50-499/500"])
        }

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)) { error in
            XCTAssertTrue(error.localizedDescription.contains("byte range"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testServerIgnoringTheRangeHeaderRestartsFromZero() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let body = ggufBody(900)
        let part = ModelDownloader.partURL(for: destination)
        try ggufBody(100).write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        StubURLProtocol.handler = { _ in .init(status: 200, body: body) }

        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), body, "a 200 body replaces the .part file instead of being appended to it")
    }

    func testA416ResponseRestartsTheDownloadFromZero() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let body = ggufBody(900)
        let part = ModelDownloader.partURL(for: destination)
        try Data(repeating: 9, count: 5000).write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        StubURLProtocol.handler = { request in
            request.value(forHTTPHeaderField: "Range") == nil ? .init(status: 200, body: body) : .init(status: 416, body: Data())
        }

        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)

        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertEqual(try Data(contentsOf: destination), body)
    }

    func testResumeSendsIfRangeFromStoredETagAndRestartsOnMismatch() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let part = ModelDownloader.partURL(for: destination)
        let etag = ModelDownloader.etagURL(for: part)
        let head = ggufBody(100), tail = Data(repeating: 2, count: 400)
        try head.write(to: part)
        try "\"v1\"".write(to: etag, atomically: true, encoding: .utf8)
        let total = head.count + tail.count
        // Server sees the matching ETag and serves 206.
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"v1\"")
            return .init(status: 206, body: tail, headers: ["Content-Range": "bytes \(head.count)-\(total - 1)/\(total)", "ETag": "\"v1\""])
        }
        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), head + tail)
        XCTAssertFalse(FileManager.default.fileExists(atPath: etag.path), "etag sidecar is cleaned up after download")

        // Mismatch: server returns 200 with a fresh body and new ETag.
        try FileManager.default.removeItem(at: destination)
        try head.write(to: part)
        try "\"old\"".write(to: etag, atomically: true, encoding: .utf8)
        let replacement = ggufBody(600)
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"old\"")
            return .init(status: 200, body: replacement, headers: ["Content-Length": String(replacement.count), "ETag": "\"new\""])
        }
        try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: etag.path))
    }

    // MARK: Partial content

    func testA206ResumeTakesTheTotalFromContentRange() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let head = ggufBody(100), tail = Data(repeating: 2, count: 400)
        let part = ModelDownloader.partURL(for: destination)
        try head.write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        // No Content-Length, so the total can only come from Content-Range.
        let total = head.count + tail.count
        StubURLProtocol.handler = { _ in
            .init(status: 206, body: tail, headers: ["Content-Range": "bytes \(head.count)-\(total - 1)/\(total)"])
        }
        let progress = ProgressRecorder()

        try await ModelDownloader(configuration: .stubbed, expectedBytes: 99_999).download(from: source, to: destination, progress: { progress.record($0) })

        XCTAssertEqual(try Data(contentsOf: destination), head + tail)
        XCTAssertEqual(progress.values.last, 1)
        XCTAssertEqual(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=\(head.count)-")
    }

    func testA206WithoutContentLengthDoesNotReportCompleteAtOnce() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let head = ggufBody(100), partial = Data(repeating: 2, count: 200)
        let part = ModelDownloader.partURL(for: destination)
        try head.write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        // Only part of the remaining range arrives. With the total from Content-Range (500) progress is
        // received/500 and the download fails as incomplete; a total of received + 0 would "complete" at once.
        StubURLProtocol.handler = { _ in .init(status: 206, body: partial, headers: ["Content-Range": "bytes \(head.count)-499/500"]) }
        let progress = ProgressRecorder()

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed, expectedBytes: 99_999).download(from: source, to: destination, progress: { progress.record($0) })) { error in
            XCTAssertTrue(error.localizedDescription.contains("stopped before the whole file"), error.localizedDescription)
        }

        XCTAssertEqual(progress.values.last, Double(head.count + partial.count) / 500, "the total is 500 from Content-Range, not received + 0")
        XCTAssertTrue(progress.values.allSatisfy { $0 < 1 }, "progress must not jump to 100% before the file is complete")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testA206WithoutContentRangeOrLengthFallsBackToExpectedBytes() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let head = ggufBody(100), partial = Data(repeating: 2, count: 200)
        let part = ModelDownloader.partURL(for: destination)
        try head.write(to: part)
        try "\"v1\"".write(to: ModelDownloader.etagURL(for: part), atomically: true, encoding: .utf8)
        // Neither Content-Range nor Content-Length: the caller's expected size is the total.
        StubURLProtocol.handler = { _ in .init(status: 206, body: partial, headers: [:]) }
        let progress = ProgressRecorder()

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed, expectedBytes: 500).download(from: source, to: destination, progress: { progress.record($0) })) { error in
            XCTAssertTrue(error.localizedDescription.contains("stopped before the whole file"), error.localizedDescription)
        }

        XCTAssertEqual(progress.values.last, Double(head.count + partial.count) / 500, "the total is the expected 500 bytes")
        XCTAssertTrue(progress.values.allSatisfy { $0 < 1 })
    }

    // MARK: Failures

    func testChecksumMismatchDeletesTheFileAndThrows() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        StubURLProtocol.handler = { _ in .init(status: 200, body: self.ggufBody(64)) }

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination, expectedSHA256: String(repeating: "0", count: 64))) { error in
            XCTAssertTrue(error.localizedDescription.contains("integrity"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ModelDownloader.partURL(for: destination).path))
    }

    func testHTTPErrorThrowsAndWritesNothing() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        StubURLProtocol.handler = { _ in .init(status: 404, body: Data("not found".utf8)) }

        await XCTAssertThrowsErrorAsync(try await ModelDownloader(configuration: .stubbed).download(from: source, to: destination)) { error in
            XCTAssertTrue(error.localizedDescription.contains("404"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Cancellation

    func testCancellationKeepsThePartFileForResume() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("model.gguf")
        let part = ModelDownloader.partURL(for: destination)
        let delivered = expectation(description: "body delivered")
        StubURLProtocol.handler = { _ in .init(status: 200, body: self.ggufBody(1 << 20), finishes: false) }
        StubURLProtocol.onBodyDelivered = { delivered.fulfill() }

        let task = Task { try await ModelDownloader(configuration: .stubbed).download(from: self.source, to: destination) }
        await fulfillment(of: [delivered], timeout: 5)
        for _ in 0..<200 where fileSize(part) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        task.cancel()
        do {
            try await task.value
            XCTFail("a cancelled download must not report success")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        XCTAssertGreaterThan(fileSize(part), 0, "the bytes received before cancelling are kept for the next attempt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Storage

    func testStalePartFilesAreRemovedAndFreshOnesKept() throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let stale = folder.appendingPathComponent("old.gguf.part"), fresh = folder.appendingPathComponent("new.gguf.part")
        try Data("x".utf8).write(to: stale)
        try Data("x".utf8).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 24 * 60 * 60)], ofItemAtPath: stale.path)

        XCTAssertEqual(ModelStorage.removeStalePartials(in: folder), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testBuiltInModelsArePinnedToACommitAndChecksum() {
        for model in CleanupModel.builtIn {
            guard let revision = model.revision, let checksum = model.sha256 else { return XCTFail("\(model) is not pinned") }
            XCTAssertEqual(revision.count, 40, "\(model) revision is a commit sha")
            XCTAssertEqual(checksum.count, 64, "\(model) checksum is a SHA-256")
            XCTAssertTrue(model.downloadURL.absoluteString.contains("/resolve/\(revision)/"), model.downloadURL.absoluteString)
            if model.isTagger {
                XCTAssertTrue(model.downloadURL.lastPathComponent.hasSuffix(".zip"), model.downloadURL.absoluteString)
                XCTAssertFalse(model.fileName.isEmpty)
            } else {
                XCTAssertTrue(model.downloadURL.lastPathComponent.hasSuffix(".gguf"), model.downloadURL.absoluteString)
                XCTAssertTrue(model.fileName.hasSuffix(".gguf"), model.fileName)
            }
        }
        XCTAssertEqual(Set(CleanupModel.builtIn.map(\.fileName)).count, CleanupModel.builtIn.count)
        XCTAssertEqual(Set(CleanupModel.builtIn.map(\.downloadURL)).count, CleanupModel.builtIn.count)
        XCTAssertNil(CleanupModel.custom.revision)
        XCTAssertNil(CleanupModel.custom.sha256)
    }

    // MARK: Protocol plumbing

    func testTheTwoPrepareMethodsForwardToEachOther() async throws {
        let progressOnly = ProgressOnlyTidier(counter: CallCounter())
        try await (progressOnly as any TextTidying).prepare()
        XCTAssertEqual(progressOnly.counter.count, 1, "prepare() reaches a tidier that only implements the progress variant")

        let plainOnly = PlainOnlyTidier(counter: CallCounter())
        try await (plainOnly as any TextTidying).prepare(progress: { _ in })
        XCTAssertEqual(plainOnly.counter.count, 1, "prepare(progress:) reaches a tidier that only implements prepare()")
    }

    // MARK: Helpers

    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func ggufBody(_ count: Int) -> Data { Data("GGUF".utf8) + Data(repeating: 7, count: count) }
    private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    /// `URL.resourceValues` caches, so a poll on the same URL would never see the file grow.
    private func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}

private func XCTAssertThrowsErrorAsync(_ expression: @autoclosure () async throws -> some Any, file: StaticString = #filePath, line: UInt = #line, _ handler: (Error) -> Void) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return storage }
    func record(_ value: Double) { lock.lock(); storage.append(value); lock.unlock() }
}

private final class CallCounter: @unchecked Sendable { var count = 0 }

private struct ProgressOnlyTidier: TextTidying {
    let counter: CallCounter
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws { counter.count += 1; progress(1) }
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
}

private struct PlainOnlyTidier: TextTidying {
    let counter: CallCounter
    func prepare() async throws { counter.count += 1 }
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String { text }
}

/// Answers every request from a closure, so a test can script a 206, a 416 followed by a 200, or a body that never ends.
final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status = 200
        var body = Data()
        /// false leaves the transfer open, so a test can cancel it mid-flight.
        var finishes = true
        /// Response headers; when set, they replace the default Content-Length, so a test can omit it.
        var headers: [String: String]?
    }
    static var handler: (URLRequest) -> Stub = { _ in Stub() }
    static var requests: [URLRequest] = []
    static var onBodyDelivered: (() -> Void)?

    static func reset() {
        handler = { _ in Stub() }
        requests = []
        onBodyDelivered = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        StubURLProtocol.requests.append(request)
        let stub = StubURLProtocol.handler(request)
        let fields = stub.headers ?? ["Content-Length": String(stub.body.count)]
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
            StubURLProtocol.onBodyDelivered?()
        }
        if stub.finishes { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

extension URLSessionConfiguration {
    static var stubbed: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }
}
