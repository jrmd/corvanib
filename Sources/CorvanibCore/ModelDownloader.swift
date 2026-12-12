import CryptoKit
import Foundation

/// Downloads a model file to disk with progress, resume, cancellation and integrity checks.
///
/// Bytes are written to a `.part` file next to the destination, so an interrupted download resumes with an HTTP
/// `Range` request instead of starting over. The finished file is verified (optional SHA-256, then the GGUF magic)
/// and only then moved into place, so a truncated or corrupt file never appears at the destination.
public final class ModelDownloader: @unchecked Sendable {
    /// Called with the fraction of the file downloaded so far, from 0 to 1.
    public typealias ProgressHandler = @Sendable (Double) -> Void

    /// The `.part` file a download of `destination` is written to.
    public static func partURL(for destination: URL) -> URL { destination.appendingPathExtension("part") }

    /// The sidecar storing the server's `ETag` or `Last-Modified` validator for a `.part` file, used with `If-Range`.
    public static func etagURL(for partURL: URL) -> URL { partURL.appendingPathExtension("etag") }

    private let fileManager: FileManager
    /// The size the caller expects, used for progress when the server sends no `Content-Length`.
    private let expectedBytes: Int64?
    private let delegate: DownloadDelegate
    private let session: URLSession

    /// `configuration` is injectable so tests can stub the network with a `URLProtocol`.
    public init(configuration: URLSessionConfiguration = .default, expectedBytes: Int64? = nil, fileManager: FileManager = .default) {
        let delegate = DownloadDelegate()
        self.fileManager = fileManager
        self.expectedBytes = expectedBytes
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// Downloads `url` to `destination`, resuming a `.part` file left by an earlier attempt when the server allows it.
    /// Cancelling the calling task stops the transfer and keeps the `.part` file for the next attempt.
    /// - Parameter expectedSHA256: when set, the finished file must hash to this value or it is deleted and the
    ///   download fails.
    public func download(from url: URL, to destination: URL, expectedSHA256: String? = nil, progress: ProgressHandler? = nil) async throws {
        defer { session.finishTasksAndInvalidate() }
        try Task.checkCancellation()
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = Self.partURL(for: destination)
        let etagURL = Self.etagURL(for: partURL)
        let hasTrustedDigest = !(expectedSHA256 ?? "").isEmpty
        DiagnosticLog.log(.models, "download begin (resuming from \(fileSize(partURL) / 1_048_576) MB)")
        do {
            try await transfer(from: url, to: partURL, etagURL: etagURL, hasTrustedDigest: hasTrustedDigest, progress: progress, mayRestart: true)
            try verify(partURL, etagURL: etagURL, expectedSHA256: expectedSHA256, name: destination.lastPathComponent)
        } catch { DiagnosticLog.log(.models, "download failed: \(DiagnosticLog.describe(error))"); throw error }
        try? fileManager.removeItem(at: etagURL)
        if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
        try fileManager.moveItem(at: partURL, to: destination)
        DiagnosticLog.log(.models, "download complete and verified")
    }

    private func transfer(from url: URL, to partURL: URL, etagURL: URL, hasTrustedDigest: Bool, progress: ProgressHandler?, mayRestart: Bool) async throws {
        var offset = fileSize(partURL)
        let validator = offset > 0 ? readValidator(at: etagURL) : nil
        // Without a trusted digest, never resume an unvalidated partial file: a changed remote file would silently splice.
        let canResume = offset > 0 && (hasTrustedDigest || validator != nil)
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let handle: FileHandle
        if canResume, let existing = try? FileHandle(forWritingTo: partURL) {
            handle = existing
            _ = try? handle.seekToEnd()
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            if let validator {
                // Only resume if the server's file still matches the partial download; otherwise the server replies 200.
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
        } else {
            offset = 0
            try? fileManager.removeItem(at: partURL)
            try? fileManager.removeItem(at: etagURL)
            fileManager.createFile(atPath: partURL.path, contents: nil)
            guard let created = try? FileHandle(forWritingTo: partURL) else { throw CoreError.message("Could not write to \(partURL.path).") }
            handle = created
        }
        defer { try? handle.close() }
        let download = Download(handle: handle, etagURL: etagURL, progress: progress, expectedBytes: expectedBytes, received: offset)
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                download.setContinuation(continuation)
                delegate.register(download, for: task)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        let outcome = download.snapshot()
        if outcome.statusCode == 416, mayRestart {
            // The `.part` file is already as large as the file on the server, so start over from zero.
            try? fileManager.removeItem(at: partURL)
            try? fileManager.removeItem(at: etagURL)
            return try await transfer(from: url, to: partURL, etagURL: etagURL, hasTrustedDigest: hasTrustedDigest, progress: progress, mayRestart: false)
        }
        if let total = outcome.total, outcome.received != total {
            throw CoreError.message("The download stopped before the whole file arrived. Try again to resume it.")
        }
    }

    private func readValidator(at url: URL) -> String? {
        guard let value = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private func verify(_ url: URL, etagURL: URL, expectedSHA256: String?, name: String) throws {
        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
            guard let actual = try? Self.sha256(of: url), actual == expected else {
                try? fileManager.removeItem(at: url)
                try? fileManager.removeItem(at: etagURL)
                throw CoreError.message("\(name) failed its integrity check, so it was deleted. Try downloading it again.")
            }
        }
        guard Self.isGGUF(url) else {
            try? fileManager.removeItem(at: url)
            try? fileManager.removeItem(at: etagURL)
            throw CoreError.message("\(name) is not a GGUF model file.")
        }
    }

    /// Downloads a `.zip` bundle (such as a Core ML tagger archive), verifies SHA-256 and ZIP magic,
    /// extracts it to a staging folder with `/usr/bin/ditto`, and moves it atomically to `destinationDirectory`.
    public func downloadZipBundle(from url: URL, to destinationDirectory: URL, expectedSHA256: String? = nil, progress: ProgressHandler? = nil) async throws {
        defer { session.finishTasksAndInvalidate() }
        try Task.checkCancellation()
        let parent = destinationDirectory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let zipDest = parent.appendingPathComponent(destinationDirectory.lastPathComponent + ".zip")
        let partURL = Self.partURL(for: zipDest)
        let etagURL = Self.etagURL(for: partURL)
        let hasTrustedDigest = !(expectedSHA256 ?? "").isEmpty
        DiagnosticLog.log(.models, "zip download begin (resuming from \(fileSize(partURL) / 1_048_576) MB)")
        do {
            try await transfer(from: url, to: partURL, etagURL: etagURL, hasTrustedDigest: hasTrustedDigest, progress: progress, mayRestart: true)
            try verifyZip(partURL, etagURL: etagURL, expectedSHA256: expectedSHA256, name: zipDest.lastPathComponent)
        } catch { DiagnosticLog.log(.models, "zip download failed: \(DiagnosticLog.describe(error))"); throw error }
        try? fileManager.removeItem(at: etagURL)

        let staging = parent.appendingPathComponent(".\(destinationDirectory.lastPathComponent)-staging-\(UUID().uuidString)")
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: staging)
            try? fileManager.removeItem(at: partURL)
        }
        try extractZip(partURL, to: staging)
        if fileManager.fileExists(atPath: destinationDirectory.path) {
            try fileManager.removeItem(at: destinationDirectory)
        }
        try fileManager.moveItem(at: staging, to: destinationDirectory)
        DiagnosticLog.log(.models, "zip bundle installed at \(destinationDirectory.lastPathComponent)")
    }

