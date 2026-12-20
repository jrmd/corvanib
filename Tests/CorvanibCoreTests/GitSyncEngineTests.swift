import XCTest
@testable import CorvanibCore

final class GitSyncEngineTests: XCTestCase {
    private var root: URL!
    private var runner: GitProcessRunner!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-gitsync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        runner = GitProcessRunner()
        try XCTSkipUnless(runner.isGitAvailable, "git binary not available")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func makeBareRemote(name: String = "remote.git", defaultBranch: String = "main") async throws -> URL {
        let remoteURL = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: remoteURL, withIntermediateDirectories: true)
        let initRes = try await runner.run(["init", "--bare", "-b", defaultBranch], in: remoteURL)
        if initRes.exitCode != 0 {
            try await runner.runChecked(["init", "--bare"], in: remoteURL)
            try await runner.runChecked(["symbolic-ref", "HEAD", "refs/heads/\(defaultBranch)"], in: remoteURL)
        }
        return remoteURL
    }

    private func makeConfig(
        repoName: String,
        remoteURL: URL?,
        branch: String = "main",
        syncMeetings: Bool = false,
        strategy: GitConflictStrategy = .keepBoth
    ) -> GitSyncConfig {
        let repoURL = root.appendingPathComponent(repoName, isDirectory: true)
        return GitSyncConfig(
            isEnabled: true,
            repositoryPath: repoURL.path,
            remoteURL: remoteURL?.path ?? "",
            remoteName: "origin",
            branch: branch,
            frequency: .every15Minutes,
            syncNotes: true,
            syncMeetings: syncMeetings,
            conflictStrategy: strategy,
            useKeychainToken: false
        )
    }

    private func makeEngine(host: String, now: Date = ISO8601DateFormatter().date(from: "2026-12-12T14:30:00Z")!) -> GitSyncEngine {
        GitSyncEngine(
            runner: runner,
            hostNameProvider: { host },
            nowProvider: { now }
        )
    }

    private func assertCleanGitStatus(in repoURL: URL, file: StaticString = #filePath, line: UInt = #line) async throws {
        let status = try await runner.runChecked(["status", "--porcelain"], in: repoURL)
        XCTAssertEqual(
            status.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            "",
            "Expected clean git working tree, got: \(status.stdout)",
            file: file,
            line: line
        )
    }

    private func assertNoConflictMarkers(in directory: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension.lowercased() == "md" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("<<<<<<<"), "Found conflict marker <<<<<<< in \(url.lastPathComponent)", file: file, line: line)
            XCTAssertFalse(text.contains("======="), "Found conflict marker ======= in \(url.lastPathComponent)", file: file, line: line)
            XCTAssertFalse(text.contains(">>>>>>>"), "Found conflict marker >>>>>>> in \(url.lastPathComponent)", file: file, line: line)
        }
    }

    // MARK: - 0. Models, AppStorage & Error Classification

    func testAppStorageDefaultSyncDirectoryAndModelDefaults() throws {
        let storage = AppStorage(baseDirectory: root)
        XCTAssertEqual(storage.defaultSyncDirectory(isDev: false).lastPathComponent, "Corvanib Sync")
        XCTAssertEqual(storage.defaultSyncDirectory(isDev: true).lastPathComponent, "Corvanib Sync (dev)")

        let config = GitSyncConfig()
        XCTAssertFalse(config.isEnabled)
        XCTAssertEqual(config.remoteName, "origin")
        XCTAssertEqual(config.branch, "main")
        XCTAssertEqual(config.frequency, .every15Minutes)
        XCTAssertTrue(config.syncNotes)
        XCTAssertFalse(config.syncMeetings)
        XCTAssertEqual(config.conflictStrategy, .keepBoth)
        XCTAssertFalse(config.useKeychainToken)
        XCTAssertEqual(config.notesDirectoryURL.lastPathComponent, "notes")
        XCTAssertEqual(config.meetingsDirectoryURL.lastPathComponent, "meetings")

        XCTAssertNil(GitSyncFrequency.manual.intervalSeconds)
        XCTAssertNil(GitSyncFrequency.onChange.intervalSeconds)
        XCTAssertEqual(GitSyncFrequency.every5Minutes.intervalSeconds, 300)
        XCTAssertEqual(GitSyncFrequency.every15Minutes.intervalSeconds, 900)
        XCTAssertEqual(GitSyncFrequency.every30Minutes.intervalSeconds, 1800)
        XCTAssertEqual(GitSyncFrequency.hourly.intervalSeconds, 3600)

        let encoded = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(GitSyncConfig.self, from: encoded)
        XCTAssertEqual(decoded, config)

        // Error classifier checks
        XCTAssertEqual(
            GitProcessRunner.classifyError(command: "git fetch", exitCode: 128, stderr: "fatal: Authentication failed for 'https://example.com/repo.git'"),
            .authenticationFailed("fatal: Authentication failed for 'https://example.com/repo.git'")
        )
        XCTAssertEqual(
            GitProcessRunner.classifyError(command: "git fetch", exitCode: 128, stderr: "fatal: unable to access 'https://example.com/repo.git': The requested URL returned error: 403"),
            .authenticationFailed("fatal: unable to access 'https://example.com/repo.git': The requested URL returned error: 403")
        )
        XCTAssertEqual(
            GitProcessRunner.classifyError(command: "git fetch", exitCode: 128, stderr: "fatal: unable to access 'https://example.com/repo.git': Could not resolve host: example.com"),
            .networkUnavailable("fatal: unable to access 'https://example.com/repo.git': Could not resolve host: example.com")
        )
        XCTAssertEqual(
            GitProcessRunner.classifyError(command: "git push", exitCode: 1, stderr: "! [rejected] main -> main (non-fast-forward)"),
            .remoteRejected("! [rejected] main -> main (non-fast-forward)")
        )
    }

    // MARK: - 1. Init, Initial Push, Test Connection & Fresh Clone onto Machine B

    func testInitPushTestConnectionAndCloneOntoMachineB() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        // Empty remote connection check
        let emptyCheck = await engineA.testConnection(remoteURL: bare.path)
        XCTAssertTrue(emptyCheck.isReachable)
        XCTAssertTrue(emptyCheck.isEmptyRemote)

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare)
        try await engineA.prepareRepository(config: configA)

        // Write a Quill note on Machine A
        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let t1 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let created = try storeA.createNote(
            title: "Welcome Note",
            body: "Hello from Machine A!",
            tags: ["work", "sync"],
            now: t1
        )

        let dirtyBefore = await engineA.hasLocalChanges(in: configA.repositoryURL)
        XCTAssertTrue(dirtyBefore)

        let outcomeA = try await engineA.sync(config: configA)
        XCTAssertEqual(outcomeA.status, .synced(pulledCommits: 0, pushedCommits: 1))
        try await assertCleanGitStatus(in: configA.repositoryURL)

        let dirtyAfter = await engineA.hasLocalChanges(in: configA.repositoryURL)
        XCTAssertFalse(dirtyAfter)

        // Populated remote connection check
        let populatedCheck = await engineB.testConnection(remoteURL: bare.path)
        XCTAssertTrue(populatedCheck.isReachable)
        XCTAssertFalse(populatedCheck.isEmptyRemote)
        XCTAssertEqual(populatedCheck.detectedBranch, "main")

        // Fresh clone onto Machine B
        let configB = makeConfig(repoName: "machine-b", remoteURL: bare)
        try await engineB.prepareRepository(config: configB)
        try await assertCleanGitStatus(in: configB.repositoryURL)

        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)
        let notesB = try storeB.listNotes()
        XCTAssertEqual(notesB.count, 1)
        XCTAssertEqual(notesB[0].id, created.id)
        XCTAssertEqual(notesB[0].title, "Welcome Note")
        XCTAssertEqual(notesB[0].tags, ["work", "sync"])

        // Unreachable remote returns isReachable == false cleanly
        let badCheck = await engineB.testConnection(remoteURL: root.appendingPathComponent("does-not-exist.git").path)
        XCTAssertFalse(badCheck.isReachable)
    }

    // MARK: - 2. Clean Two-Way Sync (Different Notes + Non-Overlapping Edits)

    func testCleanTwoWaySyncDifferentNotesAndNonOverlappingEdits() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare)
        try await engineA.prepareRepository(config: configA)

        let sharedID = UUID()
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T09:00:00Z")!
        let initialBody = [
            "Section 1: Intro",
            "Line 2",
            "Line 3",
            "Line 4",
            "Line 5",
            "Line 6",
            "Line 7",
            "Line 8",
            "Section 2: Outro",
        ].joined(separator: "\n")

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let saved = try storeA.save(NoteDocument(
            id: sharedID,
            title: "Shared Spec",
            body: initialBody,
            createdAt: t0,
            updatedAt: t0
        ))
        let filename = try XCTUnwrap(saved.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Machine A creates a new note and edits Section 1 of Shared Spec
        _ = try storeA.createNote(title: "Note From A", body: "Only A wrote this", now: t0)
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA.body = docA.body.replacingOccurrences(of: "Section 1: Intro", with: "Section 1: Intro (edited by A)")
        _ = try storeA.save(docA, touchUpdatedAt: false)
        let pushA = try await engineA.sync(config: configA)
        XCTAssertEqual(pushA.status, .synced(pulledCommits: 0, pushedCommits: 1))

        // Machine B creates its own note and edits Section 2 (far away from Section 1, keeping updated identical to avoid frontmatter line overlap)
        _ = try storeB.createNote(title: "Note From B", body: "Only B wrote this", now: t0)
        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = docB.body.replacingOccurrences(of: "Section 2: Outro", with: "Section 2: Outro (edited by B)")
        _ = try storeB.save(docB, touchUpdatedAt: false)

        // Machine B syncs: should cleanly auto-merge!
        let syncB = try await engineB.sync(config: configB)
        XCTAssertEqual(syncB.status, .synced(pulledCommits: 1, pushedCommits: 1))
        XCTAssertEqual(syncB.changedSections, [.notes])
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let mergedB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertTrue(mergedB.body.contains("Section 1: Intro (edited by A)"))
        XCTAssertTrue(mergedB.body.contains("Section 2: Outro (edited by B)"))

        // Machine A pulls the merge commit cleanly
        let syncA2 = try await engineA.sync(config: configA)
        XCTAssertEqual(syncA2.status, .synced(pulledCommits: 2, pushedCommits: 0))
        XCTAssertEqual(syncA2.changedSections, [.notes])

        let titlesA = Set(try storeA.listNotes().map(\.title))
        let titlesB = Set(try storeB.listNotes().map(\.title))
        XCTAssertEqual(titlesA, ["Shared Spec", "Note From A", "Note From B"])
        XCTAssertEqual(titlesA, titlesB)
    }

    // MARK: - 3. Overlapping Conflict with `.keepBoth` (Notes + Sync to Machine B)

    func testOverlappingNoteConflictKeepBothPreservesNewerAndCreatesTaggedConflictCopy() async throws {
        let bare = try await makeBareRemote()
        let conflictTime = ISO8601DateFormatter().date(from: "2026-12-12T15:45:00Z")!
        let engineA = makeEngine(host: "Mac-A", now: conflictTime)
        let engineB = makeEngine(host: "Mac-B", now: conflictTime)

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .keepBoth)
        try await engineA.prepareRepository(config: configA)

        let noteID = UUID()
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let tOlder = ISO8601DateFormatter().date(from: "2026-12-12T11:00:00Z")!
        let tNewer = ISO8601DateFormatter().date(from: "2026-12-12T12:00:00Z")!

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let initial = try storeA.save(NoteDocument(
            id: noteID,
            title: "Project Plan",
            body: "Status: Draft",
            createdAt: t0,
            updatedAt: t0,
            tags: ["roadmap"]
        ))
        let noteFilename = try XCTUnwrap(initial.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        // Clone to Machine B
        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .keepBoth)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Machine A writes NEWER edit and pushes to remote
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(noteFilename))
        docA.body = "Status: Approved by Machine A"
        docA.updatedAt = tNewer
        _ = try storeA.save(docA)
        _ = try await engineA.sync(config: configA)

        // Machine B writes OLDER conflicting edit to the exact same line and syncs
        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(noteFilename))
        docB.body = "Status: Alternative idea from Machine B"
        docB.updatedAt = tOlder
        _ = try storeB.save(docB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(outcomeB.changedSections, [.notes])

        let record = records[0]
        XCTAssertEqual(record.section, .notes)
        XCTAssertEqual(record.originalRelativePath, "notes/\(noteFilename)")
        XCTAssertEqual(record.originalTitle, "Project Plan")
        XCTAssertEqual(record.resolvedNoteID, noteID)
        XCTAssertNotNil(record.conflictCopyNoteID)
        XCTAssertNotEqual(record.conflictCopyNoteID, noteID)
        XCTAssertTrue(record.conflictCopyRelativePath.hasPrefix("notes/Project Plan (Conflict "))
        XCTAssertTrue(record.conflictCopyRelativePath.hasSuffix(".md"))

        // Zero conflict markers & clean working tree
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        // Newer version (Machine A's remote version) is kept at the original path
        let keptOnB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(noteFilename))
        XCTAssertEqual(keptOnB.id, noteID)
        XCTAssertEqual(keptOnB.body, "Status: Approved by Machine A")

        // Conflict copy holds the older (Machine B) version with fresh UUID, sync-conflict tag, and [[Project Plan]] wikilink
        let copyURLOnB = configB.repositoryURL.appendingPathComponent(record.conflictCopyRelativePath)
        let copyDocOnB = try storeB.load(at: copyURLOnB)
        XCTAssertEqual(copyDocOnB.id, record.conflictCopyNoteID)
        XCTAssertEqual(copyDocOnB.title, "Project Plan (Conflict)")
        XCTAssertEqual(copyDocOnB.tags, ["roadmap", "sync-conflict"])
        XCTAssertTrue(copyDocOnB.body.contains("> **Sync conflict copy** of [[Project Plan]]"))
        XCTAssertTrue(copyDocOnB.body.contains("Status: Alternative idea from Machine B"))

        // Sync back to Machine A: both original and conflict copy arrive cleanly with distinct UUIDs!
        let outcomeA2 = try await engineA.sync(config: configA)
        XCTAssertEqual(outcomeA2.changedSections, [.notes])
        try await assertCleanGitStatus(in: configA.repositoryURL)
        try assertNoConflictMarkers(in: configA.repositoryURL)

        let notesOnA = try storeA.listNotes()
        XCTAssertEqual(notesOnA.count, 2)
        XCTAssertEqual(Set(notesOnA.map(\.id)), Set([noteID, try XCTUnwrap(record.conflictCopyNoteID)]))
        XCTAssertTrue(notesOnA.contains(where: { $0.tags.contains("sync-conflict") && $0.title == "Project Plan (Conflict)" }))
    }

    // MARK: - 3b. Meeting Conflict with `.keepBoth`

    func testOverlappingMeetingConflictKeepBothCreatesDistinctMeetingID() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, syncMeetings: true, strategy: .keepBoth)
        try await engineA.prepareRepository(config: configA)

        let meetingID = UUID()
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let meetingStoreA = MeetingStore(defaultDirectory: configA.meetingsDirectoryURL)
        let saved = try meetingStoreA.save(MeetingDocument(
            id: meetingID,
            title: "Weekly Sync",
            date: t0,
            durationSeconds: 120,
            participants: [MeetingParticipant(id: .you, name: "Jerome")],
            turns: [MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 10, text: "Initial agenda")],
            trailingMarkdown: "## Summary\n\nOriginal summary"
        ))
        let filename = try XCTUnwrap(saved.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, syncMeetings: true, strategy: .keepBoth)
        try await engineB.prepareRepository(config: configB)
        let meetingStoreB = MeetingStore(defaultDirectory: configB.meetingsDirectoryURL)

        // Machine A edits summary & pushes
        var docA = try meetingStoreA.load(at: configA.meetingsDirectoryURL.appendingPathComponent(filename))
        docA.trailingMarkdown = "## Summary\n\nSummary from Machine A"
        _ = try meetingStoreA.save(docA)
        _ = try await engineA.sync(config: configA)

        // Machine B edits summary conflictingly & syncs
        var docB = try meetingStoreB.load(at: configB.meetingsDirectoryURL.appendingPathComponent(filename))
        docB.trailingMarkdown = "## Summary\n\nSummary from Machine B"
        _ = try meetingStoreB.save(docB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].section, .meetings)
        XCTAssertEqual(outcomeB.changedSections, [.meetings])
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let meetingsB = try meetingStoreB.listMeetings()
        XCTAssertEqual(meetingsB.count, 2)
        XCTAssertEqual(Set(meetingsB.map(\.id)).count, 2)
        XCTAssertTrue(meetingsB.contains(where: { $0.title == "Weekly Sync (Conflict)" }))
    }

    // MARK: - 4. `.preferLocal` and `.preferRemote` Conflict Strategies

    func testPreferLocalConflictStrategy() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .preferLocal)
        try await engineA.prepareRepository(config: configA)

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let note = try storeA.createNote(title: "Strategy Note", body: "Base line", now: t0)
        let filename = try XCTUnwrap(note.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .preferLocal)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Machine A pushes newer remote change
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA.body = "Remote A line"
        docA.updatedAt = t0.addingTimeInterval(600)
        _ = try storeA.save(docA)
        _ = try await engineA.sync(config: configA)

        // Machine B has local change and uses `.preferLocal`
        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = "Local B line"
        docB.updatedAt = t0.addingTimeInterval(60)
        _ = try storeB.save(docB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].conflictCopyRelativePath, "")
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let notesB = try storeB.listNotes()
        XCTAssertEqual(notesB.count, 1)
        let resolvedB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(resolvedB.body, "Local B line")

        // Machine A syncs and receives Local B's winning version
        _ = try await engineA.sync(config: configA)
        let syncedA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(syncedA.body, "Local B line")
    }

    func testPreferRemoteConflictStrategy() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .preferRemote)
        try await engineA.prepareRepository(config: configA)

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let note = try storeA.createNote(title: "Remote Wins", body: "Base line", now: t0)
        let filename = try XCTUnwrap(note.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .preferRemote)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Machine A pushes older remote change
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA.body = "Remote A line"
        docA.updatedAt = t0.addingTimeInterval(60)
        _ = try storeA.save(docA)
        _ = try await engineA.sync(config: configA)

        // Machine B has newer local change, but uses `.preferRemote`
        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = "Local B line"
        docB.updatedAt = t0.addingTimeInterval(600)
        _ = try storeB.save(docB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].conflictCopyRelativePath, "")
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let notesB = try storeB.listNotes()
        XCTAssertEqual(notesB.count, 1)
        let resolvedB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(resolvedB.body, "Remote A line")
    }

    // MARK: - 5. Modify/Delete Conflict Resolution

    func testModifyDeleteConflictKeepsModifiedFileUnderKeepBoth() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .keepBoth)
        try await engineA.prepareRepository(config: configA)

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let note = try storeA.createNote(title: "Ephemeral Note", body: "Original text", now: t0)
        let filename = try XCTUnwrap(note.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .keepBoth)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Machine A deletes the note and pushes
        try FileManager.default.removeItem(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        _ = try await engineA.sync(config: configA)

        // Machine B modifies the note and syncs (modify/delete conflict!)
        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = "Important edit on Machine B that must not be lost"
        _ = try storeB.save(docB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let survivingB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(survivingB.body, "Important edit on Machine B that must not be lost")

        // Machine A pulls and recovers the preserved modified file
        _ = try await engineA.sync(config: configA)
        let restoredA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(restoredA.body, "Important edit on Machine B that must not be lost")
    }

    // MARK: - 6. Self-Healing Recovery When `.git/MERGE_HEAD` Was Left Behind

    func testSelfHealingRecoversFromLeftoverMergeHead() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .keepBoth)
        try await engineA.prepareRepository(config: configA)

        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let note = try storeA.createNote(title: "Heal Me", body: "Version 0", now: t0)
        let filename = try XCTUnwrap(note.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .keepBoth)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // Create diverged commits so we can trigger a real interrupted merge on Machine B
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA.body = "Version A"
        docA.updatedAt = t0.addingTimeInterval(120)
        _ = try storeA.save(docA)
        _ = try await engineA.sync(config: configA)

        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = "Version B"
        docB.updatedAt = t0.addingTimeInterval(60)
        _ = try storeB.save(docB)
        try await runner.runChecked(["add", "-A"], in: configB.repositoryURL)
        try await runner.runChecked(["-c", "commit.gpgsign=false", "commit", "-m", "Local B"], in: configB.repositoryURL)

        // Start a real merge that leaves `.git/MERGE_HEAD` + conflict markers on disk (simulating a crash!)
        try await runner.runChecked(["fetch", "origin", "main"], in: configB.repositoryURL)
        let brokenMerge = try await runner.run(["merge", "origin/main"], in: configB.repositoryURL)
        XCTAssertNotEqual(brokenMerge.exitCode, 0)
        let mergeHeadURL = configB.repositoryURL.appendingPathComponent(".git/MERGE_HEAD")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mergeHeadURL.path))

        // Now run `engineB.sync`: self-healing should abort the stuck merge and complete a clean sync!
        let healedOutcome = try await engineB.sync(config: configB)
        if case .resolvedConflicts(let records) = healedOutcome.status {
            XCTAssertEqual(records.count, 1)
        } else {
            XCTFail("Expected .resolvedConflicts after healing, got \(healedOutcome.status)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mergeHeadURL.path))
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)
    }

    // MARK: - 7. `syncMeetings = false` vs `true` `.gitignore` Enforcement

    func testSyncMeetingsGitignoreEnforcementAndPreservesUserRules() async throws {
        let bare = try await makeBareRemote()
        let engineA = makeEngine(host: "Mac-A")
        let engineB = makeEngine(host: "Mac-B")

        var configA = makeConfig(repoName: "machine-a", remoteURL: bare, syncMeetings: false)
        try await engineA.prepareRepository(config: configA)

        // Prepend a custom user rule to `.gitignore`
        let gitignoreURL = configA.repositoryURL.appendingPathComponent(".gitignore")
        let originalIgnore = try String(contentsOf: gitignoreURL, encoding: .utf8)
        let withUserRule = "# My custom rule\nscratch/\n\n" + originalIgnore
        try Data(withUserRule.utf8).write(to: gitignoreURL, options: .atomic)

        // Create both a note and a meeting inside the repo while `syncMeetings == false`
        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        _ = try storeA.createNote(title: "Synced Note", body: "Should sync")

        let meetingStoreA = MeetingStore(defaultDirectory: configA.meetingsDirectoryURL)
        _ = try meetingStoreA.save(MeetingDocument(title: "Private Standup", turns: [
            MeetingTurn(speaker: .you, startSeconds: 0, endSeconds: 5, text: "Keep local initially")
        ]))

        _ = try await engineA.sync(config: configA)

        // Verify user rule is preserved and `meetings/` is ignored (not in git tree!)
        let ignoreAfterOff = try String(contentsOf: gitignoreURL, encoding: .utf8)
        XCTAssertTrue(ignoreAfterOff.contains("scratch/"))
        XCTAssertTrue(ignoreAfterOff.contains("meetings/"))

        let trackedWhenOff = try await runner.runChecked(["ls-files"], in: configA.repositoryURL).stdout
        XCTAssertTrue(trackedWhenOff.contains("notes/Synced Note.md"))
        XCTAssertFalse(trackedWhenOff.contains("meetings/"))

        // Clone onto Machine B: no meetings folder synced
        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, syncMeetings: true)
        try await engineB.prepareRepository(config: configB)
        let meetingsOnBInitially = try MeetingStore(defaultDirectory: configB.meetingsDirectoryURL).listMeetings()
        XCTAssertEqual(meetingsOnBInitially.count, 0)

        // Now enable `syncMeetings = true` on Machine A and sync
        configA.syncMeetings = true
        _ = try await engineA.sync(config: configA)

        let ignoreAfterOn = try String(contentsOf: gitignoreURL, encoding: .utf8)
        XCTAssertTrue(ignoreAfterOn.contains("scratch/"))
        XCTAssertFalse(ignoreAfterOn.contains("meetings/"))

        let trackedWhenOn = try await runner.runChecked(["ls-files"], in: configA.repositoryURL).stdout
        XCTAssertTrue(trackedWhenOn.contains("meetings/"))

        // Machine B pulls and receives the meeting!
        let outcomeB = try await engineB.sync(config: configB)
        XCTAssertEqual(outcomeB.changedSections, [.meetings])
        let meetingsOnBAfter = try MeetingStore(defaultDirectory: configB.meetingsDirectoryURL).listMeetings()
        XCTAssertEqual(meetingsOnBAfter.count, 1)
        XCTAssertEqual(meetingsOnBAfter[0].title, "Private Standup")
    }

    // MARK: - 8. Non-Destructive Migration from Existing Notes Directory

    func testNonDestructiveMigrationOfExistingNotes() async throws {
        let bare = try await makeBareRemote()
        let engine = makeEngine(host: "Mac-A")

        let legacyNotesDir = root.appendingPathComponent("legacy-notes", isDirectory: true)
        let legacyStore = NoteStore(defaultDirectory: legacyNotesDir)
        _ = try legacyStore.createNote(title: "Existing Note", body: "From legacy folder")
        _ = try legacyStore.createNote(title: "Collision Note", body: "Legacy version that must not overwrite")
        // Non-markdown files should not be copied
        try Data("ignore me".utf8).write(to: legacyNotesDir.appendingPathComponent("random.txt"))

        let config = makeConfig(repoName: "sync-repo", remoteURL: bare)
        // Pre-populate one colliding note in repo/notes before prepareRepository
        try FileManager.default.createDirectory(at: config.notesDirectoryURL, withIntermediateDirectories: true)
        let repoStore = NoteStore(defaultDirectory: config.notesDirectoryURL)
        _ = try repoStore.createNote(title: "Collision Note", body: "Pre-existing repo version")

        try await engine.prepareRepository(config: config, existingNotesDir: legacyNotesDir)

        let migratedNotes = try repoStore.listNotes()
        XCTAssertEqual(Set(migratedNotes.map(\.title)), ["Existing Note", "Collision Note"])

        let collision = try repoStore.load(at: config.notesDirectoryURL.appendingPathComponent("Collision Note.md"))
        XCTAssertEqual(collision.body, "Pre-existing repo version")
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.notesDirectoryURL.appendingPathComponent("random.txt").path))

        // Original legacy folder remains intact (non-destructive copy)
        XCTAssertEqual(try legacyStore.listNotes().count, 2)
    }

    // MARK: - 9. Idempotent No-Op `.upToDate` Sync & Local-Only Mode

    func testIdempotentUpToDateSyncAndLocalOnlyMode() async throws {
        let bare = try await makeBareRemote()
        let engine = makeEngine(host: "Mac-A")

        let config = makeConfig(repoName: "machine-a", remoteURL: bare)
        try await engine.prepareRepository(config: config)

        let store = NoteStore(defaultDirectory: config.notesDirectoryURL)
        _ = try store.createNote(title: "Stable Note", body: "Unchanged content")

        let first = try await engine.sync(config: config)
        XCTAssertEqual(first.status, .synced(pulledCommits: 0, pushedCommits: 1))

        let headAfterFirst = try await runner.runChecked(["rev-parse", "HEAD"], in: config.repositoryURL).stdout

        // Second sync with zero changes must be a no-op `.upToDate`
        let second = try await engine.sync(config: config)
        XCTAssertEqual(second.status, .upToDate)
        XCTAssertTrue(second.changedSections.isEmpty)

        let headAfterSecond = try await runner.runChecked(["rev-parse", "HEAD"], in: config.repositoryURL).stdout
        XCTAssertEqual(headAfterFirst, headAfterSecond)

        // Local-only mode (empty remoteURL) commits locally and returns `.upToDate` on repeat
        let localConfig = makeConfig(repoName: "local-only", remoteURL: nil)
        try await engine.prepareRepository(config: localConfig)
        let localStore = NoteStore(defaultDirectory: localConfig.notesDirectoryURL)
        _ = try localStore.createNote(title: "Local Draft", body: "Versioned locally")

        let localFirst = try await engine.sync(config: localConfig)
        XCTAssertEqual(localFirst.status, .synced(pulledCommits: 0, pushedCommits: 0))
        try await assertCleanGitStatus(in: localConfig.repositoryURL)

        let localSecond = try await engine.sync(config: localConfig)
        XCTAssertEqual(localSecond.status, .upToDate)
    }

    // MARK: - 10. Unicode Filenames, Timestamp Tie-Breaker & Collision-Safe Conflict Copies

    func testUnicodeFilenameConflictTiePrefersLocalAndCollisionSafeCopyNames() async throws {
        let bare = try await makeBareRemote()
        let fixedNow = ISO8601DateFormatter().date(from: "2026-12-12T16:00:00Z")!
        let engineA = makeEngine(host: "Mac-A", now: fixedNow)
        let engineB = makeEngine(host: "Mac-B", now: fixedNow)

        let configA = makeConfig(repoName: "machine-a", remoteURL: bare, strategy: .keepBoth)
        try await engineA.prepareRepository(config: configA)

        let t0 = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
        let tTie = ISO8601DateFormatter().date(from: "2026-12-12T11:00:00Z")!
        let storeA = NoteStore(defaultDirectory: configA.notesDirectoryURL)
        let saved = try storeA.createNote(title: "Café Résumé (v1)", body: "Initial draft", now: t0)
        let filename = try XCTUnwrap(saved.fileURL?.lastPathComponent)
        _ = try await engineA.sync(config: configA)

        let configB = makeConfig(repoName: "machine-b", remoteURL: bare, strategy: .keepBoth)
        try await engineB.prepareRepository(config: configB)
        let storeB = NoteStore(defaultDirectory: configB.notesDirectoryURL)

        // First conflict with exact timestamp tie -> local (Machine B) must win at original path!
        var docA = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA.body = "Remote A edit 1"
        docA.updatedAt = tTie
        _ = try storeA.save(docA)
        _ = try await engineA.sync(config: configA)

        var docB = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB.body = "Local B edit 1"
        docB.updatedAt = tTie
        _ = try storeB.save(docB)

        let firstConflict = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let firstRecords) = firstConflict.status, firstRecords.count == 1 else {
            return XCTFail("Expected 1 resolved conflict, got \(firstConflict.status)")
        }
        let kept1 = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        XCTAssertEqual(kept1.body, "Local B edit 1")

        // Sync A to get first conflict resolution, then create a SECOND conflict in the exact same minute!
        _ = try await engineA.sync(config: configA)

        var docA2 = try storeA.load(at: configA.notesDirectoryURL.appendingPathComponent(filename))
        docA2.body = "Remote A edit 2"
        docA2.updatedAt = tTie.addingTimeInterval(30)
        _ = try storeA.save(docA2)
        _ = try await engineA.sync(config: configA)

        var docB2 = try storeB.load(at: configB.notesDirectoryURL.appendingPathComponent(filename))
        docB2.body = "Local B edit 2"
        docB2.updatedAt = tTie.addingTimeInterval(30)
        _ = try storeB.save(docB2)

        let secondConflict = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let secondRecords) = secondConflict.status, secondRecords.count == 1 else {
            return XCTFail("Expected 1 resolved conflict on second round, got \(secondConflict.status)")
        }
        XCTAssertNotEqual(firstRecords[0].conflictCopyRelativePath, secondRecords[0].conflictCopyRelativePath)
        XCTAssertTrue(secondRecords[0].conflictCopyRelativePath.hasSuffix("-2.md"))
        try await assertCleanGitStatus(in: configB.repositoryURL)
        try assertNoConflictMarkers(in: configB.repositoryURL)
        XCTAssertEqual(try storeB.listNotes().count, 3)

        // Verify Keychain store dev/release service naming without touching real Keychain items
        let releaseStore = GitKeychainTokenStore(isDev: false)
        let devStore = GitKeychainTokenStore(isDev: true)
        XCTAssertEqual(releaseStore.service, "com.bonusobjective.corvanib.gitsync")
        XCTAssertEqual(devStore.service, "com.bonusobjective.corvanib.gitsync.dev")
        XCTAssertEqual(releaseStore.account, "https-pat")
    }
}
