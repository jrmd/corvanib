import XCTest
@testable import CorvanibCore

final class DiagnosticLogTests: XCTestCase {
    private var directory: URL!
    private let scrubber = Scrubber(home: "/Users/sam", user: "sam", fullName: "Sam Rivera")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-diagnostics-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func began(maxBytes: Int = 1_000_000, header: [String] = []) -> DiagnosticLog {
        let log = DiagnosticLog(maxBytes: maxBytes)
        log.beginSession(directory: directory, summary: "Corvanib test (1)", header: header, processName: "Corvanib", bundleID: "com.test.corvanib", build: "1", scrubber: scrubber)
        return log
    }
    private func contents(_ name: String = "corvanib.log") -> String { (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? "" }

    // MARK: Scrubber

    func testScrubberRemovesHomeFolderNamesAndEmails() {
        let text = "Could not load /Users/sam/Library/Models/a.gguf for Sam Rivera (sam@example.com), rivera"
        let scrubbed = scrubber.scrub(text)
        XCTAssertEqual(scrubbed, "Could not load ~/Library/Models/a.gguf for <user> <user> (<email>), <user>")
    }
    func testScrubberOnlyReplacesWholeWords() {
        let scrubber = Scrubber(home: "/Users/max", user: "max", fullName: "")
        XCTAssertEqual(scrubber.scrub("maximum of max"), "maximum of <user>")
    }
    func testScrubberIgnoresVeryShortNames() {
        let scrubber = Scrubber(home: "/Users/jo", user: "jo", fullName: "Jo")
        XCTAssertEqual(scrubber.scrub("jo went to join"), "jo went to join")
    }
    func testOneLineFoldsNewlinesAndBoundsLength() {
        XCTAssertEqual(scrubber.oneLine("a\nb\r\nc"), "a ¶ b ¶ c")
        XCTAssertEqual(scrubber.oneLine(String(repeating: "x", count: 1_000)).count, Scrubber.maxLineLength + 1)
    }

    // MARK: Logging

    func testLogIsInactiveUntilASessionBegins() {
        let log = DiagnosticLog()
        log.log(.app, "ignored")
        XCTAssertFalse(log.isActive)
        XCTAssertNil(log.logURL)
    }
    func testLinesAreWrittenImmediatelyWithCategoryAndScrubbed() {
        let log = began()
        log.log(.audio, "device /Users/sam/x failed")
        // No endSession and no flush: the line must already be on disk, as it would be after a crash.
        let text = contents()
        XCTAssertTrue(text.contains("[audio] device ~/x failed"), text)
        XCTAssertFalse(text.contains("sam"), text)
    }
    func testHeaderIsWrittenAtTheStart() {
        _ = began(header: ["macOS: 26.0"])
        XCTAssertTrue(contents().contains("session start: Corvanib test (1)"))
        XCTAssertTrue(contents().contains("macOS: 26.0"))
    }
    func testDescribeErrorKeepsTheKindOfOurOwnErrors() {
        XCTAssertEqual(DiagnosticLog.describe(DictationError(.noMicrophone, "No mic.")), "noMicrophone: No mic.")
    }

    // MARK: Sessions

    func testUncleanExitIsReportedAtTheNextLaunch() {
        let first = began()
        first.log(.pipeline, "state listening")
        // The first session never ends, as when the app crashes.
        _ = began()
        XCTAssertTrue(contents().contains("previous session did not end cleanly"), contents())
    }
    func testCleanExitIsNotReported() {
        let first = began()
        first.endSession()
        XCTAssertTrue(contents().contains("session end (clean quit)"))
        _ = began()
        XCTAssertFalse(contents().contains("previous session did not end cleanly"), contents())
    }
    func testLoggingStopsAfterTheSessionEnds() {
        let log = began()
        log.endSession()
        log.log(.app, "too late")
        XCTAssertFalse(contents().contains("too late"))
    }

    // MARK: Rotation and export

    func testFullLogRotatesAndKeepsTheHeader() {
        let log = began(maxBytes: 600, header: ["macOS: 26.0"])
        for index in 0..<30 { log.log(.pipeline, "line \(index)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("corvanib.previous.log").path))
        XCTAssertTrue(contents().contains("log rotated"))
        XCTAssertTrue(contents().contains("macOS: 26.0"))
        XCTAssertTrue(contents().contains("line 29"))
    }

    func testRotationFailureDisablesWritingAndAllowsCleanExit() throws {
        let log = began(maxBytes: 300)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("corvanib.previous.log"), withIntermediateDirectories: false)
        for _ in 0..<10 { log.log(.audio, "recording") }
        XCTAssertFalse(log.isActive)
        log.endSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.active").path))
    }

    func testExportIncludesOnlyCurrentBuildAndSelectedCrashFields() throws {
        let log = began()
        log.log(.pipeline, "state listening")
        let body = #"{"exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"termination":{"namespace":"SIGNAL","code":6,"indicator":"Abort trap: 6"},"storeInfo":{"deviceIdentifierForVendor":"PRIVATE"},"threads":[{"frames":[{"imageIndex":0,"symbol":"installTap","symbolLocation":12}]},{"frames":[{"symbol":"PRIVATE"}]}],"faultingThread":0,"usedImages":[{"name":"AVFAudio","path":"PRIVATE"}]}"#
        func writeReport(_ name: String, id: String = "com.test.corvanib", build: String = "1", old: Bool = false) throws {
            let file = directory.appendingPathComponent(name)
            let header = #"{"bundleID":"\#(id)","build_version":"\#(build)"}"#
            let contents = header + "\n" + (name == "Corvanib-current.ips" ? body : body.replacingOccurrences(of: "installTap", with: "WRONG_REPORT"))
            try contents.write(to: file, atomically: true, encoding: .utf8)
            if old { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90 * 86_400)], ofItemAtPath: file.path) }
        }
        try writeReport("Corvanib-current.ips")
        try writeReport("Corvanib-previous.ips", build: "0")
        try writeReport("Corvanib-other.ips", id: "com.test.other")
        try writeReport("Corvanib (dev)-test.ips")
        try writeReport("Corvanib-old.ips", old: true)
        let report = log.exportReport(crashReportDirectories: [directory])
        for expected in ["state listening", "EXC_CRASH SIGABRT", "Abort trap: 6", "AVFAudio  installTap + 12"] {
            XCTAssertTrue(report.contains(expected), expected)
        }
        XCTAssertFalse(report.contains("PRIVATE"))
        XCTAssertFalse(report.contains("WRONG_REPORT"))
    }
}
