import Foundation
import XCTest
@testable import CorvanibCore

final class MCPServerTests: XCTestCase {
    private var tempRoot: URL!
    private var dataDir: URL!
    private var meetingsDir: URL!
    private var notesDir: URL!
    private var screenshotsDir: URL!
    private var privacyURL: URL!
    private var fixedNow: Date!
    private var fixedCalendar: Calendar!

    private var store: ContextIndexStore!
    private var syncer: ContextIndexSyncer!
    private var meetingStore: MeetingStore!
    private var noteStore: NoteStore!
    private var server: MCPServer!

    override func setUpWithError() throws {
        let rawTempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-mcp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTempRoot, withIntermediateDirectories: true)
        if let resolved = realpath(rawTempRoot.path, nil) {
            tempRoot = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            free(resolved)
        } else {
            tempRoot = rawTempRoot
        }
        dataDir = tempRoot.appendingPathComponent("data", isDirectory: true)
        meetingsDir = tempRoot.appendingPathComponent("meetings", isDirectory: true)
        notesDir = tempRoot.appendingPathComponent("notes", isDirectory: true)
        screenshotsDir = tempRoot.appendingPathComponent("screenshots", isDirectory: true)
        for dir in [dataDir!, meetingsDir!, notesDir!, screenshotsDir!] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        privacyURL = dataDir.appendingPathComponent("mcp-config.json")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        fixedCalendar = cal
        fixedNow = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12, minute: 0, second: 0))!

        store = try ContextIndexStore(databaseURL: dataDir.appendingPathComponent("context-index.sqlite"))
        syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dataDir.appendingPathComponent("dictation-log.jsonl"),
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir
        )
        meetingStore = MeetingStore(defaultDirectory: meetingsDir)
        noteStore = NoteStore(defaultDirectory: notesDir)

        try MCPPrivacyConfig(enabled: true).save(to: privacyURL)
        server = makeServer()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeServer(ignorePrivacyConfig: Bool = false) -> MCPServer {
        MCPServer(
            store: store,
            syncer: syncer,
            privacyConfigURL: privacyURL,
            ignorePrivacyConfig: ignorePrivacyConfig,
            meetingStore: meetingStore,
            noteStore: noteStore,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            calendar: fixedCalendar,
            now: { self.fixedNow }
        )
    }

    private func sendJSON(_ json: String) throws -> [String: Any]? {
        guard let line = server.handleLine(json) else { return nil }
        XCTAssertFalse(line.contains("\n"), "MCP stdio response must be compact single-line JSON")
        let data = try XCTUnwrap(line.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func callTool(name: String, arguments: [String: Any] = [:]) throws -> (isError: Bool, text: String) {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments
            ]
        ]
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        let reqLine = try XCTUnwrap(String(data: reqData, encoding: .utf8))
        let response = try XCTUnwrap(try sendJSON(reqLine))
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let isError = try XCTUnwrap(result["isError"] as? Bool)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return (isError, text)
    }

    private func decodeJSON(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func writeMinimalPNG(at url: URL, width: Int = 1280, height: Int = 720) throws {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x0D]) // IHDR length
        bytes.append(contentsOf: Array("IHDR".utf8))
        for value in [UInt32(width), UInt32(height)] {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: [0x08, 0x06, 0x00, 0x00, 0x00])
        try Data(bytes).write(to: url)
    }

    private func seedFixtures() throws -> (meetingID: String, meetingURL: URL, noteURL: URL, pngURL: URL) {
        // Dictations: 1 recent (2m ago), 1 older (2d ago)
        let logStore = DictationLogStore(fileURL: dataDir.appendingPathComponent("dictation-log.jsonl"))
        try logStore.append(DictationLogEntry(
            timestamp: fixedNow.addingTimeInterval(-120),
            raw: "ship tern forty two today",
            final: "Ship TERN-42 today."
        ))
        try logStore.append(DictationLogEntry(
            timestamp: fixedNow.addingTimeInterval(-2 * 86_400),
            raw: "old roadmap note",
            final: "Old roadmap note."
        ))

        // Meeting: saved yesterday
        let meetingDate = fixedNow.addingTimeInterval(-86_400)
        let meetingDoc = MeetingDocument(
            title: "Launch Readiness Sync",
            date: meetingDate,
            durationSeconds: 900,
            participants: [
                MeetingParticipant(id: .you, name: "Jerome"),
                MeetingParticipant(id: .remote(0), name: "Alex")
            ],
            turns: [
                MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 5, text: "Let us finalize the MCP launch checklist."),
                MeetingTurn(speaker: .remote(0), startSeconds: 6, endSeconds: 12, text: "TERN-42 passed all smoke checks.")
            ]
        )
        let savedMeeting = try meetingStore.save(meetingDoc)
        let meetingURL = try XCTUnwrap(savedMeeting.fileURL)

        // Quill note
        let savedNote = try noteStore.createNote(
            title: "Release Notes Draft",
            body: "Added local MCP server and SQLite context index.",
            isPinned: true,
            tags: ["release", "mcp"],
            now: fixedNow.addingTimeInterval(-600)
        )
        let noteURL = try XCTUnwrap(savedNote.fileURL)

        // Saved Talon screenshot PNG
        let pngURL = screenshotsDir.appendingPathComponent("talon-fixture.png")
        try writeMinimalPNG(at: pngURL, width: 2560, height: 1440)

        // Recent Talon capture record with metadata
        try store.upsertTalonCapture(TalonCaptureRecord(
            id: "cap-recent-1",
            capturedAt: fixedNow.addingTimeInterval(-60),
            captureMode: "window",
            sourceApp: "Xcode",
            sourceBundleID: "com.apple.dt.Xcode",
            windowTitle: "Corvanib.xcodeproj",
            pixelWidth: 2940,
            pixelHeight: 1912,
            scaleFactor: 2.0,
            filePath: pngURL.path,
            cachePath: nil,
            wasCopied: true,
            wasSaved: true,
            annotationText: "Check rpath setting"
        ))

        // Active meeting & active Quill note snapshots
        let activeMeeting = ActiveMeetingSnapshot(
            isRecording: true,
            isPaused: false,
            title: "Live Standup",
            startedAt: fixedNow.addingTimeInterval(-300),
            elapsedSeconds: 300,
            recentTurns: [ActiveMeetingTurn(speaker: "You", startSeconds: 290, text: "Reviewing MCP tools now.")]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let meetingJSON = String(data: try encoder.encode(activeMeeting), encoding: .utf8)!
        try store.setActiveState(key: ActiveStateKey.activeMeeting, payloadJSON: meetingJSON, updatedAt: fixedNow)

        let activeNote = ActiveQuillSnapshot(
            id: savedNote.id.uuidString,
            title: savedNote.title,
            filePath: noteURL.path,
            tags: savedNote.tags,
            isPinned: savedNote.isPinned,
            wordCount: savedNote.wordCount,
            bodyPreview: savedNote.previewSnippet,
            updatedAt: savedNote.updatedAt
        )
        let noteJSON = String(data: try encoder.encode(activeNote), encoding: .utf8)!
        try store.setActiveState(key: ActiveStateKey.activeQuillNote, payloadJSON: noteJSON, updatedAt: fixedNow)

        return (savedMeeting.id.uuidString, meetingURL, noteURL, pngURL)
    }

    // MARK: - Protocol Handshake & Errors

    func testInitializeAndNotificationsAndPingAndToolsList() throws {
        // 2025-03-26
        let init2025 = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#))
        let res2025 = try XCTUnwrap(init2025["result"] as? [String: Any])
        XCTAssertEqual(res2025["protocolVersion"] as? String, "2025-03-26")
        let info = try XCTUnwrap(res2025["serverInfo"] as? [String: Any])
        XCTAssertEqual(info["name"] as? String, "corvanib-mcp")
        XCTAssertEqual(info["version"] as? String, "1.0.0")
        XCTAssertNotNil((res2025["capabilities"] as? [String: Any])?["tools"])

        // 2024-11-05
        let init2024 = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":"abc","method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#))
        XCTAssertEqual(init2024["id"] as? String, "abc")
        XCTAssertEqual((init2024["result"] as? [String: Any])?["protocolVersion"] as? String, "2024-11-05")

        // Unknown version falls back to latest supported
        let initFallback = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#))
        XCTAssertEqual((initFallback["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-03-26")

        // Notification produces nil
        XCTAssertNil(try sendJSON(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(try sendJSON("   \n"))

        // Ping
        let ping = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#))
        XCTAssertEqual((ping["result"] as? [String: Any])?.count, 0)

        // tools/list returns all 7 tools
        let list = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#))
        let tools = try XCTUnwrap((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, [
            "get_active_context",
            "search_meetings",
            "get_meeting_transcript",
            "get_recent_dictations",
            "get_recent_talon_captures",
            "list_quill_notes",
            "create_quill_note"
        ])

        // Unknown method & invalid JSON
        let missing = try XCTUnwrap(try sendJSON(#"{"jsonrpc":"2.0","id":5,"method":"nope/bar"}"#))
        XCTAssertEqual((missing["error"] as? [String: Any])?["code"] as? Int, JSONRPCErrorObject.methodNotFound)

        let parseErr = try XCTUnwrap(try sendJSON("{not valid json"))
        XCTAssertEqual((parseErr["error"] as? [String: Any])?["code"] as? Int, JSONRPCErrorObject.parseError)

        // Unknown tool
        let unknownTool = try callTool(name: "does_not_exist")
        XCTAssertTrue(unknownTool.isError)
    }

    // MARK: - End-to-End Tools

    func testAllSevenToolsEndToEnd() throws {
        let fixtures = try seedFixtures()

        // 1. get_active_context (clamps window_minutes)
        let activeRes = try callTool(name: "get_active_context", arguments: ["window_minutes": 999])
        XCTAssertFalse(activeRes.isError)
        let activeJSON = try decodeJSON(activeRes.text)
        XCTAssertEqual(activeJSON["window_minutes"] as? Int, 120)
        XCTAssertEqual((activeJSON["disabled_modules"] as? [String]) ?? [], [])
        XCTAssertEqual((activeJSON["active_meeting"] as? [String: Any])?["title"] as? String, "Live Standup")
        XCTAssertEqual((activeJSON["active_quill_note"] as? [String: Any])?["title"] as? String, "Release Notes Draft")
        let recentDicts = try XCTUnwrap(activeJSON["recent_dictations"] as? [[String: Any]])
        XCTAssertEqual(recentDicts.count, 1)
        XCTAssertEqual(recentDicts.first?["final"] as? String, "Ship TERN-42 today.")
        let recentCaps = try XCTUnwrap(activeJSON["recent_talon_captures"] as? [[String: Any]])
        XCTAssertEqual(recentCaps.count, 1)
        XCTAssertEqual(recentCaps.first?["source_app"] as? String, "Xcode")

        // 2. search_meetings
        let meetingsRes = try callTool(name: "search_meetings", arguments: ["query": "TERN-42", "since": "7d", "limit": 5])
        XCTAssertFalse(meetingsRes.isError)
        let meetingsJSON = try decodeJSON(meetingsRes.text)
        XCTAssertEqual(meetingsJSON["count"] as? Int, 1)
        let meetingRows = try XCTUnwrap(meetingsJSON["meetings"] as? [[String: Any]])
        XCTAssertEqual(meetingRows.first?["id"] as? String, fixtures.meetingID)

        // 3. get_meeting_transcript (reads full markdown from disk)
        let transcriptRes = try callTool(name: "get_meeting_transcript", arguments: ["id": fixtures.meetingID])
        XCTAssertFalse(transcriptRes.isError)
        let transcriptJSON = try decodeJSON(transcriptRes.text)
        let markdown = try XCTUnwrap(transcriptJSON["markdown"] as? String)
        XCTAssertTrue(markdown.contains("Launch Readiness Sync"))
        XCTAssertTrue(markdown.contains("TERN-42 passed all smoke checks."))

        // 3b. Falls back to indexed body if disk file is deleted
        try FileManager.default.removeItem(at: fixtures.meetingURL)
        let fallbackRes = try callTool(name: "get_meeting_transcript", arguments: ["id": fixtures.meetingID])
        XCTAssertFalse(fallbackRes.isError)
        let fallbackMD = try XCTUnwrap((try decodeJSON(fallbackRes.text))["markdown"] as? String)
        XCTAssertTrue(fallbackMD.contains("TERN-42 passed all smoke checks."))

        // 4. get_recent_dictations
        let dictRes = try callTool(name: "get_recent_dictations", arguments: ["since": "24h", "query": "TERN-42", "limit": 10])
        XCTAssertFalse(dictRes.isError)
        let dictJSON = try decodeJSON(dictRes.text)
        XCTAssertEqual(dictJSON["count"] as? Int, 1)

        // 5. get_recent_talon_captures
        let talonRes = try callTool(name: "get_recent_talon_captures", arguments: ["query": "rpath", "limit": 5])
        XCTAssertFalse(talonRes.isError)
        let talonJSON = try decodeJSON(talonRes.text)
        XCTAssertEqual(talonJSON["count"] as? Int, 1)
        let capRow = try XCTUnwrap((talonJSON["captures"] as? [[String: Any]])?.first)
        XCTAssertEqual(capRow["window_title"] as? String, "Corvanib.xcodeproj")
        XCTAssertEqual(capRow["file_path"] as? String, fixtures.pngURL.path)

        // 6. list_quill_notes (without & with body)
        let listNoBody = try callTool(name: "list_quill_notes", arguments: ["tag": "#mcp", "include_body": false])
        XCTAssertFalse(listNoBody.isError)
        let noBodyNotes = try XCTUnwrap((try decodeJSON(listNoBody.text))["notes"] as? [[String: Any]])
        XCTAssertEqual(noBodyNotes.count, 1)
        XCTAssertNil(noBodyNotes.first?["body"])

        let listWithBody = try callTool(name: "list_quill_notes", arguments: ["query": "SQLite", "include_body": true])
        XCTAssertFalse(listWithBody.isError)
        let bodyNotes = try XCTUnwrap((try decodeJSON(listWithBody.text))["notes"] as? [[String: Any]])
        XCTAssertEqual(bodyNotes.count, 1)
        XCTAssertEqual(bodyNotes.first?["body"] as? String, "Added local MCP server and SQLite context index.")

        // 7. create_quill_note round-trip (readable via NoteStore & immediately listed)
        let createRes = try callTool(name: "create_quill_note", arguments: [
            "title": "MCP Created Note",
            "body": "Written directly by an AI agent.",
            "tags": ["agent", "mcp"],
            "is_pinned": true
        ])
        XCTAssertFalse(createRes.isError)
        let createdJSON = try decodeJSON(createRes.text)
        let createdPath = try XCTUnwrap(createdJSON["file_path"] as? String)
        let loadedDoc = try noteStore.load(at: URL(fileURLWithPath: createdPath))
        XCTAssertEqual(loadedDoc.title, "MCP Created Note")
        XCTAssertEqual(loadedDoc.body, "Written directly by an AI agent.")
        XCTAssertTrue(loadedDoc.isPinned)
        XCTAssertEqual(loadedDoc.tags, ["agent", "mcp"])

        let listedAfterCreate = try callTool(name: "list_quill_notes", arguments: ["query": "Written directly", "include_body": true])
        XCTAssertFalse(listedAfterCreate.isError)
        let afterNotes = try XCTUnwrap((try decodeJSON(listedAfterCreate.text))["notes"] as? [[String: Any]])
        XCTAssertEqual(afterNotes.count, 1)
        XCTAssertEqual(afterNotes.first?["title"] as? String, "MCP Created Note")
    }

    // MARK: - Since Parser

    func testSinceParser() {
        XCTAssertEqual(
            MCPServer.parseSince("15m", now: fixedNow, calendar: fixedCalendar),
            fixedNow.addingTimeInterval(-15 * 60)
        )
        XCTAssertEqual(
            MCPServer.parseSince("24h", now: fixedNow, calendar: fixedCalendar),
            fixedNow.addingTimeInterval(-24 * 3_600)
        )
        XCTAssertEqual(
            MCPServer.parseSince("7d", now: fixedNow, calendar: fixedCalendar),
            fixedNow.addingTimeInterval(-7 * 86_400)
        )
        XCTAssertEqual(
            MCPServer.parseSince("today", now: fixedNow, calendar: fixedCalendar),
            fixedCalendar.startOfDay(for: fixedNow)
        )
        XCTAssertEqual(
            MCPServer.parseSince("2026-06-10", now: fixedNow, calendar: fixedCalendar),
            fixedCalendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 0, minute: 0, second: 0))
        )
        XCTAssertEqual(
            MCPServer.parseSince("2026-06-15T10:30:00Z", now: fixedNow, calendar: fixedCalendar),
            fixedCalendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 30, second: 0))
        )
        XCTAssertEqual(
            MCPServer.parseSince("2026-06-15T10:30:00.500Z", now: fixedNow, calendar: fixedCalendar),
            fixedCalendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 30, second: 0))?.addingTimeInterval(0.5)
        )
        XCTAssertNil(MCPServer.parseSince("not-a-date", now: fixedNow, calendar: fixedCalendar))
        XCTAssertNil(MCPServer.parseSince("   ", now: fixedNow, calendar: fixedCalendar))
    }

    // MARK: - Live Privacy Gates

    func testLivePrivacyGatesBlockAndOmitImmediately() throws {
        _ = try seedFixtures()

        // Master disabled blocks all calls immediately
        try MCPPrivacyConfig(enabled: false).save(to: privacyURL)
        XCTAssertTrue(try callTool(name: "get_active_context").isError)
        XCTAssertTrue(try callTool(name: "list_quill_notes").isError)

        // ignorePrivacyConfig bypasses disabled config
        let bypass = makeServer(ignorePrivacyConfig: true)
        let bypassLine = try XCTUnwrap(bypass.handleLine(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"list_quill_notes","arguments":{}}}"#))
        let bypassObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bypassLine.utf8)) as? [String: Any])
        XCTAssertEqual((bypassObj["result"] as? [String: Any])?["isError"] as? Bool, false)

        // Turn off dictations only
        try MCPPrivacyConfig(enabled: true, allowDictations: false).save(to: privacyURL)
        XCTAssertTrue(try callTool(name: "get_recent_dictations").isError)
        let ctx1 = try decodeJSON(try callTool(name: "get_active_context", arguments: ["window_minutes": 60]).text)
        XCTAssertEqual(ctx1["disabled_modules"] as? [String], ["dictations"])
        XCTAssertNil(ctx1["recent_dictations"])

        // Turn off meetings & talon captures
        try MCPPrivacyConfig(enabled: true, allowDictations: true, allowMeetings: false, allowTalonCaptures: false).save(to: privacyURL)
        XCTAssertTrue(try callTool(name: "search_meetings").isError)
        XCTAssertTrue(try callTool(name: "get_meeting_transcript", arguments: ["id": "abc"]).isError)
        XCTAssertTrue(try callTool(name: "get_recent_talon_captures").isError)
        let ctx2 = try decodeJSON(try callTool(name: "get_active_context", arguments: ["window_minutes": 60]).text)
        XCTAssertEqual(Set(ctx2["disabled_modules"] as? [String] ?? []), ["meetings", "talon_captures"])
        XCTAssertNil(ctx2["active_meeting"])

        // Turn off allowQuillWrites while keeping allowQuillNotes on
        try MCPPrivacyConfig(enabled: true, allowQuillNotes: true, allowQuillWrites: false).save(to: privacyURL)
        XCTAssertFalse(try callTool(name: "list_quill_notes").isError)
        XCTAssertTrue(try callTool(name: "create_quill_note", arguments: ["title": "Blocked", "body": "Nope"]).isError)

        // Turn off allowQuillNotes blocks both read & write and omits from active context
        try MCPPrivacyConfig(enabled: true, allowQuillNotes: false, allowQuillWrites: true).save(to: privacyURL)
        XCTAssertTrue(try callTool(name: "list_quill_notes").isError)
        XCTAssertTrue(try callTool(name: "create_quill_note", arguments: ["title": "Blocked", "body": "Nope"]).isError)
        let ctx3 = try decodeJSON(try callTool(name: "get_active_context", arguments: ["window_minutes": 60]).text)
        XCTAssertEqual(ctx3["disabled_modules"] as? [String], ["quill_notes"])
        XCTAssertNil(ctx3["active_quill_note"])
    }

    // MARK: - Lazy DB Initialization

    func testLazyOpenDefersDatabaseCreationUntilEnabled() throws {
        let lazyDataDir = tempRoot.appendingPathComponent("lazy-data", isDirectory: true)
        let lazyDBURL = lazyDataDir.appendingPathComponent("context-index.sqlite")
        let lazyPrivacyURL = lazyDataDir.appendingPathComponent("mcp-config.json")
        let lazyDictationURL = lazyDataDir.appendingPathComponent("dictation-log.jsonl")
        let counterLock = NSLock()
        final class Counter: @unchecked Sendable { var value = 0 }
        let openCalls = Counter()

        let lazyMeetingsDir = meetingsDir!
        let lazyNotesDir = notesDir!
        let lazyScreenshotsDir = screenshotsDir!
        let lazyServer = MCPServer(
            storeProvider: {
                counterLock.withLock { openCalls.value += 1 }
                return try ContextIndexStore(databaseURL: lazyDBURL)
            },
            syncerProvider: { openedStore in
                ContextIndexSyncer(
                    store: openedStore,
                    dictationLogURL: lazyDictationURL,
                    meetingsDirectory: lazyMeetingsDir,
                    notesDirectory: lazyNotesDir,
                    screenshotsDirectory: lazyScreenshotsDir
                )
            },
            privacyConfigURL: lazyPrivacyURL,
            meetingsDirectory: lazyMeetingsDir,
            notesDirectory: lazyNotesDir,
            calendar: fixedCalendar,
            now: { self.fixedNow }
        )

        func send(_ json: String) throws -> [String: Any]? {
            guard let line = lazyServer.handleLine(json) else { return nil }
            let data = try XCTUnwrap(line.data(using: .utf8))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // Handshake, tools/list, and tools/call while mcp-config.json is missing must NOT create DB or folder.
        XCTAssertNotNil(try send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))
        XCTAssertNil(try send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNotNil(try send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
        XCTAssertNotNil(try send(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#))

        let denied1 = try XCTUnwrap(try send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_active_context","arguments":{}}}"#))
        XCTAssertEqual((denied1["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazyDBURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazyDataDir.path))
        XCTAssertEqual(counterLock.withLock { openCalls.value }, 0)

        // Explicitly disabled config also defers DB creation.
        try MCPPrivacyConfig(enabled: false).save(to: lazyPrivacyURL)
        let denied2 = try XCTUnwrap(try send(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_quill_notes","arguments":{}}}"#))
        XCTAssertEqual((denied2["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazyDBURL.path))
        XCTAssertEqual(counterLock.withLock { openCalls.value }, 0)

        // Once enabled, subsequent tools/call opens the DB lazily and returns data cleanly.
        try noteStore.createNote(
            title: "Lazy Note",
            body: "Opened only after MCP enable.",
            tags: ["lazy"],
            now: fixedNow
        )
        try MCPPrivacyConfig(enabled: true).save(to: lazyPrivacyURL)

        let allowed = try XCTUnwrap(try send(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_quill_notes","arguments":{"include_body":true}}}"#))
        let result = try XCTUnwrap(allowed["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        let notes = try XCTUnwrap((try decodeJSON(text))["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?["title"] as? String, "Lazy Note")
        XCTAssertEqual(counterLock.withLock { openCalls.value }, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lazyDBURL.path))

        // Second authorized call reuses the opened store.
        let allowed2 = try XCTUnwrap(try send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"get_active_context","arguments":{}}}"#))
        XCTAssertEqual((allowed2["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertEqual(counterLock.withLock { openCalls.value }, 1)
    }
}
