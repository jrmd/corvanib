import Foundation
import XCTest
@testable import CorvanibCore

final class ContextIndexTests: XCTestCase {
    private var root: URL!
    private var dbURL: URL!
    private var dictationLogURL: URL!
    private var meetingsDir: URL!
    private var notesDir: URL!
    private var screenshotsDir: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-context-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        dbURL = root.appendingPathComponent("context-index.sqlite")
        dictationLogURL = root.appendingPathComponent("dictation-log.jsonl")
        meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        notesDir = root.appendingPathComponent("notes", isDirectory: true)
        screenshotsDir = root.appendingPathComponent("screenshots", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - AppStorage & MCPPrivacyConfig

    func testAppStorageContextPaths() {
        let storage = AppStorage(baseDirectory: root)
        XCTAssertEqual(
            storage.contextIndexURL(isDev: false).path,
            root.appendingPathComponent("Corvanib/context-index.sqlite").path
        )
        XCTAssertEqual(
            storage.mcpConfigURL(isDev: false).path,
            root.appendingPathComponent("Corvanib/mcp-config.json").path
        )
        XCTAssertEqual(
            storage.talonCaptureCacheDirectory(isDev: false).path,
            root.appendingPathComponent("Corvanib/talon-captures").path
        )
        XCTAssertEqual(
            storage.contextIndexURL(isDev: true).path,
            root.appendingPathComponent("Corvanib (dev)/context-index.sqlite").path
        )
        XCTAssertEqual(
            storage.mcpConfigURL(isDev: true).path,
            root.appendingPathComponent("Corvanib (dev)/mcp-config.json").path
        )
        XCTAssertEqual(
            storage.talonCaptureCacheDirectory(isDev: true).path,
            root.appendingPathComponent("Corvanib (dev)/talon-captures").path
        )
    }

    func testMCPPrivacyConfigLoadSaveAndPermissions() throws {
        let configURL = root.appendingPathComponent("nested/mcp-config.json")

        // Missing file -> default disabled config
        let missing = MCPPrivacyConfig.load(from: configURL)
        XCTAssertFalse(missing.enabled)
        XCTAssertTrue(missing.allowDictations)
        XCTAssertTrue(missing.allowMeetings)
        XCTAssertTrue(missing.allowTalonCaptures)
        XCTAssertTrue(missing.allowQuillNotes)
        XCTAssertTrue(missing.allowQuillWrites)

        // Save custom config atomically with 0o600
        let custom = MCPPrivacyConfig(
            enabled: true,
            allowDictations: true,
            allowMeetings: false,
            allowTalonCaptures: true,
            allowQuillNotes: true,
            allowQuillWrites: false
        )
        try custom.save(to: configURL)
        XCTAssertEqual(MCPPrivacyConfig.load(from: configURL), custom)

        let attrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Corrupt JSON -> safe default disabled config
        try Data("{not valid json".utf8).write(to: configURL)
        XCTAssertFalse(MCPPrivacyConfig.load(from: configURL).enabled)
    }

    // MARK: - Schema & Permissions

    func testSchemaWALModeAndPermissions() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        XCTAssertEqual(store.journalMode()?.lowercased(), "wal")
        XCTAssertEqual(store.metaValue(forKey: "schema_version"), "1")

        let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let stats = store.stats()
        XCTAssertEqual(stats.dictationCount, 0)
        XCTAssertEqual(stats.meetingCount, 0)
        XCTAssertEqual(stats.noteCount, 0)
        XCTAssertEqual(stats.captureCount, 0)
        XCTAssertGreaterThan(stats.databaseBytes, 0)
        XCTAssertNil(stats.lastSyncedAt)

        try store.verifyFTSIntegrity()
    }

    // MARK: - sanitizeFTSQuery Edge Cases