    private func verifyZip(_ url: URL, etagURL: URL, expectedSHA256: String?, name: String) throws {
        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
            guard let actual = try? Self.sha256(of: url), actual == expected else {
                try? fileManager.removeItem(at: url)
                try? fileManager.removeItem(at: etagURL)
                throw CoreError.message("\(name) failed its integrity check, so it was deleted. Try downloading it again.")
            }
        }
        guard Self.isZip(url) else {
            try? fileManager.removeItem(at: url)
            try? fileManager.removeItem(at: etagURL)
            throw CoreError.message("\(name) is not a valid zip archive.")
        }
    }

    private func extractZip(_ zipURL: URL, to destination: URL) throws {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, destination.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "unknown error"
            throw CoreError.message("Could not extract clean-up bundle: \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        #else
        do {
            try ZipExtractor.extract(zipURL: zipURL, to: destination, fileManager: fileManager)
        } catch {
            throw CoreError.message("Could not extract clean-up bundle: \(error.localizedDescription)")
        }
        #endif
    }

    /// Streams the file through SHA-256 in 1 MB chunks, so a 1 GB model never has to fit in memory.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// GGUF files start with the ASCII magic "GGUF"; this catches an HTML error page saved in its place.
    static func isGGUF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("GGUF".utf8)
    }

    /// ZIP files start with PK\x03\x04.
    static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0x50, 0x4B, 0x03, 0x04])
    }

    /// `URL.resourceValues` caches, which would report a stale size after the `.part` file is deleted.
    private func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// One in-flight transfer: the file it appends to, how far it has got, and the continuation waiting for it to end.
