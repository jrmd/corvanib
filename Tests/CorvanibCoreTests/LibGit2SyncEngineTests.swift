import Clibgit2
import Foundation
import XCTest
@testable import CorvanibCore

final class LibGit2SyncEngineTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        git_libgit2_init()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-libgit2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// Creates a bare Git repository using `libgit2` directly (no `git` subprocesses) and returns its `file://` URL string.
    private func makeBareRemote(name: String = "remote.git", defaultBranch: String = "main") throws -> (url: URL, fileURLString: String) {
        let remoteURL = root.appendingPathComponent(name, isDirectory: true)
        var opts = git_repository_init_options()
        git_repository_init_options_init(&opts, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION))
        opts.flags = GIT_REPOSITORY_INIT_BARE.rawValue | GIT_REPOSITORY_INIT_MKPATH.rawValue

        var repoPtr: OpaquePointer?
        let code: Int32 = defaultBranch.withCString { cBranch in
            opts.initial_head = cBranch
            return remoteURL.path.withCString { cPath in
                git_repository_init_ext(&repoPtr, cPath, &opts)
            }
        }
        XCTAssertEqual(code, 0, "Failed to init bare repo")
        if let repoPtr { git_repository_free(repoPtr) }
        return (remoteURL, remoteURL.absoluteString)
    }

    private func makeConfig(
        repoName: String,
        remoteURLString: String,
        branch: String = "main",
        strategy: GitConflictStrategy = .keepBoth
    ) -> GitSyncConfig {
        let repoURL = root.appendingPathComponent(repoName, isDirectory: true)
        return GitSyncConfig(
            isEnabled: true,
            repositoryPath: repoURL.path,
            remoteURL: remoteURLString,
            remoteName: "origin",
            branch: branch,
            frequency: .every15Minutes,
            syncNotes: true,
            syncMeetings: false,
            conflictStrategy: strategy,
            useKeychainToken: false
        )
    }

    private func makeEngine(
        device: String,
        now: Date = ISO8601DateFormatter().date(from: "2026-12-12T14:30:00Z")!
    ) -> LibGit2SyncEngine {
        LibGit2SyncEngine(
            deviceNameProvider: { device },
            nowProvider: { now },
            knownHostsDefaultsSuiteName: "com.bonusobjective.corvanib.tests.\(UUID().uuidString)"
        )
    }

    private func writeNote(
        _ doc: NoteDocument,
        filename: String,
        in config: GitSyncConfig
    ) throws -> URL {
        let url = config.notesDirectoryURL.appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: config.notesDirectoryURL, withIntermediateDirectories: true)
        let encoded = NoteMarkdownCodec.encode(doc)
        try Data(encoded.utf8).write(to: url, options: .atomic)
        return url
    }

    private func readNote(at url: URL) throws -> NoteDocument {
        let text = try String(contentsOf: url, encoding: .utf8)
        return NoteMarkdownCodec.decode(text, fileURL: url)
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

    private func headCommitParentCount(in repoURL: URL) throws -> UInt32 {
        var repoPtr: OpaquePointer?
        XCTAssertEqual(repoURL.path.withCString { git_repository_open(&repoPtr, $0) }, 0)
        let repo = try XCTUnwrap(repoPtr)
        defer { git_repository_free(repo) }

        var headRef: OpaquePointer?
        XCTAssertEqual(git_repository_head(&headRef, repo), 0)
        let ref = try XCTUnwrap(headRef)
        defer { git_reference_free(ref) }

        var objPtr: OpaquePointer?
        XCTAssertEqual(git_reference_peel(&objPtr, ref, GIT_OBJECT_COMMIT), 0)
        let obj = try XCTUnwrap(objPtr)
        defer { git_object_free(obj) }

        return git_commit_parentcount(obj)
    }

    /// Commits arbitrary files (e.g., `meetings/...` and `.gitignore` as macOS Corvanib would) and pushes to the bare remote using `libgit2`.
    private func commitAndPushFromSimulatedMacOS(
        repoURL: URL,
        remoteURLString: String,
        branch: String = "main",
        files: [String: String]
    ) throws {
        let fm = FileManager.default
        var repoPtr: OpaquePointer?
        if fm.fileExists(atPath: repoURL.appendingPathComponent(".git").path) {
            XCTAssertEqual(repoURL.path.withCString { git_repository_open(&repoPtr, $0) }, 0)
        } else {
            var cloneOpts = git_clone_options()
            git_clone_options_init(&cloneOpts, UInt32(GIT_CLONE_OPTIONS_VERSION))
            let cloneCode = remoteURLString.withCString { cRemote in
                repoURL.path.withCString { cPath in
                    git_clone(&repoPtr, cRemote, cPath, &cloneOpts)
                }
            }
            XCTAssertEqual(cloneCode, 0, "Simulated macOS clone failed")
        }
        let repo = try XCTUnwrap(repoPtr)
        defer { git_repository_free(repo) }

        for (relPath, contents) in files {
            let fileURL = repoURL.appendingPathComponent(relPath)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: fileURL, options: .atomic)
        }

        var indexPtr: OpaquePointer?
        XCTAssertEqual(git_repository_index(&indexPtr, repo), 0)
        let index = try XCTUnwrap(indexPtr)
        defer { git_index_free(index) }

        for relPath in files.keys.sorted() {
            XCTAssertEqual(relPath.withCString { git_index_add_bypath(index, $0) }, 0)
        }
        XCTAssertEqual(git_index_write(index), 0)

        var treeOID = git_oid()
        XCTAssertEqual(git_index_write_tree(&treeOID, index), 0)
        var treePtr: OpaquePointer?
        XCTAssertEqual(git_tree_lookup(&treePtr, repo, &treeOID), 0)
        let tree = try XCTUnwrap(treePtr)
        defer { git_tree_free(tree) }

        var sigPtr: UnsafeMutablePointer<git_signature>?
        XCTAssertEqual(git_signature_new(&sigPtr, "Corvanib Mac", "corvanib@local", 1_797_085_800, 0), 0)
        let sig = try XCTUnwrap(sigPtr)
        defer { git_signature_free(sig) }

        var parentCommit: OpaquePointer?
        if git_repository_head_unborn(repo) == 0 {
            var headRef: OpaquePointer?
            if git_repository_head(&headRef, repo) == 0, let ref = headRef {
                defer { git_reference_free(ref) }
                _ = git_reference_peel(&parentCommit, ref, GIT_OBJECT_COMMIT)
            }
        }
        defer { if let parentCommit { git_commit_free(parentCommit) } }

        var commitOID = git_oid()
        if let parentCommit {
            var parents: [OpaquePointer?] = [parentCommit]
            let cCode = parents.withUnsafeMutableBufferPointer { buf in
                git_commit_create(&commitOID, repo, "HEAD", sig, sig, nil, "Corvanib Mac sync", tree, 1, buf.baseAddress)
            }
            XCTAssertEqual(cCode, 0)
        } else {
            let cCode = git_commit_create(&commitOID, repo, "HEAD", sig, sig, nil, "Corvanib Mac sync", tree, 0, nil)
            XCTAssertEqual(cCode, 0)
        }

        var remotePtr: OpaquePointer?
        XCTAssertEqual(git_remote_lookup(&remotePtr, repo, "origin"), 0)
        let remote = try XCTUnwrap(remotePtr)
        defer { git_remote_free(remote) }

        var pushOpts = git_push_options()
        git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))
        pushOpts.callbacks.push_update_reference = { _, status, _ in
            return status == nil ? 0 : GIT_ENONFASTFORWARD.rawValue
        }
        let refspec = "refs/heads/\(branch):refs/heads/\(branch)"
        var cSpec = strdup(refspec)
        defer { free(cSpec) }
        let pushResult: Int32 = withUnsafeMutablePointer(to: &cSpec) { ptr in
            var strArray = git_strarray(strings: ptr, count: 1)
            return git_remote_push(remote, &strArray, &pushOpts)
        }
        XCTAssertEqual(pushResult, 0)
    }

    // MARK: - 1. SSH Key Store & OpenSSH Ed25519 Format Verification

    func testGenerateEd25519KeyPairAndExtractRoundTrip() throws {
        let keyPair = GitSSHKeyStore.generateEd25519KeyPair(comment: "quill@ios")

        XCTAssertTrue(keyPair.publicKey.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(keyPair.publicKey.hasSuffix(" quill@ios"))
        XCTAssertTrue(keyPair.privateKeyPEM.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        XCTAssertTrue(keyPair.privateKeyPEM.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
        XCTAssertNil(keyPair.passphrase)
        XCTAssertTrue(keyPair.fingerprintSHA256.hasPrefix("SHA256:"))
        XCTAssertFalse(keyPair.fingerprintSHA256.contains("="))

        // Verify 70-char line wrapping of inner Base64 PEM lines.
        let pemLines = keyPair.privateKeyPEM
            .split(separator: "\n")
            .dropFirst()
            .dropLast()
        XCTAssertFalse(pemLines.isEmpty)
        for line in pemLines.dropLast() {
            XCTAssertEqual(line.count, 70, "OpenSSH PEM body lines must wrap at 70 characters")
        }
        XCTAssertLessThanOrEqual(pemLines.last?.count ?? 0, 70)

        // Round-trip extraction from the private key PEM.
        let extracted = GitSSHKeyStore.extractPublicKeyAndFingerprint(from: keyPair.privateKeyPEM)
        XCTAssertEqual(extracted.publicKey, keyPair.publicKey)
        XCTAssertEqual(extracted.fingerprint, keyPair.fingerprintSHA256)
        XCTAssertEqual(GitSSHKeyStore.fingerprintSHA256(forPublicKey: keyPair.publicKey), keyPair.fingerprintSHA256)

        // Unrecognized / non-Ed25519 / encrypted inputs gracefully return (nil, nil).
        let garbage = GitSSHKeyStore.extractPublicKeyAndFingerprint(from: "not a key")
        XCTAssertNil(garbage.publicKey)
        XCTAssertNil(garbage.fingerprint)

        let rsaPEM = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAtest
        -----END RSA PRIVATE KEY-----
        """
        let rsaResult = GitSSHKeyStore.extractPublicKeyAndFingerprint(from: rsaPEM)
        XCTAssertNil(rsaResult.publicKey)
        XCTAssertNil(rsaResult.fingerprint)
    }

    #if os(macOS)
    func testGeneratedEd25519KeyVerifiedByRealOpenSSHKeygen() throws {
        let sshKeygenPath = "/usr/bin/ssh-keygen"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: sshKeygenPath), "ssh-keygen not available")

        let keyPair = GitSSHKeyStore.generateEd25519KeyPair(comment: "quill@ios")
        let keyURL = root.appendingPathComponent("id_ed25519_quill")
        let pubURL = root.appendingPathComponent("id_ed25519_quill.pub")

        let created = FileManager.default.createFile(
            atPath: keyURL.path,
            contents: Data(keyPair.privateKeyPEM.utf8),
            attributes: [.posixPermissions: 0o600]
        )
        XCTAssertTrue(created)
        try Data((keyPair.publicKey + "\n").utf8).write(to: pubURL, options: .atomic)

        // 1. Verify `ssh-keygen -y -f <tmpKey>` derives the exact same Ed25519 public key!
        let deriveProcess = Process()
        deriveProcess.executableURL = URL(fileURLWithPath: sshKeygenPath)
        deriveProcess.arguments = ["-y", "-f", keyURL.path]
        let derivePipe = Pipe()
        deriveProcess.standardOutput = derivePipe
        deriveProcess.standardError = Pipe()
        try deriveProcess.run()
        deriveProcess.waitUntilExit()
        XCTAssertEqual(deriveProcess.terminationStatus, 0, "ssh-keygen -y rejected our generated Ed25519 private key!")

        let derivedOutput = String(
            data: derivePipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // `ssh-keygen -y` outputs "<type> <base64> <comment>" (or without comment on older OpenSSH).
        // Compare both full string (when comment present) and exact "<type> <base64>" wire key byte-for-byte.
        let expectedParts = keyPair.publicKey.split(separator: " ")
        let derivedParts = derivedOutput.split(separator: " ")
        XCTAssertGreaterThanOrEqual(derivedParts.count, 2)
        XCTAssertEqual(derivedParts[0], expectedParts[0])
        XCTAssertEqual(derivedParts[1], expectedParts[1], "Derived OpenSSH public key blob must match byte-for-byte")
        if derivedParts.count >= 3 {
            XCTAssertEqual(derivedOutput, keyPair.publicKey)
        }

        // 2. Verify `ssh-keygen -lf <tmpPub>` reports the exact same SHA-256 fingerprint!
        let fpProcess = Process()
        fpProcess.executableURL = URL(fileURLWithPath: sshKeygenPath)
        fpProcess.arguments = ["-lf", pubURL.path]
        let fpPipe = Pipe()
        fpProcess.standardOutput = fpPipe
        fpProcess.standardError = Pipe()
        try fpProcess.run()
        fpProcess.waitUntilExit()
        XCTAssertEqual(fpProcess.terminationStatus, 0)

        let fpOutput = String(
            data: fpPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(
            fpOutput.contains(keyPair.fingerprintSHA256),
            "Expected ssh-keygen -lf output '\(fpOutput)' to contain fingerprint '\(keyPair.fingerprintSHA256)'"
        )

        // 3. Also verify encrypted OpenSSH private key gracefully returns (nil, nil) from extractPublicKeyAndFingerprint.
        let encKeyURL = root.appendingPathComponent("id_ed25519_encrypted")
        let encProcess = Process()
        encProcess.executableURL = URL(fileURLWithPath: sshKeygenPath)
        encProcess.arguments = ["-t", "ed25519", "-N", "test-passphrase-123", "-C", "enc@test", "-f", encKeyURL.path, "-q"]
        try encProcess.run()
        encProcess.waitUntilExit()
        XCTAssertEqual(encProcess.terminationStatus, 0)

        let encryptedPEM = try String(contentsOf: encKeyURL, encoding: .utf8)
        let extractedEncrypted = GitSSHKeyStore.extractPublicKeyAndFingerprint(from: encryptedPEM)
        XCTAssertNil(extractedEncrypted.publicKey)
        XCTAssertNil(extractedEncrypted.fingerprint)
    }
    #endif

    func testSSHKeyStoreServiceNamingAndCredentialsDefaults() {
        let prodStore = GitSSHKeyStore(isDev: false)
        XCTAssertEqual(prodStore.service, "com.bonusobjective.corvanib.gitsync.ssh")
        let devStore = GitSSHKeyStore(isDev: true)
        XCTAssertEqual(devStore.service, "com.bonusobjective.corvanib.gitsync.ssh.dev")

        let defaultCreds = GitCredentials()
        XCTAssertNil(defaultCreds.httpsToken)
        XCTAssertNil(defaultCreds.sshKeyPair)
        XCTAssertEqual(defaultCreds.sshUsername, "git")
    }

    // MARK: - 2. Init, Initial Push, Test Connection & Fresh Clone onto Device B

    func testInitPushTestConnectionAndFreshCloneOntoDeviceB() async throws {
        let (_, bareFileURL) = try makeBareRemote()
        let engineA = makeEngine(device: "iPhone-A")
        let engineB = makeEngine(device: "iPad-B")

        // Empty remote probe via `testConnection`.
        let emptyResult = await engineA.testConnection(remoteURL: bareFileURL)
        XCTAssertTrue(emptyResult.isReachable)
        XCTAssertTrue(emptyResult.isEmptyRemote)

        // Invalid/empty remote URL probe.
        let invalidResult = await engineA.testConnection(remoteURL: "   ")
        XCTAssertFalse(invalidResult.isReachable)

        // Prepare Device A with an existing notes directory to migrate non-destructively.
        let existingNotesDir = root.appendingPathComponent("legacy-notes", isDirectory: true)
        try FileManager.default.createDirectory(at: existingNotesDir, withIntermediateDirectories: true)
        let migratedNote = NoteDocument(
            title: "Welcome to Quill",
            body: "Initial synced note from Device A.",
            createdAt: Date(timeIntervalSince1970: 1_797_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_000_000),
            tags: ["welcome"]
        )
        try Data(NoteMarkdownCodec.encode(migratedNote).utf8).write(
            to: existingNotesDir.appendingPathComponent("Welcome to Quill.md"),
            options: .atomic
        )

        let configA = makeConfig(repoName: "device-a", remoteURLString: bareFileURL)
        try await engineA.prepareRepository(config: configA, existingNotesDir: existingNotesDir)

        let hasChangesBeforeSync = await engineA.hasLocalChanges(in: configA.repositoryURL)
        XCTAssertTrue(hasChangesBeforeSync)

        let pushOutcome = try await engineA.sync(config: configA)
        XCTAssertEqual(pushOutcome.status, .synced(pulledCommits: 0, pushedCommits: 1))

        let hasChangesAfterSync = await engineA.hasLocalChanges(in: configA.repositoryURL)
        XCTAssertFalse(hasChangesAfterSync)

        // Populated remote probe detects `main`.
        let populatedResult = await engineB.testConnection(remoteURL: bareFileURL)
        XCTAssertTrue(populatedResult.isReachable)
        XCTAssertFalse(populatedResult.isEmptyRemote)
        XCTAssertEqual(populatedResult.detectedBranch, "main")

        // Fresh clone onto Device B.
        let configB = makeConfig(repoName: "device-b", remoteURLString: bareFileURL)
        try await engineB.prepareRepository(config: configB)

        let clonedNoteURL = configB.notesDirectoryURL.appendingPathComponent("Welcome to Quill.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: clonedNoteURL.path))
        let clonedDoc = try readNote(at: clonedNoteURL)
        XCTAssertEqual(clonedDoc.id, migratedNote.id)
        XCTAssertEqual(clonedDoc.title, "Welcome to Quill")
        XCTAssertEqual(clonedDoc.body, "Initial synced note from Device A.")
        XCTAssertEqual(clonedDoc.tags, ["welcome"])

        // Idempotent sync on Device B returns `.upToDate`.
        let upToDateOutcome = try await engineB.sync(config: configB)
        XCTAssertEqual(upToDateOutcome.status, .upToDate)
    }

    // MARK: - 3. Two-Way Clean Sync (Different Notes + Non-Overlapping Edits to Same Note)

    func testTwoWayCleanSyncDifferentNotesAndNonOverlappingSameNote() async throws {
        let (_, bareFileURL) = try makeBareRemote()
        let engineA = makeEngine(device: "iPhone-A")
        let engineB = makeEngine(device: "iPad-B")

        let configA = makeConfig(repoName: "device-a", remoteURLString: bareFileURL)
        let configB = makeConfig(repoName: "device-b", remoteURLString: bareFileURL)

        let sharedID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let baseNote = NoteDocument(
            id: sharedID,
            title: "Project Roadmap",
            body: """
            ## Phase 1
            - Item A
            - Item B

            ## Phase 2
            - Context line 1
            - Context line 2
            - Context line 3
            - Context line 4

            ## Phase 3
            - Final step
            """,
            createdAt: t0,
            updatedAt: t0
        )

        try await engineA.prepareRepository(config: configA)
        _ = try writeNote(baseNote, filename: "Project Roadmap.md", in: configA)
        _ = try await engineA.sync(config: configA)
        try await engineB.prepareRepository(config: configB)

        // Device A adds Note A and edits Phase 1 of Project Roadmap (keeping frontmatter identical so no overlap).
        let noteA = NoteDocument(title: "Ideas from A", body: "Captured on iPhone A.", createdAt: t0, updatedAt: t0)
        _ = try writeNote(noteA, filename: "Ideas from A.md", in: configA)

        var roadmapA = baseNote
        roadmapA.body = roadmapA.body.replacingOccurrences(of: "- Item A", with: "- Item A (done on A)")
        _ = try writeNote(roadmapA, filename: "Project Roadmap.md", in: configA)

        // Device B adds Note B and edits Phase 3 of Project Roadmap (far from Phase 1).
        let noteB = NoteDocument(title: "Ideas from B", body: "Captured on iPad B.", createdAt: t0, updatedAt: t0)
        _ = try writeNote(noteB, filename: "Ideas from B.md", in: configB)

        var roadmapB = baseNote
        roadmapB.body = roadmapB.body.replacingOccurrences(of: "- Final step", with: "- Final step (refined on B)")
        _ = try writeNote(roadmapB, filename: "Project Roadmap.md", in: configB)

        // A pushes first, then B syncs (3-way clean merge + push), then A pulls B's merge.
        let outcomeA1 = try await engineA.sync(config: configA)
        XCTAssertEqual(outcomeA1.status, .synced(pulledCommits: 0, pushedCommits: 1))

        let outcomeB = try await engineB.sync(config: configB)
        XCTAssertEqual(outcomeB.status, .synced(pulledCommits: 1, pushedCommits: 1))
        XCTAssertTrue(outcomeB.changedSections.contains(.notes))
        try assertNoConflictMarkers(in: configB.repositoryURL)

        let outcomeA2 = try await engineA.sync(config: configA)
        XCTAssertEqual(outcomeA2.status, .synced(pulledCommits: 2, pushedCommits: 0))
        XCTAssertTrue(outcomeA2.changedSections.contains(.notes))

        // Both devices have both new notes and the cleanly merged roadmap!
        for cfg in [configA, configB] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: cfg.notesDirectoryURL.appendingPathComponent("Ideas from A.md").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: cfg.notesDirectoryURL.appendingPathComponent("Ideas from B.md").path))
            let mergedRoadmap = try readNote(at: cfg.notesDirectoryURL.appendingPathComponent("Project Roadmap.md"))
            XCTAssertTrue(mergedRoadmap.body.contains("- Item A (done on A)"))
            XCTAssertTrue(mergedRoadmap.body.contains("- Final step (refined on B)"))
            try assertNoConflictMarkers(in: cfg.repositoryURL)
        }
    }

    // MARK: - 4. True Overlapping Conflict with `.keepBoth`

    func testOverlappingNoteConflictKeepBothCreatesCleanConflictCopyAndTwoParentMerge() async throws {
        let (_, bareFileURL) = try makeBareRemote()
        let conflictTime = ISO8601DateFormatter().date(from: "2026-12-12T14:30:00Z")!
        let engineA = makeEngine(device: "iPhone-A", now: conflictTime)
        let engineB = makeEngine(device: "iPad-B", now: conflictTime)

        let configA = makeConfig(repoName: "device-a", remoteURLString: bareFileURL, strategy: .keepBoth)
        let configB = makeConfig(repoName: "device-b", remoteURLString: bareFileURL, strategy: .keepBoth)

        let noteID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let tRemoteOlder = Date(timeIntervalSince1970: 1_797_001_000)
        let tLocalNewer = Date(timeIntervalSince1970: 1_797_002_000)

        let base = NoteDocument(
            id: noteID,
            title: "Launch Plan",
            body: "Target launch date: TBD",
            createdAt: t0,
            updatedAt: t0,
            tags: ["launch"]
        )

        try await engineA.prepareRepository(config: configA)
        _ = try writeNote(base, filename: "Launch Plan.md", in: configA)
        _ = try await engineA.sync(config: configA)
        try await engineB.prepareRepository(config: configB)

        // Device A edits the same line (older timestamp) and pushes first.
        var versionA = base
        versionA.body = "Target launch date: January 10 (from A)"
        versionA.updatedAt = tRemoteOlder
        _ = try writeNote(versionA, filename: "Launch Plan.md", in: configA)
        _ = try await engineA.sync(config: configA)

        // Device B edits the same line offline with a NEWER timestamp and syncs with `.keepBoth`.
        var versionB = base
        versionB.body = "Target launch date: January 20 (from B)"
        versionB.updatedAt = tLocalNewer
        _ = try writeNote(versionB, filename: "Launch Plan.md", in: configB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 1)
        let record = records[0]
        XCTAssertEqual(record.section, .notes)
        XCTAssertEqual(record.originalRelativePath, "notes/Launch Plan.md")
        XCTAssertEqual(record.originalTitle, "Launch Plan")
        XCTAssertEqual(record.resolvedNoteID, noteID)
        XCTAssertNotNil(record.conflictCopyNoteID)
        XCTAssertNotEqual(record.conflictCopyNoteID, noteID)
        XCTAssertTrue(record.conflictCopyRelativePath.hasPrefix("notes/Launch Plan (Conflict "))
        XCTAssertTrue(record.conflictCopyRelativePath.hasSuffix(".md"))
        XCTAssertTrue(outcomeB.changedSections.contains(.notes))

        // Verify zero conflict markers and a clean 2-parent merge commit on Device B.
        try assertNoConflictMarkers(in: configB.repositoryURL)
        let parentCount = try headCommitParentCount(in: configB.repositoryURL)
        XCTAssertEqual(parentCount, 2, "Resolved conflict must produce a 2-parent merge commit")

        // Original file keeps the newer (Device B) version.
        let keptOnB = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Launch Plan.md"))
        XCTAssertEqual(keptOnB.id, noteID)
        XCTAssertEqual(keptOnB.body, "Target launch date: January 20 (from B)")

        // Conflict copy holds the older (Device A) version with fresh UUID, `sync-conflict` tag, and wikilink callout.
        let copyURLOnB = configB.repositoryURL.appendingPathComponent(record.conflictCopyRelativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURLOnB.path))
        let copyDocOnB = try readNote(at: copyURLOnB)
        XCTAssertEqual(copyDocOnB.id, record.conflictCopyNoteID)
        XCTAssertEqual(copyDocOnB.title, "Launch Plan (Conflict)")
        XCTAssertTrue(copyDocOnB.tags.contains("sync-conflict"))
        XCTAssertTrue(copyDocOnB.tags.contains("launch"))
        XCTAssertTrue(copyDocOnB.body.contains("> **Sync conflict copy** of [[Launch Plan]]"))
        XCTAssertTrue(copyDocOnB.body.contains("Target launch date: January 10 (from A)"))

        // Device A pulls and receives both the resolved original note and the conflict copy cleanly!
        let outcomeA = try await engineA.sync(config: configA)
        XCTAssertEqual(outcomeA.status, .synced(pulledCommits: 2, pushedCommits: 0))
        try assertNoConflictMarkers(in: configA.repositoryURL)

        let keptOnA = try readNote(at: configA.notesDirectoryURL.appendingPathComponent("Launch Plan.md"))
        XCTAssertEqual(keptOnA.body, "Target launch date: January 20 (from B)")
        let copyURLOnA = configA.repositoryURL.appendingPathComponent(record.conflictCopyRelativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURLOnA.path))
    }

    // MARK: - 5. `meetings/` Folder from macOS Is 100% Preserved Untouched by iOS Quill

    func testMeetingsFolderFromMacOSIsPreservedUntouchedWhenIOSSyncsNotes() async throws {
        let (_, bareFileURL) = try makeBareRemote()
        let macRepoURL = root.appendingPathComponent("mac-corvanib", isDirectory: true)

        // Step 1: Bootstrap initial repo with macOS Corvanib having BOTH `notes/`, `meetings/`, and macOS `.gitignore`.
        let macNote = NoteDocument(
            title: "Shared Note",
            body: "Started on Mac.",
            createdAt: Date(timeIntervalSince1970: 1_797_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_000_000)
        )
        let macMeetingContent = """
        ---
        id: "\(UUID().uuidString)"
        title: "Weekly Architecture Review"
        date: 2026-12-12T10:00:00Z
        ---

        ## Transcript
        Important meeting notes from Murder Mode on macOS.
        """
        let macGitignore = """
        # BEGIN CORVANIB MANAGED
        .DS_Store
        *.tmp
        *.swp
        # END CORVANIB MANAGED
        """

        // Initialize bare remote via initial commit from macOS repo.
        var macRepoPtr: OpaquePointer?
        var initOpts = git_repository_init_options()
        git_repository_init_options_init(&initOpts, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION))
        initOpts.flags = GIT_REPOSITORY_INIT_MKPATH.rawValue
        let initCode: Int32 = "main".withCString { cBranch in
            initOpts.initial_head = cBranch
            return macRepoURL.path.withCString { cPath in
                git_repository_init_ext(&macRepoPtr, cPath, &initOpts)
            }
        }
        XCTAssertEqual(initCode, 0)
        let macRepo = try XCTUnwrap(macRepoPtr)
        var originPtr: OpaquePointer?
        XCTAssertEqual(bareFileURL.withCString { git_remote_create(&originPtr, macRepo, "origin", $0) }, 0)
        if let originPtr { git_remote_free(originPtr) }
        git_repository_free(macRepo)

        try commitAndPushFromSimulatedMacOS(
            repoURL: macRepoURL,
            remoteURLString: bareFileURL,
            files: [
                ".gitignore": macGitignore + "\n",
                "notes/Shared Note.md": NoteMarkdownCodec.encode(macNote),
                "meetings/Weekly Architecture Review.md": macMeetingContent,
            ]
        )

        // Step 2: iOS Quill clones the shared repo, edits a note, adds a new note, AND has an accidental
        // local stray file in `meetings/` — verify iOS NEVER stages/touches `meetings/` or overwrites `.gitignore`!
        let iosEngine = makeEngine(device: "iPhone-Quill")
        let iosConfig = makeConfig(repoName: "ios-quill", remoteURLString: bareFileURL)
        try await iosEngine.prepareRepository(config: iosConfig)

        // Verify macOS `.gitignore` and `meetings/Weekly Architecture Review.md` are intact after prepareRepository.
        let iosGitignore = try String(contentsOf: iosConfig.repositoryURL.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertEqual(iosGitignore, macGitignore + "\n")
        XCTAssertFalse(iosGitignore.contains("meetings/"))

        let iosMeetingURL = iosConfig.meetingsDirectoryURL.appendingPathComponent("Weekly Architecture Review.md")
        XCTAssertEqual(try String(contentsOf: iosMeetingURL, encoding: .utf8), macMeetingContent)

        // Even if an untracked file appears under `meetings/`, `hasLocalChanges` (notes-only) reports false!
        let strayMeetingFile = iosConfig.meetingsDirectoryURL.appendingPathComponent("local-stray.tmp.md")
        try Data("stray".utf8).write(to: strayMeetingFile, options: .atomic)
        let hasChangesWithOnlyStrayMeeting = await iosEngine.hasLocalChanges(in: iosConfig.repositoryURL)
        XCTAssertFalse(hasChangesWithOnlyStrayMeeting)

        // Edit note and add a new iOS note, then sync.
        let iosNewNote = NoteDocument(
            title: "iOS Quick Capture",
            body: "Captured on the go.",
            createdAt: Date(timeIntervalSince1970: 1_797_001_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_001_000)
        )
        _ = try writeNote(iosNewNote, filename: "iOS Quick Capture.md", in: iosConfig)
        let hasChangesWithNote = await iosEngine.hasLocalChanges(in: iosConfig.repositoryURL)
        XCTAssertTrue(hasChangesWithNote)

        let iosOutcome = try await iosEngine.sync(config: iosConfig)
        XCTAssertEqual(iosOutcome.status, .synced(pulledCommits: 0, pushedCommits: 1))

        // Step 3: Clone fresh from the bare remote onto a third verifier repo to prove what landed on remote:
        // - `meetings/Weekly Architecture Review.md` is 100% preserved untouched!
        // - `meetings/local-stray.tmp.md` was NEVER staged or pushed!
        // - `.gitignore` is still macOS's exact `.gitignore`!
        // - `notes/iOS Quick Capture.md` synced cleanly!
        let verifyEngine = makeEngine(device: "Verifier")
        let verifyConfig = makeConfig(repoName: "verifier", remoteURLString: bareFileURL)
        try await verifyEngine.prepareRepository(config: verifyConfig)

        let verifiedMeeting = try String(
            contentsOf: verifyConfig.meetingsDirectoryURL.appendingPathComponent("Weekly Architecture Review.md"),
            encoding: .utf8
        )
        XCTAssertEqual(verifiedMeeting, macMeetingContent)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: verifyConfig.meetingsDirectoryURL.appendingPathComponent("local-stray.tmp.md").path
            )
        )
        XCTAssertEqual(
            try String(contentsOf: verifyConfig.repositoryURL.appendingPathComponent(".gitignore"), encoding: .utf8),
            macGitignore + "\n"
        )
        let verifiedIOSNote = try readNote(at: verifyConfig.notesDirectoryURL.appendingPathComponent("iOS Quick Capture.md"))
        XCTAssertEqual(verifiedIOSNote.body, "Captured on the go.")

        // Step 4: Diverged merge where macOS (starting from the current remote tip) adds/updates meetings
        // AND iOS simultaneously adds a note offline.
        let macRepoStep4URL = root.appendingPathComponent("mac-corvanib-step4", isDirectory: true)
        let macMeetingUpdated = macMeetingContent + "\n- Follow-up action item from Mac.\n"
        try commitAndPushFromSimulatedMacOS(
            repoURL: macRepoStep4URL,
            remoteURLString: bareFileURL,
            files: [
                "meetings/Weekly Architecture Review.md": macMeetingUpdated,
                "meetings/Design Critique.md": "# Design Critique\nMac meeting.\n",
            ]
        )
        let iosSecondNote = NoteDocument(
            title: "Offline Thought",
            body: "Written while Mac updated meetings.",
            createdAt: Date(timeIntervalSince1970: 1_797_002_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_002_000)
        )
        _ = try writeNote(iosSecondNote, filename: "Offline Thought.md", in: iosConfig)

        let divergedOutcome = try await iosEngine.sync(config: iosConfig)
        XCTAssertEqual(divergedOutcome.status, .synced(pulledCommits: 1, pushedCommits: 1))
        XCTAssertEqual(try String(contentsOf: iosMeetingURL, encoding: .utf8), macMeetingUpdated)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: iosConfig.meetingsDirectoryURL.appendingPathComponent("Design Critique.md").path
            )
        )
        XCTAssertEqual(try headCommitParentCount(in: iosConfig.repositoryURL), 2)
    }

    func testKeepBothRemoteNewerTieAndModifyDeletePreservesAllData() async throws {
        let (_, bareFileURL) = try makeBareRemote(name: "remote-edge-conflicts.git")
        let conflictTime = ISO8601DateFormatter().date(from: "2026-12-12T15:00:00Z")!
        let engineA = makeEngine(device: "iPhone-A", now: conflictTime)
        let engineB = makeEngine(device: "iPad-B", now: conflictTime)
        let configA = makeConfig(repoName: "edge-a", remoteURLString: bareFileURL, strategy: .keepBoth)
        let configB = makeConfig(repoName: "edge-b", remoteURLString: bareFileURL, strategy: .keepBoth)

        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let t1 = Date(timeIntervalSince1970: 1_797_001_000)
        let t2 = Date(timeIntervalSince1970: 1_797_002_000)

        let remoteNewerBase = NoteDocument(title: "Remote Wins", body: "Base", createdAt: t0, updatedAt: t0)
        let tieBase = NoteDocument(title: "Tie Prefers Local", body: "Base", createdAt: t0, updatedAt: t0)
        let modDelBase = NoteDocument(title: "Survive Delete", body: "Base", createdAt: t0, updatedAt: t0)

        try await engineA.prepareRepository(config: configA)
        _ = try writeNote(remoteNewerBase, filename: "Remote Wins.md", in: configA)
        _ = try writeNote(tieBase, filename: "Tie Prefers Local.md", in: configA)
        let modDelURLA = try writeNote(modDelBase, filename: "Survive Delete.md", in: configA)
        _ = try await engineA.sync(config: configA)
        try await engineB.prepareRepository(config: configB)

        // Device A pushes remote edits (Remote Wins is newer at t2; Tie is at t1; Survive Delete is deleted).
        var rWinsA = remoteNewerBase
        rWinsA.body = "Newer remote body"
        rWinsA.updatedAt = t2
        _ = try writeNote(rWinsA, filename: "Remote Wins.md", in: configA)

        var tieA = tieBase
        tieA.body = "Remote tie body"
        tieA.updatedAt = t1
        _ = try writeNote(tieA, filename: "Tie Prefers Local.md", in: configA)

        try FileManager.default.removeItem(at: modDelURLA)
        _ = try await engineA.sync(config: configA)

        // Device B edits all three offline.
        var rWinsB = remoteNewerBase
        rWinsB.body = "Older local body"
        rWinsB.updatedAt = t1
        _ = try writeNote(rWinsB, filename: "Remote Wins.md", in: configB)

        var tieB = tieBase
        tieB.body = "Local tie body"
        tieB.updatedAt = t1
        _ = try writeNote(tieB, filename: "Tie Prefers Local.md", in: configB)

        var modDelB = modDelBase
        modDelB.body = "Edited locally after remote deleted"
        modDelB.updatedAt = t2
        _ = try writeNote(modDelB, filename: "Survive Delete.md", in: configB)

        let outcomeB = try await engineB.sync(config: configB)
        guard case .resolvedConflicts(let records) = outcomeB.status else {
            return XCTFail("Expected .resolvedConflicts, got \(outcomeB.status)")
        }
        XCTAssertEqual(records.count, 3)
        try assertNoConflictMarkers(in: configB.repositoryURL)

        // 1. Remote newer kept at original path; local older saved as conflict copy.
        let rWinsFinal = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Remote Wins.md"))
        XCTAssertEqual(rWinsFinal.body, "Newer remote body")
        let rWinsRecord = try XCTUnwrap(records.first { $0.originalRelativePath == "notes/Remote Wins.md" })
        let rWinsCopy = try readNote(at: configB.repositoryURL.appendingPathComponent(rWinsRecord.conflictCopyRelativePath))
        XCTAssertTrue(rWinsCopy.body.contains("Older local body"))
        XCTAssertTrue(rWinsCopy.tags.contains("sync-conflict"))

        // 2. Tie prefers local at original path; remote saved as conflict copy.
        let tieFinal = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Tie Prefers Local.md"))
        XCTAssertEqual(tieFinal.body, "Local tie body")
        let tieRecord = try XCTUnwrap(records.first { $0.originalRelativePath == "notes/Tie Prefers Local.md" })
        let tieCopy = try readNote(at: configB.repositoryURL.appendingPathComponent(tieRecord.conflictCopyRelativePath))
        XCTAssertTrue(tieCopy.body.contains("Remote tie body"))

        // 3. Modify/delete preserves surviving edited note (zero data loss).
        let surviving = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Survive Delete.md"))
        XCTAssertEqual(surviving.body, "Edited locally after remote deleted")
    }

    // MARK: - 6. `.preferLocal` and `.preferRemote` Conflict Strategies

    func testPreferLocalAndPreferRemoteConflictStrategies() async throws {
        // Test `.preferLocal`
        do {
            let (_, bareFileURL) = try makeBareRemote(name: "remote-prefer-local.git")
            let engineA = makeEngine(device: "iPhone-A")
            let engineB = makeEngine(device: "iPad-B")
            let configA = makeConfig(repoName: "local-a", remoteURLString: bareFileURL, strategy: .preferLocal)
            let configB = makeConfig(repoName: "local-b", remoteURLString: bareFileURL, strategy: .preferLocal)

            let id = UUID()
            let t0 = Date(timeIntervalSince1970: 1_797_000_000)
            let base = NoteDocument(id: id, title: "Draft", body: "Line 1", createdAt: t0, updatedAt: t0)
            try await engineA.prepareRepository(config: configA)
            _ = try writeNote(base, filename: "Draft.md", in: configA)
            _ = try await engineA.sync(config: configA)
            try await engineB.prepareRepository(config: configB)

            var remoteEdit = base
            remoteEdit.body = "Remote edit from A"
            remoteEdit.updatedAt = Date(timeIntervalSince1970: 1_797_005_000) // even though remote is newer!
            _ = try writeNote(remoteEdit, filename: "Draft.md", in: configA)
            _ = try await engineA.sync(config: configA)

            var localEdit = base
            localEdit.body = "Local edit from B"
            localEdit.updatedAt = Date(timeIntervalSince1970: 1_797_001_000)
            _ = try writeNote(localEdit, filename: "Draft.md", in: configB)

            let outcome = try await engineB.sync(config: configB)
            guard case .resolvedConflicts(let records) = outcome.status else {
                return XCTFail("Expected .resolvedConflicts for .preferLocal, got \(outcome.status)")
            }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0].conflictCopyRelativePath, "")
            XCTAssertNil(records[0].conflictCopyNoteID)

            let resolved = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Draft.md"))
            XCTAssertEqual(resolved.body, "Local edit from B")
            try assertNoConflictMarkers(in: configB.repositoryURL)
            XCTAssertEqual(try headCommitParentCount(in: configB.repositoryURL), 2)
        }

        // Test `.preferRemote`
        do {
            let (_, bareFileURL) = try makeBareRemote(name: "remote-prefer-remote.git")
            let engineA = makeEngine(device: "iPhone-A")
            let engineB = makeEngine(device: "iPad-B")
            let configA = makeConfig(repoName: "remote-a", remoteURLString: bareFileURL, strategy: .preferRemote)
            let configB = makeConfig(repoName: "remote-b", remoteURLString: bareFileURL, strategy: .preferRemote)

            let id = UUID()
            let t0 = Date(timeIntervalSince1970: 1_797_000_000)
            let base = NoteDocument(id: id, title: "Draft", body: "Line 1", createdAt: t0, updatedAt: t0)
            try await engineA.prepareRepository(config: configA)
            _ = try writeNote(base, filename: "Draft.md", in: configA)
            _ = try await engineA.sync(config: configA)
            try await engineB.prepareRepository(config: configB)

            var remoteEdit = base
            remoteEdit.body = "Remote edit from A"
            remoteEdit.updatedAt = Date(timeIntervalSince1970: 1_797_001_000)
            _ = try writeNote(remoteEdit, filename: "Draft.md", in: configA)
            _ = try await engineA.sync(config: configA)

            var localEdit = base
            localEdit.body = "Local edit from B"
            localEdit.updatedAt = Date(timeIntervalSince1970: 1_797_005_000) // even though local is newer!
            _ = try writeNote(localEdit, filename: "Draft.md", in: configB)

            let outcome = try await engineB.sync(config: configB)
            guard case .resolvedConflicts(let records) = outcome.status else {
                return XCTFail("Expected .resolvedConflicts for .preferRemote, got \(outcome.status)")
            }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0].conflictCopyRelativePath, "")
            XCTAssertNil(records[0].conflictCopyNoteID)

            let resolved = try readNote(at: configB.notesDirectoryURL.appendingPathComponent("Draft.md"))
            XCTAssertEqual(resolved.body, "Remote edit from A")
            try assertNoConflictMarkers(in: configB.repositoryURL)
            XCTAssertEqual(try headCommitParentCount(in: configB.repositoryURL), 2)
        }
    }

    // MARK: - 7. Idempotent Up-To-Date, Note Deletions, and Local-Only Mode

    func testIdempotentUpToDateNoteDeletionAndLocalOnlyMode() async throws {
        let (_, bareFileURL) = try makeBareRemote()
        let engineA = makeEngine(device: "iPhone-A")
        let engineB = makeEngine(device: "iPad-B")

        let configA = makeConfig(repoName: "idem-a", remoteURLString: bareFileURL)
        let configB = makeConfig(repoName: "idem-b", remoteURLString: bareFileURL)

        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        try await engineA.prepareRepository(config: configA)
        let noteURLA = try writeNote(NoteDocument(title: "Ephemeral", body: "To be deleted.", createdAt: t0, updatedAt: t0), filename: "Ephemeral.md", in: configA)
        _ = try await engineA.sync(config: configA)

        // Repeated sync with no changes -> `.upToDate`.
        let secondSyncA = try await engineA.sync(config: configA)
        XCTAssertEqual(secondSyncA.status, .upToDate)
        XCTAssertTrue(secondSyncA.changedSections.isEmpty)

        // Clone to B, delete note on A, sync A -> B, verify deletion propagates!
        try await engineB.prepareRepository(config: configB)
        let noteURLB = configB.notesDirectoryURL.appendingPathComponent("Ephemeral.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: noteURLB.path))

        try FileManager.default.removeItem(at: noteURLA)
        let deletePush = try await engineA.sync(config: configA)
        XCTAssertEqual(deletePush.status, .synced(pulledCommits: 0, pushedCommits: 1))

        let deletePull = try await engineB.sync(config: configB)
        XCTAssertEqual(deletePull.status, .synced(pulledCommits: 1, pushedCommits: 0))
        XCTAssertTrue(deletePull.changedSections.contains(.notes))
        XCTAssertFalse(FileManager.default.fileExists(atPath: noteURLB.path))

        // Repeated sync on B -> `.upToDate`.
        let finalB = try await engineB.sync(config: configB)
        XCTAssertEqual(finalB.status, .upToDate)

        // Local-only mode (empty remoteURL).
        let localConfig = makeConfig(repoName: "local-only", remoteURLString: "")
        try await engineA.prepareRepository(config: localConfig)
        _ = try writeNote(NoteDocument(title: "Local", body: "Offline only.", createdAt: t0, updatedAt: t0), filename: "Local.md", in: localConfig)
        let localCommit = try await engineA.sync(config: localConfig)
        XCTAssertEqual(localCommit.status, .synced(pulledCommits: 0, pushedCommits: 0))
        let localUpToDate = try await engineA.sync(config: localConfig)
        XCTAssertEqual(localUpToDate.status, .upToDate)
    }

    // MARK: - 8. Empty Private Remote With Auth Attempted (Non-Rejected) & Error Classification

    func testEmptyRemoteSyncWithSuccessfulAuthAttemptedProceedsToInitialPush() async throws {
        let (_, bareFileURL) = try makeBareRemote(name: "empty-private.git")
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)

        // Simulate a private SSH/HTTPS-PAT remote where the first credential callback succeeded
        // (`authAttempted == true`, `authRejected == false`) and `fetchRemoteBranch` gets missing ref.
        let engine = LibGit2SyncEngine(
            deviceNameProvider: { "iPhone-Private" },
            nowProvider: { t0 },
            knownHostsDefaultsSuiteName: "com.bonusobjective.corvanib.tests.\(UUID().uuidString)",
            simulateInitialAuthAttempted: true
        )
        let config = makeConfig(repoName: "private-device", remoteURLString: bareFileURL)
        try await engine.prepareRepository(config: config)
        _ = try writeNote(
            NoteDocument(title: "Private First Note", body: "Initial push to empty private remote.", createdAt: t0, updatedAt: t0),
            filename: "Private First Note.md",
            in: config
        )

        let outcome = try await engine.sync(config: config)
        XCTAssertEqual(outcome.status, .synced(pulledCommits: 0, pushedCommits: 1))

        // Verify the initial commit actually landed on the remote.
        let probe = await engine.testConnection(remoteURL: bareFileURL)
        XCTAssertTrue(probe.isReachable)
        XCTAssertFalse(probe.isEmptyRemote)
        XCTAssertEqual(probe.detectedBranch, "main")
    }

    func testAuthAttemptedVsRejectedAndPostAuthSSHNetworkDropClassification() {
        let suite = UserDefaults(suiteName: "com.bonusobjective.corvanib.tests.\(UUID().uuidString)")!
        let box = LibGit2SyncEngine.CallbackBox(
            credentials: GitCredentials(),
            remoteURL: "git@github.com:org/private-notes.git",
            knownHostsStore: suite,
            knownHostsKey: "knownHosts"
        )

        // First successful credential delivery sets `authAttempted = true` only, NOT `authRejected`.
        box.authAttempted = true
        XCTAssertFalse(box.hasAuthOrCertFailure)
        XCTAssertTrue(
            LibGit2SyncEngine.shouldTreatFetchFailureAsMissingRemoteBranch(
                fetchCode: GIT_ENOTFOUND.rawValue,
                errorMessage: "couldn't find remote ref refs/heads/main",
                callbackBox: box
            )
        )

        // Post-auth SSH network drop must classify as `.networkUnavailable`, not `.authenticationFailed`.
        let sshDropError = LibGit2SyncEngine.classifyLibGit2Error(
            operation: "git fetch",
            code: GIT_ERROR.rawValue,
            klass: Int32(GIT_ERROR_SSH.rawValue),
            rawMessage: "failed to read transport stream: socket disconnected",
            callbackBox: box
        )
        if case .networkUnavailable = sshDropError {
            // Expected
        } else {
            XCTFail("Expected .networkUnavailable for post-auth SSH network drop, got \(sshDropError)")
        }

        // Direct `GIT_EAUTH` must never be treated as a missing remote branch.
        XCTAssertFalse(
            LibGit2SyncEngine.shouldTreatFetchFailureAsMissingRemoteBranch(
                fetchCode: GIT_EAUTH.rawValue,
                errorMessage: "not found",
                callbackBox: box
            )
        )

        // Re-entered credential callback marks `authRejected = true` -> blocks missing-ref fallback and reports auth failure.
        box.authRejected = true
        XCTAssertTrue(box.hasAuthOrCertFailure)
        XCTAssertFalse(
            LibGit2SyncEngine.shouldTreatFetchFailureAsMissingRemoteBranch(
                fetchCode: GIT_ENOTFOUND.rawValue,
                errorMessage: "couldn't find remote ref refs/heads/main",
                callbackBox: box
            )
        )

        let rejectedError = LibGit2SyncEngine.classifyLibGit2Error(
            operation: "git fetch",
            code: GIT_EUSER.rawValue,
            klass: Int32(GIT_ERROR_NONE.rawValue),
            rawMessage: "",
            callbackBox: box
        )
        if case .authenticationFailed = rejectedError {
            // Expected
        } else {
            XCTFail("Expected .authenticationFailed when authRejected is true, got \(rejectedError)")
        }
    }
}
