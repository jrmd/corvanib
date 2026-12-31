import Foundation
import XCTest
@testable import CorvanibCore

final class WorkspaceIPCTests: XCTestCase {
    func testSocketPathStaysWellUnderMacOSLimit() throws {
        let url = WorkspaceIPCSocketPath.socketURL(
            uid: 501,
            bundleID: "com.bonusobjective.murmur.dev"
        )
        XCTAssertTrue(url.path.hasPrefix("/tmp/corvanib-501-"))
        XCTAssertTrue(url.path.hasSuffix("/ipc.sock"))
        XCTAssertLessThan(url.path.utf8.count, WorkspaceIPCSocketPath.maxSunPathBytes)
        try WorkspaceIPCSocketPath.validateSocketPathLength(url.path)

        let other = WorkspaceIPCSocketPath.socketURL(
            uid: 501,
            bundleID: "com.bonusobjective.murmur"
        )
        XCTAssertNotEqual(url, other)
    }

    func testLaunchConfigRoundTrip() {
        let args = ["Talon"] + WorkspaceIPCLaunchConfig.arguments(
            socketPath: "/tmp/corvanib-501-deadbeef/ipc.sock",
            parentPID: 4242,
            section: .talon,
            parentBundleID: "com.bonusobjective.murmur.dev"
        )
        let parsed = WorkspaceIPCLaunchConfig.parse(
            arguments: args,
            bundleIdentifier: "com.bonusobjective.murmur.helper.talon.dev",
            bundleName: "Talon"
        )
        XCTAssertEqual(parsed.socketPath, "/tmp/corvanib-501-deadbeef/ipc.sock")
        XCTAssertEqual(parsed.parentPID, 4242)
        XCTAssertEqual(parsed.section, .talon)
        XCTAssertEqual(parsed.parentBundleID, "com.bonusobjective.murmur.dev")
    }

    func testFramingHandlesPartialAndCoalescedFrames() throws {
        let m1 = WorkspaceIPCEnvelope(seq: 1, message: .show)
        let m2 = WorkspaceIPCEnvelope(
            seq: 2,
            message: .talonOverlayOutcome(
                requestID: UUID(),
                outcome: .region(rect: WorkspaceRect(x: 10, y: 20, width: 300, height: 200), displayID: 1)
            )
        )
        let f1 = try WorkspaceIPCFraming.encodeFrame(m1)
        let f2 = try WorkspaceIPCFraming.encodeFrame(m2)
        let combined = f1 + f2

        var buffer = Data()
        buffer.append(combined.prefix(3))
        XCTAssertTrue(try WorkspaceIPCFraming.drainFrames(from: &buffer).isEmpty)

        buffer.append(combined.dropFirst(3).prefix(f1.count - 1))
        let firstBatch = try WorkspaceIPCFraming.drainFrames(from: &buffer)
        XCTAssertEqual(firstBatch, [m1])

        buffer.append(combined.dropFirst(3 + f1.count - 1))
        let secondBatch = try WorkspaceIPCFraming.drainFrames(from: &buffer)
        XCTAssertEqual(secondBatch, [m2])
        XCTAssertTrue(buffer.isEmpty)
    }