private final class Download: @unchecked Sendable {
    let handle: FileHandle
    let etagURL: URL
    let progress: ModelDownloader.ProgressHandler?
    let expectedBytes: Int64?
    private let lock = NSLock()
    private var received: Int64
    private var total: Int64?
    private var statusCode: Int?
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(handle: FileHandle, etagURL: URL, progress: ModelDownloader.ProgressHandler?, expectedBytes: Int64?, received: Int64) {
        self.handle = handle
        self.etagURL = etagURL
        self.progress = progress
        self.expectedBytes = expectedBytes
        self.received = received
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func setStatus(_ code: Int) { lock.withLock { statusCode = code } }
    func setFailure(_ error: Error) { lock.withLock { failure = error } }

    func configureResponse(statusCode: Int, total: Int64?, resetReceived: Bool = false) {
        lock.withLock {
            self.statusCode = statusCode
            if resetReceived { self.received = 0 }
            self.total = total
        }
    }

    func currentReceived() -> Int64 { lock.withLock { received } }

    func recordReceived(_ count: Int64) {
        let fraction: Double? = lock.withLock {
            received += count
            guard let total, total > 0 else { return nil }
            return min(max(Double(received) / Double(total), 0), 1)
        }
        if let fraction { progress?(fraction) }
    }

    func snapshot() -> (statusCode: Int?, received: Int64, total: Int64?) {
        lock.withLock { (statusCode, received, total) }
    }

    func finish(with error: Error?) {
        let (continuation, failure) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
            let c = self.continuation
            self.continuation = nil
            return (c, self.failure)
        }
        if let failure { continuation?.resume(throwing: failure) }
        else if let error {
            if (error as? URLError)?.code == .cancelled { continuation?.resume(throwing: CancellationError()) }
            else { continuation?.resume(throwing: error) }
        } else {
            continuation?.resume()
        }
    }
}

