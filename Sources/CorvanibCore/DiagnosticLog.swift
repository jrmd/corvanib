import Foundation
import Darwin

/// A local diagnostic log for working out why Corvanib crashed on someone else's Mac.
///
/// Nothing here is ever sent anywhere: the user exports it and sends it themselves. It records what the app was
/// doing (states, durations, audio formats, counts, memory), never what was said or typed: no audio, no
/// transcript, no clipboard, no device or app names. Anything that could carry a name (error text, paths) goes
/// through `Scrubber` first.
///
/// Each line is written to the file as soon as it is logged, so the last lines before a crash are on disk. A
/// marker file lives for the length of a session; if it is still there at the next launch, the previous run
/// ended without a clean quit.
public final class DiagnosticLog: @unchecked Sendable {
    public enum Category: String { case app, settings, models, audio, pipeline, cleanup, insert, hotkey, meeting, crash }

    public static let shared = DiagnosticLog()
    /// A log that has not begun a session ignores everything, so tests and previews never touch the real file.
    public static func log(_ category: Category, _ message: @autoclosure () -> String) { shared.log(category, message()) }

    private let lock = NSLock()
    private let maxBytes: Int
    private var fd: Int32 = -1
    private var written = 0
    private var directory: URL?
    private var processName = ""
    private var bundleID = ""
    private var build = ""
    private var scrubber = Scrubber.current
    private var header: [String] = []
    private let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public init(maxBytes: Int = 1_000_000) { self.maxBytes = maxBytes }

    public var logURL: URL? { lock.withLock { directory?.appendingPathComponent("corvanib.log") } }
    public var previousLogURL: URL? { lock.withLock { directory?.appendingPathComponent("corvanib.previous.log") } }
    private var markerURL: URL? { directory?.appendingPathComponent("session.active") }
    public var isActive: Bool { lock.withLock { fd >= 0 } }

    // MARK: Session

    /// Opens the log and notes whether the last session ended cleanly. `summary` identifies the build in the marker.
    public func beginSession(directory: URL, summary: String, header: [String] = [], processName: String = ProcessInfo.processInfo.processName, bundleID: String = Bundle.main.bundleIdentifier ?? "", build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "", scrubber: Scrubber = .current) {
        lock.lock(); defer { lock.unlock() }
        guard fd < 0 else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.directory = directory
        self.processName = processName
        self.bundleID = bundleID
        self.build = build
        self.scrubber = scrubber
        self.header = header
        let previous = markerURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        openLocked()
        write("app", "---- session start: \(summary) ----")
        for line in header { write("app", line) }
        if let previous {
            write("crash", "previous session did not end cleanly (\(previous.trimmingCharacters(in: .whitespacesAndNewlines))). It crashed, was force-quit or the Mac lost power; the lines above this session show how far it got")
        }
        if let url = markerURL { try? "\(stamp.string(from: Date())) \(summary)".write(to: url, atomically: true, encoding: .utf8) }
    }

    /// Marks the session as having quit normally and stops logging.
    public func endSession() {
        lock.lock(); defer { lock.unlock() }
        guard directory != nil else { return }
        write("app", "---- session end (clean quit) ----")
        if let url = markerURL { try? FileManager.default.removeItem(at: url) }
        closeLocked()
    }

    // MARK: Writing

    public func log(_ category: Category, _ message: @autoclosure () -> String) {
        lock.lock()
        guard fd >= 0 else { lock.unlock(); return }
        lock.unlock()
        let text = message()
        lock.lock(); defer { lock.unlock() }
        write(category.rawValue, text)
    }

    /// An error as a line of text: its type, then its scrubbed description.
    public static func describe(_ error: Error) -> String {
        if let error = error as? DictationError { return "\(error.kind): \(error.message)" }
        let ns = error as NSError
        return "\(type(of: error)) (\(ns.domain) \(ns.code)): \(error.localizedDescription)"
    }