    func testRoundTripOverUnixDomainSocket() throws {
        #if os(macOS)
        let bundleID = "com.bonusobjective.murmur.test.\(UUID().uuidString.prefix(8))"
        let dir = WorkspaceIPCSocketPath.socketDirectory(bundleID: bundleID)
        let socketURL = WorkspaceIPCSocketPath.socketURL(bundleID: bundleID)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = WorkspaceIPCServer(socketURL: socketURL)
        defer { server.stop() }

        let serverConnected = expectation(description: "server received hello")
        let serverGotQuillMsg = expectation(description: "server received quill tidy request")
        let clientGotAck = expectation(description: "client received helloAck")
        let clientGotTidyResult = expectation(description: "client received tidy result")

        let requestID = UUID()
        let noteID = UUID()

        server.onPeerConnected = { info in
            XCTAssertEqual(info.section, .quill)
            XCTAssertEqual(info.pid, ProcessInfo.processInfo.processIdentifier)
            serverConnected.fulfill()
        }
        server.onMessage = { info, envelope in
            if case .quillTidyMarkdown(let reqID, let text, let scope, let title) = envelope.message {
                XCTAssertEqual(info.section, .quill)
                XCTAssertEqual(reqID, requestID)
                XCTAssertEqual(text, "hello world")
                XCTAssertEqual(scope, .fullNote)
                XCTAssertEqual(title, "Scratch")
                serverGotQuillMsg.fulfill()
                _ = server.send(.quillTidyMarkdownResult(requestID: reqID, text: "# Hello World", error: nil), to: .quill)
            }
        }

        try server.start()

        var socketStat = stat()
        XCTAssertEqual(lstat(socketURL.path, &socketStat), 0)
        XCTAssertEqual(socketStat.st_mode & 0o777, 0o600)

        var dirStat = stat()
        XCTAssertEqual(lstat(dir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)

        let client = WorkspaceIPCClient(
            socketURL: socketURL,
            section: .quill,
            bundleID: "com.bonusobjective.murmur.helper.quill.dev",
            expectedHostPID: ProcessInfo.processInfo.processIdentifier
        )
        defer { client.disconnect() }

        client.onMessage = { envelope in
            switch envelope.message {
            case .helloAck(let hostPID, _):
                XCTAssertEqual(hostPID, ProcessInfo.processInfo.processIdentifier)
                clientGotAck.fulfill()
            case .quillTidyMarkdownResult(let reqID, let text, let error):
                XCTAssertEqual(reqID, requestID)
                XCTAssertEqual(text, "# Hello World")
                XCTAssertNil(error)
                clientGotTidyResult.fulfill()
            default:
                break
            }
        }

        client.connect()
        wait(for: [serverConnected, clientGotAck], timeout: 3.0)

        XCTAssertTrue(server.isConnected(.quill))
        XCTAssertTrue(client.send(.quillDictationStart(requestID: UUID(), noteID: noteID)))
        XCTAssertTrue(client.send(.quillTidyMarkdown(requestID: requestID, text: "hello world", scope: .fullNote, title: "Scratch")))

        wait(for: [serverGotQuillMsg, clientGotTidyResult], timeout: 3.0)
        #endif
    }

    func testServerRejectsMismatchedHelloPID() throws {
        #if os(macOS)
        let bundleID = "com.bonusobjective.murmur.pidtest.\(UUID().uuidString.prefix(8))"
        let dir = WorkspaceIPCSocketPath.socketDirectory(bundleID: bundleID)
        let socketURL = WorkspaceIPCSocketPath.socketURL(bundleID: bundleID)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = WorkspaceIPCServer(socketURL: socketURL)
        defer { server.stop() }
        try server.start()

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketURL.path.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { bytes in
                for (i, b) in pathBytes.enumerated() { bytes[i] = b }
                bytes[pathBytes.count] = 0
            }
        }
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connectRes, 0)

        let fakeHello = WorkspaceIPCEnvelope(
            seq: 1,
            message: .hello(section: .talon, pid: 999999, bundleID: "evil.app")
        )
        let frame = try WorkspaceIPCFraming.encodeFrame(fakeHello)
        frame.withUnsafeBytes { raw in
            _ = Darwin.send(fd, raw.baseAddress, raw.count, 0)
        }

        // Expect server to drop the connection rather than register it.
        var byte: UInt8 = 0
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        _ = poll(&pfd, 1, 500)
        let n = Darwin.recv(fd, &byte, 1, 0)
        XCTAssertEqual(n, 0)
        XCTAssertFalse(server.isConnected(.talon))
        #endif
    }
}