/// Writes the response body straight to the `.part` file, so a cancelled transfer keeps what it already received.
private final class DownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var downloads: [Int: Download] = [:]

    /// Parses a `Content-Range` header (`bytes 100-199/500` -> start 100, total 500; `*` total -> nil).
    private static func contentRange(_ response: HTTPURLResponse) -> (start: Int64, total: Int64?)? {
        guard let header = response.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespaces),
              header.lowercased().hasPrefix("bytes "),
              let slash = header.lastIndex(of: "/") else { return nil }
        let rangePart = header[header.index(header.startIndex, offsetBy: 6)..<slash].trimmingCharacters(in: .whitespaces)
        let totalPart = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard let dash = rangePart.firstIndex(of: "-"),
              let start = Int64(rangePart[..<dash]), start >= 0 else { return nil }
        let total: Int64? = totalPart == "*" ? nil : Int64(totalPart)
        if totalPart != "*", total == nil { return nil }
        return (start, total)
    }

    /// A strong `ETag` or `Last-Modified` header suitable for `If-Range` (weak ETags are rejected by RFC 9110).
    private static func validator(from response: HTTPURLResponse) -> String? {
        if let etag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces),
           !etag.isEmpty, !etag.hasPrefix("W/") {
            return etag
        }
        if let modified = response.value(forHTTPHeaderField: "Last-Modified")?.trimmingCharacters(in: .whitespaces),
           !modified.isEmpty {
            return modified
        }
        return nil
    }

    private static func storeValidator(_ response: HTTPURLResponse, at url: URL, overwrite: Bool) {
        if let value = validator(from: response) {
            if overwrite || !FileManager.default.fileExists(atPath: url.path) {
                try? value.write(to: url, atomically: true, encoding: .utf8)
            }
        } else if overwrite {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func register(_ download: Download, for task: URLSessionTask) {
        lock.lock(); downloads[task.taskIdentifier] = download; lock.unlock()
    }
    private func download(for task: URLSessionTask) -> Download? {
        lock.lock(); defer { lock.unlock() }
        return downloads[task.taskIdentifier]
    }
    private func take(_ task: URLSessionTask) -> Download? {
        lock.lock(); defer { lock.unlock() }
        return downloads.removeValue(forKey: task.taskIdentifier)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let download = download(for: dataTask) else { return completionHandler(.cancel) }
        guard let http = response as? HTTPURLResponse else {
            download.setFailure(CoreError.message("The server sent an unexpected response."))
            return completionHandler(.cancel)
        }
        switch http.statusCode {
        case 206:
            // Verify that a server-supplied Content-Range actually starts where our `.part` file ends so overlapping
            // bytes are never appended into a corrupt file.
            let expectedOffset = download.currentReceived()
            let parsedRange = Self.contentRange(http)
            if http.value(forHTTPHeaderField: "Content-Range") != nil {
                guard let parsedRange, parsedRange.start == expectedOffset else {
                    download.setStatus(206)
                    download.setFailure(CoreError.message("The server sent an unexpected byte range."))
                    return completionHandler(.cancel)
                }
            }
            // With an unknown Content-Length, `received + 0` would make the total what is already on disk and
            // progress would jump to 100% at once; the real total is in Content-Range ("bytes 100-199/500").
            let total: Int64?
            if let rangeTotal = parsedRange?.total { total = rangeTotal }
            else if response.expectedContentLength >= 0 { total = expectedOffset + response.expectedContentLength }
            else { total = download.expectedBytes }
            download.configureResponse(statusCode: 206, total: total)
            Self.storeValidator(http, at: download.etagURL, overwrite: false)
        case 200:
            // The server ignored the Range header (or If-Range failed), so the body is the whole file: start again.
            try? download.handle.truncate(atOffset: 0)
            try? download.handle.seek(toOffset: 0)
            let total = response.expectedContentLength > 0 ? response.expectedContentLength : download.expectedBytes
            download.configureResponse(statusCode: 200, total: total, resetReceived: true)
            Self.storeValidator(http, at: download.etagURL, overwrite: true)
        case 416:
            download.setStatus(416) // the caller restarts from zero
        case 200..<300:
            let total = response.expectedContentLength > 0 ? response.expectedContentLength : download.expectedBytes
            download.configureResponse(statusCode: http.statusCode, total: total)
        default:
            download.setStatus(http.statusCode)
            download.setFailure(CoreError.message("The server returned an error (\(http.statusCode))."))
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let download = download(for: dataTask) else { return }
        do { try download.handle.write(contentsOf: data) } catch {
            download.setFailure(CoreError.message("Could not write the download to disk."))
            return dataTask.cancel()
        }
        download.recordReceived(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let download = take(task) else { return }
        download.finish(with: error)
    }
}