    private func write(_ category: String, _ message: String) {
        guard fd >= 0 else { return }
        func lineBytes(_ category: String, _ message: String) -> [UInt8] {
            Array("\(stamp.string(from: Date())) [\(category)] \(scrubber.oneLine(message))\n".utf8)
        }
        let line = lineBytes(category, message)
        guard line.count <= maxBytes else { return }
        if written + line.count > maxBytes {
            guard rotateLocked() else { return }
            for entry in ["---- log rotated ----"] + header {
                let bytes = lineBytes("app", entry)
                if written + bytes.count + line.count <= maxBytes { appendLocked(bytes) }
            }
        }
        appendLocked(line)
    }

    private func appendLocked(_ line: [UInt8]) {
        let count = line.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count) }
        if count > 0 { written += count }
    }

    private func openLocked() {
        guard let directory else { return }
        let path = directory.appendingPathComponent("corvanib.log").path
        fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        written = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int) ?? 0
    }

    private func closeLocked() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    /// Keeps the log bounded: the full file becomes "previous" and a new one starts with the session header again.
    private func rotateLocked() -> Bool {
        guard let directory else { return false }
        closeLocked()
        let current = directory.appendingPathComponent("corvanib.log")
        let previous = directory.appendingPathComponent("corvanib.previous.log")
        // Atomic replacement. Leave logging disabled if the full file cannot be rotated.
        guard rename(current.path, previous.path) == 0 else { return false }
        openLocked()
        return fd >= 0
    }

    public func exportReport(crashReportDirectories: [URL] = DiagnosticLog.defaultCrashReportDirectories, now: Date = Date()) -> String {
        let (directory, name, id, build, scrubber) = lock.withLock { (self.directory, processName, bundleID, self.build, self.scrubber) }
        var parts = ["Corvanib diagnostics", "Generated \(now.ISO8601Format())"]
        if let directory {
            for name in ["corvanib.previous.log", "corvanib.log"] {
                if let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) {
                    parts.append("\n==== \(name) ====\n" + scrubber.scrub(text))
                }
            }
        }
        guard !id.isEmpty, !build.isEmpty else { return parts.joined(separator: "\n") }
        var candidates: [(URL, Date)] = []
        for directory in crashReportDirectories {
            let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in urls where url.lastPathComponent.hasPrefix(name + "-") && url.pathExtension == "ips" {
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      now.timeIntervalSince(date) <= 30 * 86_400 else { continue }
                candidates.append((url, date))
            }
        }
        var count = 0
        for (url, date) in candidates.sorted(by: { $0.1 > $1.1 }) {
            guard let summary = Self.crashSummary(url, bundleID: id, build: build) else { continue }
            parts.append("\n==== Crash summary · \(date.ISO8601Format()) · build \(build) ====\n" + scrubber.scrub(summary))
            count += 1
            if count == 3 { break }
        }
        return parts.joined(separator: "\n") + "\n"
    }

    public static var defaultCrashReportDirectories: [URL] {
        #if os(macOS)
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        return [logs, logs.appendingPathComponent("Retired")]
        #else
        return []
        #endif
    }

    /// Apple IPS reports have a one-line JSON header followed by a separate JSON document.
    private static func crashSummary(_ url: URL, bundleID: String, build: String) -> String? {
        typealias Fields = [String: Any]
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16 * 1024 * 1024), let newline = data.firstIndex(of: 10),
              let header = (try? JSONSerialization.jsonObject(with: data[..<newline])) as? Fields,
              header["bundleID"] as? String == bundleID, header["build_version"] as? String == build,
              let report = (try? JSONSerialization.jsonObject(with: data.suffix(from: newline + 1))) as? Fields else { return nil }
        let exception = report["exception"] as? Fields ?? [:]
        let termination = report["termination"] as? Fields ?? [:]
        var lines = ["Exception: " + ["type", "signal"].compactMap { exception[$0] as? String }.joined(separator: " "),
                     "Termination: " + ["namespace", "code", "indicator"].compactMap { termination[$0].map { String(describing: $0) } }.joined(separator: " ")]
        let images = report["usedImages"] as? [Fields] ?? []
        func addFrames(_ label: String, _ frames: [Fields]?) {
            guard let frames, !frames.isEmpty else { return }
            lines.append(label)
            for frame in frames.prefix(64) {
                let index = frame["imageIndex"] as? Int
                let image = index.flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
                let symbol = frame["symbol"] as? String ?? "offset"
                let offset = (frame["symbolLocation"] ?? frame["imageOffset"]) as? Int ?? 0
                lines.append("\(image)  \(symbol) + \(offset)")
            }
        }
        addFrames("Last exception backtrace", report["lastExceptionBacktrace"] as? [Fields])
        let threads = report["threads"] as? [Fields] ?? []
        let fault = (report["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
        let thread = fault ?? threads.first { $0["triggered"] as? Bool == true }
        addFrames("Crashed thread", thread?["frames"] as? [Fields])
        return lines.joined(separator: "\n")
    }
}