    func testSanitizeFTSQueryEdgeCases() {
        XCTAssertNil(ContextIndexStore.sanitizeFTSQuery(""))
        XCTAssertNil(ContextIndexStore.sanitizeFTSQuery("   \n\t  "))
        XCTAssertNil(ContextIndexStore.sanitizeFTSQuery("--- *** \"\"\" () :;"))

        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("TERN-42"), "\"TERN 42\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("hello world"), "\"hello\"* \"world\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("hello\"world"), "\"hello world\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("title:secret"), "\"title secret\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("foo NOT bar OR baz NEAR"), "\"foo\"* \"NOT\"* \"bar\"* \"OR\"* \"baz\"* \"NEAR\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("café résumé"), "\"café\"* \"résumé\"*")
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery("日本語 テスト"), "\"日本語\"* \"テスト\"*")

        let injection = "'; DROP TABLE dictations; --"
        XCTAssertEqual(ContextIndexStore.sanitizeFTSQuery(injection), "\"DROP\"* \"TABLE\"* \"dictations\"*")

        let manyTerms = (1...30).map { "term\($0)" }.joined(separator: " ")
        let sanitizedMany = ContextIndexStore.sanitizeFTSQuery(manyTerms)
        XCTAssertEqual(sanitizedMany?.split(separator: " ").count, 16)
    }

    func testFTSQueriesNeverThrowOnTrickyInputs() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        try store.upsertDictation(IndexedDictation(
            id: "d1",
            timestamp: Date(),
            raw: "ticket tern 42 café deployment",
            final: "Ticket TERN-42 café deployment ready."
        ))

        // Prefix + hyphenated match
        XCTAssertEqual(store.searchDictations(query: "TERN-42").count, 1)
        XCTAssertEqual(store.searchDictations(query: "TERN-4").count, 1)
        // Diacritic-insensitive match
        XCTAssertEqual(store.searchDictations(query: "cafe").count, 1)
        // Potential syntax breakers / injection strings return cleanly without errors
        for tricky in ["\"", "(((", "AND OR NOT", "final:boom", "'; DROP TABLE dictations; --", "***", "---"] {
            _ = store.searchDictations(query: tricky)
            _ = store.searchMeetings(query: tricky)
            _ = store.searchQuillNotes(query: tricky)
            _ = store.searchTalonCaptures(query: tricky)
        }
        // Punctuation-only query returns empty rather than crashing
        XCTAssertTrue(store.searchDictations(query: "---").isEmpty)
        // Empty query returns recent items
        XCTAssertEqual(store.searchDictations(query: "   ").count, 1)
    }

    // MARK: - Dictations

    func testDictationIdempotencyAndMetadataPreservation() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let entry = DictationLogEntry(timestamp: now, raw: "raw text", final: "Final text.", language: "en")
        let id1 = IndexedDictation.deterministicID(for: entry)
        let id2 = IndexedDictation.deterministicID(for: entry)
        XCTAssertEqual(id1, id2)

        let tagged = IndexedDictation(entry: entry, sourceApp: "Xcode", sourceBundleID: "com.apple.dt.Xcode")
        try store.upsertDictation(tagged)
        try store.upsertDictation(tagged)
        XCTAssertEqual(store.stats().dictationCount, 1)

        // Syncing from JSONL (no app metadata) preserves existing sourceApp/sourceBundleID
        let untagged = IndexedDictation(entry: entry)
        try store.replaceDictations([untagged])
        let fetched = store.searchDictations(limit: 5)
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0].sourceApp, "Xcode")
        XCTAssertEqual(fetched[0].sourceBundleID, "com.apple.dt.Xcode")

        // `since` filter
        let older = DictationLogEntry(timestamp: now.addingTimeInterval(-7200), raw: "old", final: "Old entry")
        try store.upsertDictation(IndexedDictation(entry: older))
        XCTAssertEqual(store.searchDictations(since: now.addingTimeInterval(-60)).count, 1)
        XCTAssertEqual(store.searchDictations(since: now.addingTimeInterval(-10_000)).count, 2)
        try store.verifyFTSIntegrity()
    }

    // MARK: - Meetings

    func testMeetingsFTSRankingSnippetsAndLookup() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let base = Date(timeIntervalSince1970: 1_750_000_000)

        let bodyMatch = IndexedMeetingSummary(
            id: "m-body",
            filePath: "/tmp/m-body.md",
            title: "Weekly Ops Sync",
            date: base,
            durationSeconds: 600,
            participants: ["Alice", "Bob"],
            preview: "Discussed rollout",
            modifiedAt: base
        )
        let titleMatch = IndexedMeetingSummary(
            id: "m-title",
            filePath: "/tmp/m-title.md",
            title: "Architecture Roadmap Review",
            date: base.addingTimeInterval(-3600),
            durationSeconds: 900,
            participants: ["Alice"],
            preview: "Deep dive",
            modifiedAt: base
        )

        try store.upsertMeeting(
            bodyMatch,
            fullBody: "We briefly mentioned roadmap timing near the end of the call.",
            inode: 10, size: 100, mtimeNs: 1000
        )
        try store.upsertMeeting(
            titleMatch,
            fullBody: "Full roadmap review covering Q1 milestones and hiring.",
            inode: 11, size: 200, mtimeNs: 2000
        )

        let results = store.searchMeetings(query: "roadmap", limit: 10)
        XCTAssertEqual(results.count, 2)
        // Higher BM25 weight on title puts m-title first
        XCTAssertEqual(results.first?.id, "m-title")
        XCTAssertNotNil(results.first?.snippet)
        XCTAssertTrue(results.first?.snippet?.contains("[") == true)

        XCTAssertEqual(store.getMeeting(idOrPath: "m-body")?.summary.title, "Weekly Ops Sync")
        XCTAssertEqual(store.getMeeting(idOrPath: "/tmp/m-title.md")?.summary.id, "m-title")
        XCTAssertNil(store.getMeeting(idOrPath: "missing"))

        // Rename / re-upsert same ID with new path
        let renamed = IndexedMeetingSummary(
            id: "m-body",
            filePath: "/tmp/m-body-renamed.md",
            title: "Weekly Ops Sync Renamed",
            date: base,
            durationSeconds: 600,
            participants: ["Alice", "Bob"],
            preview: "Discussed rollout",
            modifiedAt: base
        )
        try store.upsertMeeting(renamed, fullBody: "Updated body text.", inode: 10, size: 110, mtimeNs: 3000)
        XCTAssertEqual(store.stats().meetingCount, 2)
        XCTAssertNil(store.getMeeting(idOrPath: "/tmp/m-body.md"))
        XCTAssertEqual(store.getMeeting(idOrPath: "/tmp/m-body-renamed.md")?.summary.title, "Weekly Ops Sync Renamed")

        try store.deleteMeetingsNotIn(paths: ["/tmp/m-title.md"])
        XCTAssertEqual(store.stats().meetingCount, 1)
        try store.verifyFTSIntegrity()
    }

    // MARK: - Quill Notes

    func testQuillNotesTagFilteringAndIncludeBody() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let pinned = IndexedQuillNote(
            id: "n1",
            filePath: "/tmp/n1.md",
            title: "Launch Plan",
            snippet: "Checklist for launch",
            tags: ["ai", "launch"],
            isPinned: true,
            wordCount: 4,
            createdAt: now.addingTimeInterval(-500),
            updatedAt: now.addingTimeInterval(-500),
            modifiedAt: now.addingTimeInterval(-500),
            body: "Ship checklist for launch."
        )
        let newer = IndexedQuillNote(
            id: "n2",
            filePath: "/tmp/n2.md",
            title: "Email Draft",
            snippet: "Quick reply",
            tags: ["email", "Work Notes"],
            isPinned: false,
            wordCount: 3,
            createdAt: now,
            updatedAt: now,
            modifiedAt: now,
            body: "Follow up on email."
        )

        try store.upsertQuillNote(pinned, inode: 1, size: 50, mtimeNs: 100)
        try store.upsertQuillNote(newer, inode: 2, size: 60, mtimeNs: 200)

        // Pinned comes first even when older
        let listed = store.searchQuillNotes(includeBody: false)
        XCTAssertEqual(listed.map(\.id), ["n1", "n2"])
        XCTAssertNil(listed[0].body)

        // Tag "ai" must NOT falsely match "email"
        let aiNotes = store.searchQuillNotes(tag: "#AI", includeBody: true)
        XCTAssertEqual(aiNotes.map(\.id), ["n1"])
        XCTAssertEqual(aiNotes[0].body, "Ship checklist for launch.")

        // Normalized multi-word tag match
        let workNotes = store.searchQuillNotes(tag: "work-notes")
        XCTAssertEqual(workNotes.map(\.id), ["n2"])

        // FTS + tag combined
        XCTAssertEqual(store.searchQuillNotes(query: "checklist", tag: "ai").map(\.id), ["n1"])
        XCTAssertTrue(store.searchQuillNotes(query: "checklist", tag: "email").isEmpty)
        try store.verifyFTSIntegrity()
    }

    // MARK: - Talon Captures

    func testTalonCapturesSearchStickyUpdateAndPruning() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let capture = TalonCaptureRecord(
            id: "cap-1",
            capturedAt: now,
            captureMode: "window",
            sourceApp: "Safari",
            sourceBundleID: "com.apple.Safari",
            windowTitle: "Corvanib Docs",
            pixelWidth: 2880,
            pixelHeight: 1800,
            scaleFactor: 2.0,
            filePath: nil,
            cachePath: "/tmp/cache/cap-1.png",
            wasCopied: false,
            wasSaved: false,
            annotationText: ""
        )
        try store.upsertTalonCapture(capture)

        // Copy then save should keep BOTH flags true
        try store.updateTalonCapture(id: "cap-1", filePath: nil, wasCopied: true, wasSaved: false, annotationText: "Arrow to login")
        try store.updateTalonCapture(id: "cap-1", filePath: "/tmp/saved/shot.png", wasCopied: false, wasSaved: true, annotationText: "Arrow to login button")

        let hits = store.searchTalonCaptures(query: "login", limit: 5)
        XCTAssertEqual(hits.count, 1)
        XCTAssertTrue(hits[0].wasCopied)
        XCTAssertTrue(hits[0].wasSaved)
        XCTAssertEqual(hits[0].filePath, "/tmp/saved/shot.png")
        XCTAssertEqual(hits[0].annotationText, "Arrow to login button")

        // Prune by maxAgeDays and keepLast
        for i in 1...4 {
            try store.upsertTalonCapture(TalonCaptureRecord(
                id: "recent-\(i)",
                capturedAt: now.addingTimeInterval(TimeInterval(i)),
                captureMode: "region",
                cachePath: "/tmp/cache/recent-\(i).png"
            ))
        }
        try store.upsertTalonCapture(TalonCaptureRecord(
            id: "old-1",
            capturedAt: now.addingTimeInterval(-40 * 86_400),
            captureMode: "region",
            cachePath: "/tmp/cache/old-1.png"
        ))

        let pruned = try store.pruneTalonCaptures(keepLast: 3, maxAgeDays: 30, now: now.addingTimeInterval(10))
        XCTAssertEqual(store.stats().captureCount, 3)
        XCTAssertTrue(pruned.contains("/tmp/cache/old-1.png"))
        XCTAssertTrue(pruned.contains("/tmp/cache/cap-1.png"))
        XCTAssertTrue(pruned.contains("/tmp/cache/recent-1.png"))
        try store.verifyFTSIntegrity()
    }

    // MARK: - Active State TTL

    func testActiveStateTTLAndTypedSnapshots() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        try store.setActiveState(key: "custom", payloadJSON: "{\"ok\":true}", updatedAt: now)
        XCTAssertEqual(store.getActiveState(key: "custom", maxAgeSeconds: 10, now: now.addingTimeInterval(5)), "{\"ok\":true}")
        XCTAssertNil(store.getActiveState(key: "custom", maxAgeSeconds: 10, now: now.addingTimeInterval(15)))
        try store.clearActiveState(key: "custom")
        XCTAssertNil(store.getActiveState(key: "custom"))

        let meeting = ActiveMeetingSnapshot(
            isRecording: true,
            isPaused: false,
            title: "Standup",
            startedAt: now,
            elapsedSeconds: 120,
            recentTurns: [ActiveMeetingTurn(speaker: "You", startSeconds: 5, text: "Working on MCP.")]
        )
        try store.setActiveMeeting(meeting)
        XCTAssertEqual(store.activeMeeting(maxAgeSeconds: 60), meeting)
        try store.setActiveMeeting(nil)
        XCTAssertNil(store.activeMeeting(maxAgeSeconds: 60))

        let quill = ActiveQuillSnapshot(
            id: "q1",
            title: "Scratchpad",
            filePath: "/tmp/q1.md",
            tags: ["notes"],
            isPinned: false,
            wordCount: 2,
            bodyPreview: "Hello world",
            updatedAt: now
        )
        try store.setActiveQuillNote(quill)
        XCTAssertEqual(store.activeQuillNote(), quill)
    }

    // MARK: - Incremental Syncer

    func testIncrementalSyncerAllSourcesAndDeletion() throws {
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)

        let store = try ContextIndexStore(databaseURL: dbURL)
        let syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationLogURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir
        )

        // Seed dictation log (2 entries)
        let logStore = DictationLogStore(fileURL: dictationLogURL)
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        try logStore.append(DictationLogEntry(timestamp: t0, raw: "first dict", final: "First dictation."))
        try logStore.append(DictationLogEntry(timestamp: t0.addingTimeInterval(60), raw: "second dict", final: "Second dictation."))

        // Seed meeting markdown
        let meetingStore = MeetingStore(defaultDirectory: meetingsDir)
        let m1 = try meetingStore.save(MeetingDocument(
            title: "Design Sync",
            date: t0,
            durationSeconds: 300,
            participants: [MeetingParticipant(id: .you, name: "Jerome")],
            turns: [MeetingTurn(speaker: .you, startSeconds: 10, endSeconds: 20, text: "Let's finalize SQLite FTS5.")]
        ))

        // Seed Quill note
        let noteStore = NoteStore(defaultDirectory: notesDir)
        let n1 = try noteStore.createNote(title: "MCP Spec", body: "Local stdio server notes.", tags: ["mcp"], now: t0)

        // Seed minimal valid PNG header (24 bytes with width=640, height=480)
        let pngURL = screenshotsDir.appendingPathComponent("capture.png")
        try makeMinimalPNGHeader(width: 640, height: 480).write(to: pngURL)

        try syncer.syncIncremental()
        let stats1 = store.stats()
        XCTAssertEqual(stats1.dictationCount, 2)
        XCTAssertEqual(stats1.meetingCount, 1)
        XCTAssertEqual(stats1.noteCount, 1)
        XCTAssertEqual(stats1.captureCount, 1)
        XCTAssertNotNil(stats1.lastSyncedAt)
        XCTAssertEqual(store.searchTalonCaptures(limit: 5).first?.pixelWidth, 640)
        XCTAssertEqual(store.searchTalonCaptures(limit: 5).first?.pixelHeight, 480)

        // Re-running incremental sync is completely idempotent
        try syncer.syncIncremental()
        XCTAssertEqual(store.stats().dictationCount, 2)
        XCTAssertEqual(store.stats().captureCount, 1)

        // Wait briefly so mtime advances if filesystem has coarse timestamps, then modify note
        var updatedNote = n1
        updatedNote.body = "Updated stdio server notes with quantum token."
        updatedNote.updatedAt = t0.addingTimeInterval(120)
        try noteStore.save(updatedNote)

        // Shrink dictation log (keep only 1 entry)
        try logStore.prune(retention: .sevenDays, now: t0.addingTimeInterval(7 * 86_400 + 30))

        // Delete meeting file
        try FileManager.default.removeItem(at: m1.fileURL!)

        try syncer.syncIncremental()
        XCTAssertEqual(store.stats().dictationCount, 1)
        XCTAssertEqual(store.stats().meetingCount, 0)
        XCTAssertEqual(store.searchQuillNotes(query: "quantum").count, 1)

        // Clear dictation log completely
        try logStore.clear()
        try syncer.syncIncremental()
        XCTAssertEqual(store.stats().dictationCount, 0)

        // rebuildAll succeeds cleanly and keeps FTS integrity valid
        try syncer.rebuildAll()
        try store.verifyFTSIntegrity()
        XCTAssertEqual(store.stats().noteCount, 1)
    }

    func testSyncIfStaleRespectsInterval() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationLogURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir
        )
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let noteStore = NoteStore(defaultDirectory: notesDir)
        try noteStore.createNote(title: "First", body: "Alpha")

        try syncer.syncIfStale(minInterval: 60)
        XCTAssertEqual(store.stats().noteCount, 1)

        try noteStore.createNote(title: "Second", body: "Beta")
        // Within minInterval -> skipped
        try syncer.syncIfStale(minInterval: 60)
        XCTAssertEqual(store.stats().noteCount, 1)

        // With minInterval 0 -> syncs immediately
        try syncer.syncIfStale(minInterval: 0)
        XCTAssertEqual(store.stats().noteCount, 2)
    }

    func testConcurrentAccessSafety() async throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    let item = IndexedDictation(
                        id: "c-\(i)",
                        timestamp: Date().addingTimeInterval(TimeInterval(i)),
                        raw: "concurrent raw \(i)",
                        final: "Concurrent final \(i)"
                    )
                    try store.upsertDictation(item)
                    _ = store.searchDictations(query: "concurrent", limit: 10)
                    _ = store.stats()
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(store.stats().dictationCount, 20)
        try store.verifyFTSIntegrity()
    }

    func testUpsertReplaceKeepsFTS5InSyncAcrossAllTables() throws {
        let store = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Dictation
        try store.upsertDictation(IndexedDictation(id: "d1", timestamp: now, raw: "olddicttoken", final: "olddicttoken"))
        try store.upsertDictation(IndexedDictation(id: "d1", timestamp: now, raw: "newdicttoken", final: "newdicttoken"))
        XCTAssertTrue(store.searchDictations(query: "olddicttoken").isEmpty)
        XCTAssertEqual(store.searchDictations(query: "newdicttoken").map(\.id), ["d1"])

        // Meeting
        let meeting = IndexedMeetingSummary(
            id: "m1",
            filePath: "/tmp/m1.md",
            title: "oldmeettitle",
            date: now,
            durationSeconds: 60,
            participants: ["Alice"],
            preview: "old",
            modifiedAt: now
        )
        try store.upsertMeeting(meeting, fullBody: "oldmeettoken", inode: 1, size: 10, mtimeNs: 100)
        let meetingUpdated = IndexedMeetingSummary(
            id: "m1",
            filePath: "/tmp/m1.md",
            title: "newmeettitle",
            date: now,
            durationSeconds: 60,
            participants: ["Alice"],
            preview: "new",
            modifiedAt: now
        )
        try store.upsertMeeting(meetingUpdated, fullBody: "newmeettoken", inode: 1, size: 10, mtimeNs: 200)
        XCTAssertTrue(store.searchMeetings(query: "oldmeettoken").isEmpty)
        XCTAssertTrue(store.searchMeetings(query: "oldmeettitle").isEmpty)
        XCTAssertEqual(store.searchMeetings(query: "newmeettoken").map(\.id), ["m1"])

        // Quill note
        let noteOld = IndexedQuillNote(
            id: "n1",
            filePath: "/tmp/n1.md",
            title: "oldnotetitle",
            snippet: "old",
            tags: ["oldtag"],
            isPinned: false,
            wordCount: 1,
            createdAt: now,
            updatedAt: now,
            modifiedAt: now,
            body: "oldnotetoken"
        )
        let noteNew = IndexedQuillNote(
            id: "n1",
            filePath: "/tmp/n1.md",
            title: "newnotetitle",
            snippet: "new",
            tags: ["newtag"],
            isPinned: false,
            wordCount: 1,
            createdAt: now,
            updatedAt: now,
            modifiedAt: now,
            body: "newnotetoken"
        )
        try store.upsertQuillNote(noteOld, inode: 2, size: 10, mtimeNs: 100)
        try store.upsertQuillNote(noteNew, inode: 2, size: 10, mtimeNs: 200)
        XCTAssertTrue(store.searchQuillNotes(query: "oldnotetoken").isEmpty)
        XCTAssertTrue(store.searchQuillNotes(query: "oldnotetitle").isEmpty)
        XCTAssertEqual(store.searchQuillNotes(query: "newnotetoken").map(\.id), ["n1"])

        // Talon capture
        try store.upsertTalonCapture(TalonCaptureRecord(
            id: "t1",
            capturedAt: now,
            captureMode: "window",
            windowTitle: "oldtalonwindow",
            annotationText: "oldtalonnote"
        ))
        try store.upsertTalonCapture(TalonCaptureRecord(
            id: "t1",
            capturedAt: now,
            captureMode: "window",
            windowTitle: "newtalonwindow",
            annotationText: "newtalonnote"
        ))
        XCTAssertTrue(store.searchTalonCaptures(query: "oldtalonnote").isEmpty)
        XCTAssertTrue(store.searchTalonCaptures(query: "oldtalonwindow").isEmpty)
        XCTAssertEqual(store.searchTalonCaptures(query: "newtalonnote").map(\.id), ["t1"])

        try store.verifyFTSIntegrity()
    }

    func testSyncTalonScreenshotsDeduplicatesSymlinkedPaths() throws {
        try FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)
        let symlinkDir = root.appendingPathComponent("screenshots-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: screenshotsDir)

        let pngURL = screenshotsDir.appendingPathComponent("shot.png")
        try makeMinimalPNGHeader(width: 320, height: 240).write(to: pngURL)

        let store = try ContextIndexStore(databaseURL: dbURL)
        // Seed using the unresolved symlink path
        let unresolvedPath = symlinkDir.appendingPathComponent("shot.png").path
        try store.upsertTalonCapture(TalonCaptureRecord(
            id: "seeded-cap",
            capturedAt: Date(),
            captureMode: "window",
            filePath: unresolvedPath,
            wasSaved: true
        ))

        let syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationLogURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir
        )
        try syncer.syncTalonScreenshots()
        try syncer.syncTalonScreenshots()
        XCTAssertEqual(store.stats().captureCount, 1)

        // Also verify syncing through the symlink dir itself stays idempotent
        let symlinkSyncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationLogURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: symlinkDir
        )
        try symlinkSyncer.syncTalonScreenshots()
        XCTAssertEqual(store.stats().captureCount, 1)
    }

    func testAutoReopensWhenDatabaseDeletedOrReplacedExternally() throws {
        let storeA = try ContextIndexStore(databaseURL: dbURL)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        try storeA.upsertDictation(IndexedDictation(id: "d-old", timestamp: now, raw: "old", final: "Old"))
        try storeA.upsertTalonCapture(TalonCaptureRecord(
            id: "cap-old",
            capturedAt: now,
            captureMode: "window",
            windowTitle: "Old Window"
        ))
        XCTAssertEqual(storeA.stats().dictationCount, 1)
        XCTAssertEqual(storeA.stats().captureCount, 1)

        // Delete sqlite/wal/shm externally and open storeB (new inode) at the same path
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        let storeB = try ContextIndexStore(databaseURL: dbURL)
        XCTAssertEqual(storeB.stats().captureCount, 0)

        // Writing through stale storeA must transparently detect the replaced inode, reopen, and write to the new DB
        let newCapture = TalonCaptureRecord(
            id: "cap-new",
            capturedAt: now.addingTimeInterval(60),
            captureMode: "region",
            windowTitle: "Fresh Window",
            annotationText: "reopened cleanly"
        )
        try storeA.upsertTalonCapture(newCapture)

        XCTAssertEqual(storeA.stats().captureCount, 1)
        XCTAssertEqual(storeB.stats().captureCount, 1)
        XCTAssertEqual(storeA.searchTalonCaptures(query: "reopened").map(\.id), ["cap-new"])
        XCTAssertEqual(storeB.searchTalonCaptures(query: "reopened").map(\.id), ["cap-new"])
        try storeA.verifyFTSIntegrity()
        try storeB.verifyFTSIntegrity()
    }

    func testSyncIndexesTalonCacheDirectoryWithoutDuplication() throws {
        let cacheDir = root.appendingPathComponent("talon-captures", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let captureUUID = UUID()
        let cachedPNG = cacheDir.appendingPathComponent("\(captureUUID.uuidString).png")
        try makeMinimalPNGHeader(width: 1280, height: 720).write(to: cachedPNG)

        let store = try ContextIndexStore(databaseURL: dbURL)
        let syncer = ContextIndexSyncer(
            store: store,
            dictationLogURL: dictationLogURL,
            meetingsDirectory: meetingsDir,
            notesDirectory: notesDir,
            screenshotsDirectory: screenshotsDir
        )
        // Default talonCacheDirectory resolves to sibling "talon-captures"
        XCTAssertEqual(
            syncer.talonCacheDirectory?.resolvingSymlinksInPath().path,
            cacheDir.resolvingSymlinksInPath().path
        )

        try syncer.syncIncremental()
        try syncer.syncIncremental()
        try syncer.rebuildAll()

        let captures = store.searchTalonCaptures(limit: 10)
        XCTAssertEqual(captures.count, 1)
        XCTAssertEqual(captures[0].id, captureUUID.uuidString)
        XCTAssertEqual(captures[0].cachePath, cachedPNG.resolvingSymlinksInPath().standardizedFileURL.path)
        XCTAssertNil(captures[0].filePath)
        XCTAssertFalse(captures[0].wasSaved)
        XCTAssertEqual(captures[0].pixelWidth, 1280)
        XCTAssertEqual(captures[0].pixelHeight, 720)
        XCTAssertTrue(store.existingTalonPaths().contains(captures[0].cachePath!))
        try store.verifyFTSIntegrity()
    }

    // MARK: - Helpers

    private func makeMinimalPNGHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
            0x00, 0x00, 0x00, 0x0D,                         // IHDR length
            0x49, 0x48, 0x44, 0x52,                         // "IHDR"
        ]
        var w = width.bigEndian
        var h = height.bigEndian
        withUnsafeBytes(of: &w) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: [8, 6, 0, 0, 0, 0, 0, 0, 0])
        return Data(bytes)
    }
}