// MARK: - Scrubbing

/// Removes what could identify the person from text before it is written: their home folder, account and full name
/// (whole words only, so a user called "max" does not turn "maximum" into nonsense) and email addresses.
public struct Scrubber: Sendable {
    private let home: String
    private let names: NSRegularExpression?
    private static let email = try! NSRegularExpression(pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
    public static let maxLineLength = 400

    public init(home: String, user: String, fullName: String) {
        self.home = home
        let words = ([user] + fullName.split(whereSeparator: \.isWhitespace).map(String.init)).filter { $0.count >= 3 }
        names = words.isEmpty ? nil : try? NSRegularExpression(pattern: "\\b(?:" + Set(words).map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b", options: .caseInsensitive)
    }
    #if os(macOS)
    public static let current = Scrubber(home: NSHomeDirectory(), user: NSUserName(), fullName: NSFullUserName())
    #else
    public static let current = Scrubber(home: NSHomeDirectory(), user: "", fullName: "")
    #endif

    public func scrub(_ text: String) -> String {
        var result = (home.count > 1 && text.contains(home)) ? text.replacingOccurrences(of: home, with: "~") : text
        // Emails first: a name pass would otherwise leave "<user>@example.com" behind.
        if result.contains("@") {
            result = Self.email.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "<email>")
        }
        guard let names else { return result }
        return names.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "<user>")
    }

    /// One scrubbed line: newlines folded away so a message can never forge a second log entry, and a bounded length.
    public func oneLine(_ text: String) -> String {
        var flat = scrub(text)
        if flat.contains("\n") || flat.contains("\r") {
            flat = flat.replacingOccurrences(of: "\r\n", with: " ¶ ")
                .replacingOccurrences(of: "\n", with: " ¶ ")
                .replacingOccurrences(of: "\r", with: " ¶ ")
        }
        return flat.count > Self.maxLineLength ? String(flat.prefix(Self.maxLineLength)) + "…" : flat
    }
}

// MARK: - What the app was running on

extension DiagnosticLog {
    /// Facts about the Mac and the build, with nothing that identifies the owner.
    public static func systemHeader(appSummary: String) -> [String] {
        let info = ProcessInfo.processInfo
        let memoryGB = Double(info.physicalMemory) / 1_073_741_824
        #if os(macOS)
        let osLine = "macOS: \(info.operatingSystemVersionString)"
        let audioLine = "audio: \(AudioDevices.summary())"
        #else
        let osLine = "iOS: \(info.operatingSystemVersionString)"
        let audioLine = "audio: \(MicrophoneInput.currentRouteSummary())"
        #endif
        return [
            "app: \(appSummary)",
            osLine,
            "hardware: \(sysctlString("hw.model") ?? "?") · \(sysctlString("machdep.cpu.brand_string") ?? "?") · \(info.processorCount) cores · \(String(format: "%.0f", memoryGB)) GB",
            "low power mode: \(info.isLowPowerModeEnabled) · thermal: \(info.thermalState.label)",
            audioLine,
        ]
    }

    /// The process's memory footprint, which is what the system judges when it kills an app for using too much.
    public static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? "mem=\(info.phys_footprint / 1_048_576)MB" : "mem=?"
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

private extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
