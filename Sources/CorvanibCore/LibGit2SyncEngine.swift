import Clibgit2
import CryptoKit
import Foundation

/// Cross-platform (iOS + macOS) single-flight, in-process two-way Git Sync engine powered by `libgit2` (`Clibgit2`).
///
/// Designed for iOS Quill's Notes-only model:
/// - Runs entirely in-process without spawning `git` or `ssh` subprocesses.
/// - Supports in-memory Ed25519 / OpenSSH key authentication (`libssh2`) and HTTPS PAT authentication.
/// - Only stages changes under `notes/` (and an initial minimal `.gitignore` when bootstrapping a brand-new repo),
///   leaving any `meetings/` folder in the shared repository completely untouched.
/// - Resolves overlapping note conflicts in memory via `git_merge_commits` using the same `.keepBoth`,
///   `.preferLocal`, and `.preferRemote` semantics as macOS `GitSyncEngine` (zero `<<<<<<<` markers ever written).
public actor LibGit2SyncEngine {
    private static let initializeOnce: Void = {
        git_libgit2_init()
    }()

    private static let knownHostsDefaultsKey = "com.bonusobjective.corvanib.gitsync.knownHosts"
    private static let minimalGitignoreContents = """
    .DS_Store
    *.tmp
    *.swp
    .Trash/

    """

    private let deviceNameProvider: @Sendable () -> String
    private let nowProvider: @Sendable () -> Date
    private let knownHostsDefaultsSuiteName: String?
    private let simulateInitialAuthAttempted: Bool

    public init(
        deviceNameProvider: @escaping @Sendable () -> String = {
            #if os(iOS)
            return "iOS"
            #else
            return "Mac"
            #endif
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        knownHostsDefaultsSuiteName: String? = nil
    ) {
        _ = Self.initializeOnce
        self.deviceNameProvider = deviceNameProvider
        self.nowProvider = nowProvider
        self.knownHostsDefaultsSuiteName = knownHostsDefaultsSuiteName
        self.simulateInitialAuthAttempted = false
    }

    init(
        deviceNameProvider: @escaping @Sendable () -> String,
        nowProvider: @escaping @Sendable () -> Date,
        knownHostsDefaultsSuiteName: String?,
        simulateInitialAuthAttempted: Bool
    ) {
        _ = Self.initializeOnce
        self.deviceNameProvider = deviceNameProvider
        self.nowProvider = nowProvider
        self.knownHostsDefaultsSuiteName = knownHostsDefaultsSuiteName
        self.simulateInitialAuthAttempted = simulateInitialAuthAttempted
    }

    // MARK: - Known SSH Host Keys (TOFU)

    /// Returns the stored TOFU SHA-256 host key fingerprint for `host` (if previously trusted).
    public func knownHostFingerprint(for host: String) -> String? {
        let store = knownHostsUserDefaults()
        let dict = store.dictionary(forKey: Self.knownHostsDefaultsKey) as? [String: String] ?? [:]
        return dict[host.lowercased()]
    }

    /// Clears all stored TOFU SSH host key fingerprints (e.g., if a Git host rotated its SSH host key).
    public func clearKnownHostKeys() {
        knownHostsUserDefaults().removeObject(forKey: Self.knownHostsDefaultsKey)
    }

    private func knownHostsUserDefaults() -> UserDefaults {
        if let suiteName = knownHostsDefaultsSuiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    // MARK: - Connection Testing

    /// Probes `remoteURL` using a detached `libgit2` remote to verify reachability, detect the default branch,
    /// and check whether the remote repository is empty.
    public func testConnection(
        remoteURL: String,
        credentials: GitCredentials = .init()
    ) async -> GitConnectionTestResult {
        _ = Self.initializeOnce
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return GitConnectionTestResult(
                isReachable: false,
                detectedBranch: nil,
                isEmptyRemote: false,
                message: "Remote URL is empty."
            )
        }

        do {
            let probe = try probeRemote(remoteURL: trimmed, credentials: credentials)
            let message: String
            if probe.isEmptyRemote {
                message = "Connected. Remote repository is empty and ready for initial push."
            } else if let branch = probe.detectedBranch {
                message = "Connected. Detected default branch '\(branch)'."
            } else {
                message = "Connected to remote repository."
            }
            return GitConnectionTestResult(
                isReachable: true,
                detectedBranch: probe.detectedBranch,
                isEmptyRemote: probe.isEmptyRemote,
                message: message
            )
        } catch {
            return GitConnectionTestResult(
                isReachable: false,
                detectedBranch: nil,
                isEmptyRemote: false,
                message: error.localizedDescription
            )
        }
    }

    // MARK: - Repository Setup

    /// Prepares the local Git Sync repository: clones a non-empty remote into an empty directory or
    /// initializes a fresh repository, configures the remote and fallback identity, ensures `notes/` exists,
    /// non-destructively migrates any existing `.md` notes, and writes a minimal `.gitignore` only if none exists.
    public func prepareRepository(
        config: GitSyncConfig,
        existingNotesDir: URL? = nil,
        credentials: GitCredentials = .init()
    ) async throws {
        _ = Self.initializeOnce
        let trimmedRepoPath = config.repositoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRepoPath.isEmpty else {
            throw GitSyncError.invalidConfiguration("Repository path cannot be empty.")
        }

        let fm = FileManager.default
        let repoURL = config.repositoryURL
        let remoteURL = config.trimmedRemoteURL
        let remoteName = config.effectiveRemoteName
        let branch = config.effectiveBranch

        if !isGitRepository(repoURL) {
            var cloned = false
            if !remoteURL.isEmpty && isDirectoryMissingOrEmpty(repoURL) {
                let probe = try probeRemote(remoteURL: remoteURL, credentials: credentials)
                if !probe.isEmptyRemote {
                    let parentDir = repoURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parentDir.path) {
                        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    }
                    // If an empty directory already exists at repoURL, remove it so git_clone can create it cleanly.
                    if fm.fileExists(atPath: repoURL.path), isDirectoryMissingOrEmpty(repoURL) {
                        try? fm.removeItem(at: repoURL)
                    }

                    let checkoutBranch: String? = probe.branches.contains(branch) ? branch : nil
                    let clonedRepo = try cloneRepository(
                        remoteURL: remoteURL,
                        to: repoURL,
                        remoteName: remoteName,
                        checkoutBranch: checkoutBranch,
                        credentials: credentials
                    )
                    defer { git_repository_free(clonedRepo) }
                    cloned = true
                }
            }

            if !cloned {
                if !fm.fileExists(atPath: repoURL.path) {
                    try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
                }
                let initializedRepo = try initRepository(at: repoURL, initialBranch: branch)
                defer { git_repository_free(initializedRepo) }
                if !remoteURL.isEmpty {
                    try configureRemote(name: remoteName, url: remoteURL, in: initializedRepo)
                }
            }
        } else if !remoteURL.isEmpty {
            let repo = try openRepository(at: repoURL)
            defer { git_repository_free(repo) }
            try configureRemote(name: remoteName, url: remoteURL, in: repo)
        }

        let repo = try openRepository(at: repoURL)
        defer { git_repository_free(repo) }
        try ensureGitIdentity(in: repo)

        if !fm.fileExists(atPath: config.notesDirectoryURL.path) {
            try fm.createDirectory(at: config.notesDirectoryURL, withIntermediateDirectories: true)
        }

        if let existingNotesDir {
            try copyMarkdownFilesNonDestructively(from: existingNotesDir, to: config.notesDirectoryURL)
            try NoteImages.copyAssetsNonDestructively(from: existingNotesDir, to: config.notesDirectoryURL)
        }

        // Create a minimal `.gitignore` ONLY if none exists yet — never overwrite macOS's `.gitignore`
        // and never add `meetings/` to `.gitignore`.
        let gitignoreURL = repoURL.appendingPathComponent(".gitignore")
        if !fm.fileExists(atPath: gitignoreURL.path) {
            try Data(Self.minimalGitignoreContents.utf8).write(to: gitignoreURL, options: .atomic)
        }

        DiagnosticLog.log(.app, "libgit2 sync repository prepared hasRemote=\(!remoteURL.isEmpty)")
    }

    // MARK: - Quick Status Check

    /// Fast `libgit2` status check scoped strictly to `notes/`.
    public func hasLocalChanges(in repoURL: URL) async -> Bool {
        _ = Self.initializeOnce
        guard isGitRepository(repoURL),
              let repo = try? openRepository(at: repoURL) else {
            return false
        }
        defer { git_repository_free(repo) }

        var opts = git_status_options()
        git_status_options_init(&opts, UInt32(GIT_STATUS_OPTIONS_VERSION))
        opts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        opts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue
            | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue

        return withGitStrArray(["notes"]) { pathspec in
            opts.pathspec = pathspec.pointee
            var statusList: OpaquePointer?
            guard git_status_list_new(&statusList, repo, &opts) == 0, let list = statusList else {
                return false
            }
            defer { git_status_list_free(list) }

            let count = git_status_list_entrycount(list)
            for idx in 0..<count {
                guard let entry = git_status_byindex(list, idx)?.pointee else { continue }
                let flags = entry.status.rawValue
                if flags == GIT_STATUS_CURRENT.rawValue || (flags & GIT_STATUS_IGNORED.rawValue) != 0 {
                    continue
                }
                if let path = statusEntryPath(entry), isNotesPath(path) {
                    return true
                }
            }
            return false
        }
    }

    // MARK: - Two-Way Sync

    /// Performs a complete, self-healing two-way Git synchronization cycle using `libgit2`:
    /// 1. Cleans up any leftover interrupted repository state (`git_repository_state_cleanup`).
    /// 2. Stages and commits local changes under `notes/` (and an initial `.gitignore` only if newly created
    ///    and absent from `HEAD`), leaving `meetings/` completely untouched.
    /// 3. Fetches the configured remote branch, computes ahead/behind counts, and pushes, fast-forwards, or
    ///    performs an in-memory 3-way merge via `git_merge_commits` with conflict resolution per `config.conflictStrategy`.
    public func sync(
        config: GitSyncConfig,
        credentials: GitCredentials = .init()
    ) async throws -> GitSyncOutcome {
        _ = Self.initializeOnce
        let trimmedRepoPath = config.repositoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRepoPath.isEmpty else {
            throw GitSyncError.invalidConfiguration("Repository path cannot be empty.")
        }

        let repoURL = config.repositoryURL
        guard isGitRepository(repoURL) else {
            throw GitSyncError.notAGitRepository
        }

        let repo = try openRepository(at: repoURL)
        defer { git_repository_free(repo) }

        let remoteURL = config.trimmedRemoteURL
        let remoteName = config.effectiveRemoteName
        let branch = config.effectiveBranch

        // 1. Self-heal any leftover repository state (merge/rebase/cherry-pick).
        git_repository_state_cleanup(repo)

        // 2. Ensure remote configuration and local identity.
        if !remoteURL.isEmpty {
            try configureRemote(name: remoteName, url: remoteURL, in: repo)
        }
        try ensureGitIdentity(in: repo)

        // 3. Stage & commit local changes strictly under `notes/` (never touching `meetings/`).
        let didCommitLocal = try commitLocalNotesChangesIfNeeded(in: repo)

        // Local-only mode (no remote URL configured): local versioning still works cleanly.
        if remoteURL.isEmpty {
            return GitSyncOutcome(
                status: didCommitLocal ? .synced(pulledCommits: 0, pushedCommits: 0) : .upToDate,
                timestamp: nowProvider(),
                changedSections: []
            )
        }

        // 4. Remote sync loop (1 automatic retry if remote advances mid-push).
        var totalPulled = 0
        var totalPushed = 0
        var changedSections = Set<GitSyncSection>()
        var allConflictRecords: [GitSyncConflictRecord] = []

        for attempt in 0...1 {
            let localHeadOID = try resolveHeadCommitOID(in: repo)

            let remoteTrackingRefName = "refs/remotes/\(remoteName)/\(branch)"
            let fetchRefspec = "+refs/heads/\(branch):\(remoteTrackingRefName)"

            let fetchFoundBranch = try fetchRemoteBranch(
                remoteName: remoteName,
                remoteURL: remoteURL,
                refspec: fetchRefspec,
                trackingRefName: remoteTrackingRefName,
                credentials: credentials,
                in: repo
            )

            guard fetchFoundBranch,
                  let remoteOID = try resolveReferenceCommitOID(name: remoteTrackingRefName, in: repo) else {
                // Empty remote or remote branch does not exist yet.
                if let localHeadOID {
                    let count = countCommits(in: repo, from: localHeadOID)
                    try pushBranch(
                        remoteName: remoteName,
                        remoteURL: remoteURL,
                        branch: branch,
                        credentials: credentials,
                        in: repo
                    )
                    totalPushed += max(1, count)
                }
                break
            }

            // Local HEAD is unborn (remote has commits, local repo has none).
            guard let localOID = localHeadOID else {
                let remoteCommit = try lookupCommit(oid: remoteOID, in: repo)
                defer { git_commit_free(remoteCommit) }
                let remoteTree = try lookupCommitTree(commit: remoteCommit)
                defer { git_tree_free(remoteTree) }

                let remoteFiles = listTreePaths(in: remoteTree)
                changedSections.formUnion(sections(for: remoteFiles))
                let pulled = countCommits(in: repo, from: remoteOID)

                try setLocalBranch(branch, to: remoteOID, logMessage: "Corvanib sync initial checkout", in: repo)
                try checkoutTreeAndSyncIndex(remoteTree, in: repo)
                totalPulled += pulled
                break
            }

            let (ahead, behind) = try aheadBehindCounts(local: localOID, upstream: remoteOID, in: repo)

            if ahead == 0 && behind == 0 {
                break
            }

            if ahead > 0 && behind == 0 {
                do {
                    try pushBranch(
                        remoteName: remoteName,
                        remoteURL: remoteURL,
                        branch: branch,
                        credentials: credentials,
                        in: repo
                    )
                    totalPushed += ahead
                    break
                } catch let error as GitSyncError {
                    if case .remoteRejected = error, attempt == 0 {
                        continue
                    }
                    throw error
                }
            }

            if ahead == 0 && behind > 0 {
                let localCommit = try lookupCommit(oid: localOID, in: repo)
                defer { git_commit_free(localCommit) }
                let remoteCommit = try lookupCommit(oid: remoteOID, in: repo)
                defer { git_commit_free(remoteCommit) }

                let localTree = try lookupCommitTree(commit: localCommit)
                defer { git_tree_free(localTree) }
                let remoteTree = try lookupCommitTree(commit: remoteCommit)
                defer { git_tree_free(remoteTree) }

                let diffPaths = diffTreePaths(oldTree: localTree, newTree: remoteTree, in: repo)
                changedSections.formUnion(sections(for: diffPaths))

                try checkoutTreeAndSyncIndex(remoteTree, in: repo)
                try setLocalBranch(branch, to: remoteOID, logMessage: "Corvanib sync fast-forward", in: repo)
                totalPulled += behind
                break
            }

            // Diverged: ahead > 0 && behind > 0 -> perform 3-way in-memory merge via `git_merge_commits`.
            let localCommit = try lookupCommit(oid: localOID, in: repo)
            defer { git_commit_free(localCommit) }
            let remoteCommit = try lookupCommit(oid: remoteOID, in: repo)
            defer { git_commit_free(remoteCommit) }

            let remoteChangedPaths = remoteDeltaPaths(localOID: localOID, remoteOID: remoteOID, localCommit: localCommit, remoteCommit: remoteCommit, in: repo)
            changedSections.formUnion(sections(for: remoteChangedPaths))

            var mergeOpts = git_merge_options()
            git_merge_options_init(&mergeOpts, UInt32(GIT_MERGE_OPTIONS_VERSION))
            mergeOpts.file_flags |= GIT_MERGE_FILE_DIFF_PATIENCE.rawValue

            var mergedIndexPtr: OpaquePointer?
            let mergeCode = git_merge_commits(&mergedIndexPtr, repo, localCommit, remoteCommit, &mergeOpts)
            guard mergeCode == 0, let mergedIndex = mergedIndexPtr else {
                throw classifyLibGit2Error(operation: "git merge", code: mergeCode)
            }
            defer { git_index_free(mergedIndex) }

            if git_index_has_conflicts(mergedIndex) != 0 {
                let resolved = try resolveIndexConflicts(
                    in: mergedIndex,
                    repo: repo,
                    repoURL: repoURL,
                    config: config
                )
                allConflictRecords.append(contentsOf: resolved.records)
                changedSections.formUnion(resolved.changedSections)
            }

            var mergedTreeOID = git_oid()
            let writeTreeCode = git_index_write_tree_to(&mergedTreeOID, mergedIndex, repo)
            guard writeTreeCode == 0 else {
                throw classifyLibGit2Error(operation: "git write-tree", code: writeTreeCode)
            }

            let mergedTree = try lookupTree(oid: mergedTreeOID, in: repo)
            defer { git_tree_free(mergedTree) }

            let signature = try makeSignature(in: repo)
            defer { git_signature_free(signature) }

            let mergeMessage = "Merge remote branch '\(remoteName)/\(branch)' into \(branch)"
            var mergeCommitOID = git_oid()
            var parents: [OpaquePointer?] = [localCommit, remoteCommit]
            let commitCode = parents.withUnsafeMutableBufferPointer { buf in
                git_commit_create(
                    &mergeCommitOID,
                    repo,
                    "HEAD",
                    signature,
                    signature,
                    nil,
                    mergeMessage,
                    mergedTree,
                    2,
                    buf.baseAddress
                )
            }
            guard commitCode == 0 else {
                throw classifyLibGit2Error(operation: "git commit", code: commitCode)
            }

            try setLocalBranch(branch, to: mergeCommitOID, logMessage: mergeMessage, in: repo)
            try checkoutTreeAndSyncIndex(mergedTree, in: repo)
            totalPulled += behind

            do {
                try pushBranch(
                    remoteName: remoteName,
                    remoteURL: remoteURL,
                    branch: branch,
                    credentials: credentials,
                    in: repo
                )
                totalPushed += ahead
                break
            } catch let error as GitSyncError {
                if case .remoteRejected = error, attempt == 0 {
                    continue
                }
                throw error
            }
        }

        let status: GitSyncOutcome.Status
        if !allConflictRecords.isEmpty {
            status = .resolvedConflicts(allConflictRecords)
        } else if totalPulled == 0 && totalPushed == 0 {
            status = .upToDate
        } else {
            status = .synced(pulledCommits: totalPulled, pushedCommits: totalPushed)
        }

        DiagnosticLog.log(
            .app,
            "libgit2 sync finished pulled=\(totalPulled) pushed=\(totalPushed) conflicts=\(allConflictRecords.count) sections=\(changedSections.count)"
        )

        return GitSyncOutcome(
            status: status,
            timestamp: nowProvider(),
            changedSections: changedSections
        )
    }

    // MARK: - Conflict Resolution (In-Memory Merge Index)

    private struct IndexEntrySnapshot {
        let oid: git_oid
        let mode: UInt32
        let data: Data
    }

    private struct IndexConflictSnapshot {
        let path: String
        let ancestor: IndexEntrySnapshot?
        let ours: IndexEntrySnapshot?
        let theirs: IndexEntrySnapshot?
    }

    private func resolveIndexConflicts(
        in mergedIndex: OpaquePointer,
        repo: OpaquePointer,
        repoURL: URL,
        config: GitSyncConfig
    ) throws -> (records: [GitSyncConflictRecord], changedSections: Set<GitSyncSection>) {
        // Collect all conflicts first — libgit2 forbids modifying the index while iterating conflicts.
        let conflicts = try collectIndexConflicts(from: mergedIndex, repo: repo)

        var records: [GitSyncConflictRecord] = []
        var changedSections = Set<GitSyncSection>()
        var reservedPaths = Set<String>()
        let now = nowProvider()

        for conflict in conflicts {
            let relativePath = conflict.path
            let section = sectionForRelativePath(relativePath)

            // Paths outside `notes/` (including `meetings/` and `.gitignore`):
            // iOS Quill is Notes-only, so take `theirs` cleanly without ever clobbering macOS's files.
            guard section == .notes else {
                try removeConflictEntries(at: relativePath, in: mergedIndex)
                if let theirs = conflict.theirs {
                    try addStageZeroEntry(path: relativePath, oid: theirs.oid, mode: theirs.mode, fileSize: UInt32(theirs.data.count), to: mergedIndex)
                } else if relativePath == ".gitignore", let ours = conflict.ours {
                    try addStageZeroEntry(path: relativePath, oid: ours.oid, mode: ours.mode, fileSize: UInt32(ours.data.count), to: mergedIndex)
                }
                if let section {
                    changedSections.insert(section)
                }
                continue
            }

            changedSections.insert(.notes)

            // Delete/delete conflict: both sides removed the note.
            if conflict.ours == nil && conflict.theirs == nil {
                try removeConflictEntries(at: relativePath, in: mergedIndex)
                continue
            }

            switch config.conflictStrategy {
            case .preferLocal:
                try removeConflictEntries(at: relativePath, in: mergedIndex)
                if let ours = conflict.ours {
                    try addStageZeroEntry(path: relativePath, oid: ours.oid, mode: ours.mode, fileSize: UInt32(ours.data.count), to: mergedIndex)
                    let meta = extractNoteMetadata(from: ours.data, relativePath: relativePath, repoURL: repoURL)
                    records.append(GitSyncConflictRecord(
                        section: .notes,
                        originalRelativePath: relativePath,
                        conflictCopyRelativePath: "",
                        originalTitle: meta.title,
                        occurredAt: now,
                        resolvedNoteID: meta.id,
                        conflictCopyNoteID: nil
                    ))
                } else if let theirs = conflict.theirs {
                    let meta = extractNoteMetadata(from: theirs.data, relativePath: relativePath, repoURL: repoURL)
                    records.append(GitSyncConflictRecord(
                        section: .notes,
                        originalRelativePath: relativePath,
                        conflictCopyRelativePath: "",
                        originalTitle: meta.title,
                        occurredAt: now,
                        resolvedNoteID: nil,
                        conflictCopyNoteID: nil
                    ))
                }

            case .preferRemote:
                try removeConflictEntries(at: relativePath, in: mergedIndex)
                if let theirs = conflict.theirs {
                    try addStageZeroEntry(path: relativePath, oid: theirs.oid, mode: theirs.mode, fileSize: UInt32(theirs.data.count), to: mergedIndex)
                    let meta = extractNoteMetadata(from: theirs.data, relativePath: relativePath, repoURL: repoURL)
                    records.append(GitSyncConflictRecord(
                        section: .notes,
                        originalRelativePath: relativePath,
                        conflictCopyRelativePath: "",
                        originalTitle: meta.title,
                        occurredAt: now,
                        resolvedNoteID: meta.id,
                        conflictCopyNoteID: nil
                    ))
                } else if let ours = conflict.ours {
                    let meta = extractNoteMetadata(from: ours.data, relativePath: relativePath, repoURL: repoURL)
                    records.append(GitSyncConflictRecord(
                        section: .notes,
                        originalRelativePath: relativePath,
                        conflictCopyRelativePath: "",
                        originalTitle: meta.title,
                        occurredAt: now,
                        resolvedNoteID: nil,
                        conflictCopyNoteID: nil
                    ))
                }

            case .keepBoth:
                // Modify/delete conflict: preserve whichever side still has the note (zero data loss).
                if conflict.ours == nil || conflict.theirs == nil {
                    let surviving = (conflict.ours ?? conflict.theirs)!
                    try removeConflictEntries(at: relativePath, in: mergedIndex)
                    try addStageZeroEntry(path: relativePath, oid: surviving.oid, mode: surviving.mode, fileSize: UInt32(surviving.data.count), to: mergedIndex)
                    let meta = extractNoteMetadata(from: surviving.data, relativePath: relativePath, repoURL: repoURL)
                    records.append(GitSyncConflictRecord(
                        section: .notes,
                        originalRelativePath: relativePath,
                        conflictCopyRelativePath: "",
                        originalTitle: meta.title,
                        occurredAt: now,
                        resolvedNoteID: meta.id,
                        conflictCopyNoteID: nil
                    ))
                    continue
                }

                let ours = conflict.ours!
                let theirs = conflict.theirs!
                let record = try resolveKeepBothNoteConflict(
                    relativePath: relativePath,
                    ours: ours,
                    theirs: theirs,
                    now: now,
                    mergedIndex: mergedIndex,
                    reservedPaths: &reservedPaths,
                    repo: repo,
                    repoURL: repoURL
                )
                records.append(record)
            }
        }

        return (records, changedSections)
    }

    private func resolveKeepBothNoteConflict(
        relativePath: String,
        ours: IndexEntrySnapshot,
        theirs: IndexEntrySnapshot,
        now: Date,
        mergedIndex: OpaquePointer,
        reservedPaths: inout Set<String>,
        repo: OpaquePointer,
        repoURL: URL
    ) throws -> GitSyncConflictRecord {
        let originalURL = repoURL.appendingPathComponent(relativePath)
        let isMarkdown = originalURL.pathExtension.lowercased() == "md"

        if isMarkdown,
           let oursText = String(data: ours.data, encoding: .utf8),
           let theirsText = String(data: theirs.data, encoding: .utf8) {
            let oursDoc = NoteMarkdownCodec.decode(oursText, fileURL: originalURL)
            let theirsDoc = NoteMarkdownCodec.decode(theirsText, fileURL: originalURL)

            // Keep the newer version at the original path; ties prefer local (ours).
            let keepOurs = oursDoc.updatedAt >= theirsDoc.updatedAt
            let keptEntry = keepOurs ? ours : theirs
            let keptDoc = keepOurs ? oursDoc : theirsDoc
            let otherDoc = keepOurs ? theirsDoc : oursDoc

            let originalTitle = keptDoc.displayTitle
            let copyID = UUID()
            let calloutStamp = Self.formatConflictCalloutTimestamp(now)
            let callout = "> **Sync conflict copy** of [[\(originalTitle)]] (\(calloutStamp)) — review and delete once merged.\n\n"
            let copyTags = NoteTag.normalizeList(otherDoc.tags + ["sync-conflict"])
            let conflictDoc = NoteDocument(
                id: copyID,
                title: "\(originalTitle) (Conflict)",
                body: callout + otherDoc.body,
                createdAt: otherDoc.createdAt,
                updatedAt: now,
                isPinned: false,
                tags: copyTags,
                extraFrontmatterLines: otherDoc.extraFrontmatterLines,
                fileURL: nil
            )

            let copyRelPath = uniqueConflictRelativePath(
                for: relativePath,
                now: now,
                in: mergedIndex,
                reservedPaths: reservedPaths,
                repoURL: repoURL
            )
            reservedPaths.insert(copyRelPath)

            let copyData = Data(NoteMarkdownCodec.encode(conflictDoc).utf8)
            let copyBlobOID = try createBlob(from: copyData, in: repo)

            try removeConflictEntries(at: relativePath, in: mergedIndex)
            try addStageZeroEntry(
                path: relativePath,
                oid: keptEntry.oid,
                mode: keptEntry.mode,
                fileSize: UInt32(keptEntry.data.count),
                to: mergedIndex
            )
            try addStageZeroEntry(
                path: copyRelPath,
                oid: copyBlobOID,
                mode: UInt32(GIT_FILEMODE_BLOB.rawValue),
                fileSize: UInt32(copyData.count),
                to: mergedIndex
            )

            return GitSyncConflictRecord(
                section: .notes,
                originalRelativePath: relativePath,
                conflictCopyRelativePath: copyRelPath,
                originalTitle: originalTitle,
                occurredAt: now,
                resolvedNoteID: keptDoc.id,
                conflictCopyNoteID: copyID
            )
        }

        // Binary / non-Markdown fallback inside `notes/`: keep ours at original path and theirs as conflict copy.
        let copyRelPath = uniqueConflictRelativePath(
            for: relativePath,
            now: now,
            in: mergedIndex,
            reservedPaths: reservedPaths,
            repoURL: repoURL
        )
        reservedPaths.insert(copyRelPath)

        try removeConflictEntries(at: relativePath, in: mergedIndex)
        try addStageZeroEntry(
            path: relativePath,
            oid: ours.oid,
            mode: ours.mode,
            fileSize: UInt32(ours.data.count),
            to: mergedIndex
        )
        try addStageZeroEntry(
            path: copyRelPath,
            oid: theirs.oid,
            mode: theirs.mode,
            fileSize: UInt32(theirs.data.count),
            to: mergedIndex
        )

        let title = originalURL.deletingPathExtension().lastPathComponent
        return GitSyncConflictRecord(
            section: .notes,
            originalRelativePath: relativePath,
            conflictCopyRelativePath: copyRelPath,
            originalTitle: title,
            occurredAt: now,
            resolvedNoteID: nil,
            conflictCopyNoteID: nil
        )
    }

    private func collectIndexConflicts(from index: OpaquePointer, repo: OpaquePointer) throws -> [IndexConflictSnapshot] {
        var iteratorPtr: OpaquePointer?
        let initCode = git_index_conflict_iterator_new(&iteratorPtr, index)
        guard initCode == 0, let iterator = iteratorPtr else {
            throw classifyLibGit2Error(operation: "git index-conflict-iterator", code: initCode)
        }
        defer { git_index_conflict_iterator_free(iterator) }

        var results: [IndexConflictSnapshot] = []
        while true {
            var ancestorPtr: UnsafePointer<git_index_entry>?
            var oursPtr: UnsafePointer<git_index_entry>?
            var theirsPtr: UnsafePointer<git_index_entry>?
            let nextCode = git_index_conflict_next(&ancestorPtr, &oursPtr, &theirsPtr, iterator)
            if nextCode == GIT_ITEROVER.rawValue {
                break
            }
            guard nextCode == 0 else {
                throw classifyLibGit2Error(operation: "git index-conflict-next", code: nextCode)
            }

            let rawPath = oursPtr?.pointee.path ?? theirsPtr?.pointee.path ?? ancestorPtr?.pointee.path
            guard let rawPath else { continue }
            let path = String(cString: rawPath)

            let ancestorSnap = try snapshotEntry(ancestorPtr, in: repo)
            let oursSnap = try snapshotEntry(oursPtr, in: repo)
            let theirsSnap = try snapshotEntry(theirsPtr, in: repo)

            results.append(IndexConflictSnapshot(
                path: path,
                ancestor: ancestorSnap,
                ours: oursSnap,
                theirs: theirsSnap
            ))
        }
        return results
    }

    private func snapshotEntry(_ entryPtr: UnsafePointer<git_index_entry>?, in repo: OpaquePointer) throws -> IndexEntrySnapshot? {
        guard let entry = entryPtr?.pointee else { return nil }
        let data = try readBlobData(oid: entry.id, in: repo)
        return IndexEntrySnapshot(oid: entry.id, mode: entry.mode, data: data)
    }

    private func readBlobData(oid: git_oid, in repo: OpaquePointer) throws -> Data {
        var mutableOID = oid
        var blobPtr: OpaquePointer?
        let code = git_blob_lookup(&blobPtr, repo, &mutableOID)
        guard code == 0, let blob = blobPtr else {
            throw classifyLibGit2Error(operation: "git blob-lookup", code: code)
        }
        defer { git_blob_free(blob) }

        let size = Int(git_blob_rawsize(blob))
        guard size > 0, let rawContent = git_blob_rawcontent(blob) else {
            return Data()
        }
        return Data(bytes: rawContent, count: size)
    }

    private func createBlob(from data: Data, in repo: OpaquePointer) throws -> git_oid {
        var oid = git_oid()
        let code: Int32 = data.withUnsafeBytes { rawBuffer in
            git_blob_create_from_buffer(&oid, repo, rawBuffer.baseAddress, data.count)
        }
        guard code == 0 else {
            throw classifyLibGit2Error(operation: "git blob-create", code: code)
        }
        return oid
    }

    private func removeConflictEntries(at path: String, in index: OpaquePointer) throws {
        let code = path.withCString { cPath in
            git_index_conflict_remove(index, cPath)
        }
        if code != 0 && code != GIT_ENOTFOUND.rawValue {
            throw classifyLibGit2Error(operation: "git index-conflict-remove", code: code)
        }
    }

    private func addStageZeroEntry(
        path: String,
        oid: git_oid,
        mode: UInt32,
        fileSize: UInt32,
        to index: OpaquePointer
    ) throws {
        let code: Int32 = path.withCString { cPath in
            var entry = git_index_entry()
            entry.mode = mode == 0 ? UInt32(GIT_FILEMODE_BLOB.rawValue) : mode
            entry.file_size = fileSize
            entry.id = oid
            entry.flags = 0 // stage 0
            entry.flags_extended = 0
            entry.path = cPath
            return git_index_add(index, &entry)
        }
        guard code == 0 else {
            throw classifyLibGit2Error(operation: "git index-add", code: code)
        }
    }

    // MARK: - Staging & Committing Local Notes Changes

    private func commitLocalNotesChangesIfNeeded(in repo: OpaquePointer) throws -> Bool {
        var indexPtr: OpaquePointer?
        let indexCode = git_repository_index(&indexPtr, repo)
        guard indexCode == 0, let index = indexPtr else {
            throw classifyLibGit2Error(operation: "git index", code: indexCode)
        }
        defer { git_index_free(index) }

        let headCommitOID = try resolveHeadCommitOID(in: repo)
        let headHasGitignore: Bool = {
            guard let oid = headCommitOID,
                  let commit = try? lookupCommit(oid: oid, in: repo) else {
                return false
            }
            defer { git_commit_free(commit) }
            guard let tree = try? lookupCommitTree(commit: commit) else { return false }
            defer { git_tree_free(tree) }
            var entryPtr: OpaquePointer?
            let found = git_tree_entry_bypath(&entryPtr, tree, ".gitignore") == 0
            if let entryPtr { git_tree_entry_free(entryPtr) }
            return found
        }()

        var statusOpts = git_status_options()
        git_status_options_init(&statusOpts, UInt32(GIT_STATUS_OPTIONS_VERSION))
        statusOpts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        statusOpts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue
            | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue

        var didMutateIndex = false
        var hasIndexChanges = false
        let pathspecList = headHasGitignore ? ["notes"] : ["notes", ".gitignore"]
        try withGitStrArray(pathspecList) { pathspec in
            statusOpts.pathspec = pathspec.pointee
            var statusListPtr: OpaquePointer?
            let statusCode = git_status_list_new(&statusListPtr, repo, &statusOpts)
            guard statusCode == 0, let statusList = statusListPtr else {
                throw classifyLibGit2Error(operation: "git status", code: statusCode)
            }
            defer { git_status_list_free(statusList) }

            let indexFlagsMask = GIT_STATUS_INDEX_NEW.rawValue
                | GIT_STATUS_INDEX_MODIFIED.rawValue
                | GIT_STATUS_INDEX_DELETED.rawValue
                | GIT_STATUS_INDEX_RENAMED.rawValue
                | GIT_STATUS_INDEX_TYPECHANGE.rawValue

            let count = git_status_list_entrycount(statusList)
            for idx in 0..<count {
                guard let entry = git_status_byindex(statusList, idx)?.pointee else { continue }
                let flags = entry.status.rawValue
                if flags == GIT_STATUS_CURRENT.rawValue || (flags & GIT_STATUS_IGNORED.rawValue) != 0 {
                    continue
                }
                guard let path = statusEntryPath(entry) else { continue }

                // Strictly stage only `notes/` — and `.gitignore` ONLY if we bootstrapped a brand-new repo
                // that doesn't already track `.gitignore`. Never touch `meetings/`.
                let isEligibleNotes = isNotesPath(path)
                let isInitialGitignore = (path == ".gitignore") && !headHasGitignore && (flags & GIT_STATUS_WT_NEW.rawValue) != 0
                guard isEligibleNotes || isInitialGitignore else { continue }

                if (flags & indexFlagsMask) != 0 {
                    hasIndexChanges = true
                }

                if (flags & GIT_STATUS_WT_DELETED.rawValue) != 0 {
                    let rmCode = path.withCString { git_index_remove_bypath(index, $0) }
                    if rmCode != 0 && rmCode != GIT_ENOTFOUND.rawValue {
                        throw classifyLibGit2Error(operation: "git rm", code: rmCode)
                    }
                    didMutateIndex = true
                } else if (flags & (
                    GIT_STATUS_WT_NEW.rawValue
                    | GIT_STATUS_WT_MODIFIED.rawValue
                    | GIT_STATUS_WT_TYPECHANGE.rawValue
                    | GIT_STATUS_WT_RENAMED.rawValue
                )) != 0 {
                    let addCode = path.withCString { git_index_add_bypath(index, $0) }
                    guard addCode == 0 else {
                        throw classifyLibGit2Error(operation: "git add", code: addCode)
                    }
                    didMutateIndex = true
                }
            }
        }

        // Fast-path: when HEAD exists and nothing under notes/ (or initial .gitignore) changed in workdir or index,
        // avoid rewriting `.git/index` and rebuilding the tree on every idle sync poll.
        if headCommitOID != nil && !didMutateIndex && !hasIndexChanges {
            return false
        }

        if didMutateIndex {
            let writeIndexCode = git_index_write(index)
            guard writeIndexCode == 0 else {
                throw classifyLibGit2Error(operation: "git index-write", code: writeIndexCode)
            }
        }

        // If HEAD is unborn and nothing is staged, nothing to commit.
        if headCommitOID == nil && git_index_entrycount(index) == 0 {
            return false
        }

        var newTreeOID = git_oid()
        let writeTreeCode = git_index_write_tree(&newTreeOID, index)
        guard writeTreeCode == 0 else {
            throw classifyLibGit2Error(operation: "git write-tree", code: writeTreeCode)
        }

        if let headCommitOID {
            let headCommit = try lookupCommit(oid: headCommitOID, in: repo)
            defer { git_commit_free(headCommit) }
            if let headTreeOIDPtr = git_commit_tree_id(headCommit),
               git_oid_equal(&newTreeOID, headTreeOIDPtr) != 0 {
                return false
            }

            let newTree = try lookupTree(oid: newTreeOID, in: repo)
            defer { git_tree_free(newTree) }
            let signature = try makeSignature(in: repo)
            defer { git_signature_free(signature) }

            let device = deviceNameProvider().trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceLabel = device.isEmpty ? "Corvanib" : device
            let message = "Corvanib sync (\(deviceLabel))"

            var newCommitOID = git_oid()
            var parents: [OpaquePointer?] = [headCommit]
            let commitCode = parents.withUnsafeMutableBufferPointer { buf in
                git_commit_create(
                    &newCommitOID,
                    repo,
                    "HEAD",
                    signature,
                    signature,
                    nil,
                    message,
                    newTree,
                    1,
                    buf.baseAddress
                )
            }
            guard commitCode == 0 else {
                throw classifyLibGit2Error(operation: "git commit", code: commitCode)
            }
            return true
        } else {
            // Unborn HEAD: create initial root commit.
            let newTree = try lookupTree(oid: newTreeOID, in: repo)
            defer { git_tree_free(newTree) }
            let signature = try makeSignature(in: repo)
            defer { git_signature_free(signature) }

            let device = deviceNameProvider().trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceLabel = device.isEmpty ? "Corvanib" : device
            let message = "Corvanib sync (\(deviceLabel))"

            var newCommitOID = git_oid()
            let commitCode = git_commit_create(
                &newCommitOID,
                repo,
                "HEAD",
                signature,
                signature,
                nil,
                message,
                newTree,
                0,
                nil
            )
            guard commitCode == 0 else {
                throw classifyLibGit2Error(operation: "git commit", code: commitCode)
            }
            return true
        }
    }

    // MARK: - Remote Operations (Probe, Clone, Fetch, Push)

    private struct RemoteProbeResult {
        let detectedBranch: String?
        let isEmptyRemote: Bool
        let branches: [String]
    }

    private func probeRemote(remoteURL: String, credentials: GitCredentials) throws -> RemoteProbeResult {
        var remotePtr: OpaquePointer?
        let createCode = remoteURL.withCString { git_remote_create_detached(&remotePtr, $0) }
        guard createCode == 0, let remote = remotePtr else {
            throw classifyLibGit2Error(operation: "git ls-remote", code: createCode)
        }
        defer { git_remote_free(remote) }

        let box = CallbackBox(
            credentials: credentials,
            remoteURL: remoteURL,
            knownHostsStore: knownHostsUserDefaults(),
            knownHostsKey: Self.knownHostsDefaultsKey
        )

        var callbacks = git_remote_callbacks()
        configureRemoteCallbacks(&callbacks, box: box)

        var proxyOpts = git_proxy_options()
        git_proxy_options_init(&proxyOpts, UInt32(GIT_PROXY_OPTIONS_VERSION))

        let connectCode = withExtendedLifetime(box) {
            git_remote_connect(remote, GIT_DIRECTION_FETCH, &callbacks, &proxyOpts, nil)
        }
        guard connectCode == 0 else {
            throw classifyLibGit2Error(operation: "git ls-remote", code: connectCode, callbackBox: box)
        }
        defer { git_remote_disconnect(remote) }

        var headsPtr: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
        var count: size_t = 0
        let lsCode = git_remote_ls(&headsPtr, &count, remote)
        guard lsCode == 0 else {
            throw classifyLibGit2Error(operation: "git ls-remote", code: lsCode, callbackBox: box)
        }

        var symrefBranch: String?
        var hasHeadSHA = false
        var branches: [String] = []

        if let heads = headsPtr {
            for i in 0..<count {
                guard let head = heads[i]?.pointee, let rawName = head.name else { continue }
                let name = String(cString: rawName)
                if name == "HEAD" {
                    hasHeadSHA = true
                    if let rawSymref = head.symref_target {
                        let target = String(cString: rawSymref)
                        if target.hasPrefix("refs/heads/") {
                            let b = String(target.dropFirst("refs/heads/".count))
                            if !b.isEmpty {
                                symrefBranch = b
                            }
                        }
                    }
                } else if name.hasPrefix("refs/heads/") {
                    let b = String(name.dropFirst("refs/heads/".count))
                    if !b.isEmpty {
                        branches.append(b)
                    }
                }
            }
        }

        let isEmptyRemote = branches.isEmpty && !hasHeadSHA
        let detectedBranch: String? = {
            if let symrefBranch, !symrefBranch.isEmpty { return symrefBranch }
            if branches.contains("main") { return "main" }
            if branches.contains("master") { return "master" }
            return branches.first
        }()
        return RemoteProbeResult(detectedBranch: detectedBranch, isEmptyRemote: isEmptyRemote, branches: branches)
    }

    private func cloneRepository(
        remoteURL: String,
        to repoURL: URL,
        remoteName: String,
        checkoutBranch: String?,
        credentials: GitCredentials
    ) throws -> OpaquePointer {
        let box = CallbackBox(
            credentials: credentials,
            remoteURL: remoteURL,
            knownHostsStore: knownHostsUserDefaults(),
            knownHostsKey: Self.knownHostsDefaultsKey
        )
        let remoteCreateBox = RemoteCreateBox(remoteName: remoteName)

        var cloneOpts = git_clone_options()
        git_clone_options_init(&cloneOpts, UInt32(GIT_CLONE_OPTIONS_VERSION))
        cloneOpts.checkout_opts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
        configureRemoteCallbacks(&cloneOpts.fetch_opts.callbacks, box: box)

        if remoteName != "origin" {
            cloneOpts.remote_cb = { out, repo, _, url, payload in
                guard let payload, let url else { return GIT_ERROR.rawValue }
                let nameBox = Unmanaged<RemoteCreateBox>.fromOpaque(payload).takeUnretainedValue()
                return nameBox.remoteName.withCString { cName in
                    git_remote_create(out, repo, cName, url)
                }
            }
            cloneOpts.remote_cb_payload = Unmanaged.passUnretained(remoteCreateBox).toOpaque()
        }

        var repoPtr: OpaquePointer?
        let code: Int32 = withExtendedLifetime((box, remoteCreateBox)) {
            if let checkoutBranch {
                return checkoutBranch.withCString { cBranch in
                    cloneOpts.checkout_branch = cBranch
                    return remoteURL.withCString { cRemote in
                        repoURL.path.withCString { cPath in
                            git_clone(&repoPtr, cRemote, cPath, &cloneOpts)
                        }
                    }
                }
            } else {
                return remoteURL.withCString { cRemote in
                    repoURL.path.withCString { cPath in
                        git_clone(&repoPtr, cRemote, cPath, &cloneOpts)
                    }
                }
            }
        }

        guard code == 0, let repo = repoPtr else {
            throw classifyLibGit2Error(operation: "git clone", code: code, callbackBox: box)
        }
        return repo
    }

    private func fetchRemoteBranch(
        remoteName: String,
        remoteURL: String,
        refspec: String,
        trackingRefName: String,
        credentials: GitCredentials,
        in repo: OpaquePointer
    ) throws -> Bool {
        var remotePtr: OpaquePointer?
        let lookupCode = remoteName.withCString { git_remote_lookup(&remotePtr, repo, $0) }
        guard lookupCode == 0, let remote = remotePtr else {
            throw classifyLibGit2Error(operation: "git remote", code: lookupCode)
        }
        defer { git_remote_free(remote) }

        let box = CallbackBox(
            credentials: credentials,
            remoteURL: remoteURL,
            knownHostsStore: knownHostsUserDefaults(),
            knownHostsKey: Self.knownHostsDefaultsKey
        )
        if simulateInitialAuthAttempted {
            box.authAttempted = true
        }

        var fetchOpts = git_fetch_options()
        git_fetch_options_init(&fetchOpts, UInt32(GIT_FETCH_OPTIONS_VERSION))
        fetchOpts.prune = GIT_FETCH_PRUNE
        configureRemoteCallbacks(&fetchOpts.callbacks, box: box)

        let fetchCode: Int32 = withExtendedLifetime(box) {
            withGitStrArray([refspec]) { refspecs in
                git_remote_fetch(remote, refspecs, &fetchOpts, nil)
            }
        }

        if fetchCode != 0 {
            if fetchCode == GIT_EAUTH.rawValue || fetchCode == GIT_ECERTIFICATE.rawValue {
                box.authRejected = true
            }
            if Self.shouldTreatFetchFailureAsMissingRemoteBranch(
                fetchCode: fetchCode,
                errorMessage: lastLibGit2ErrorMessage(),
                callbackBox: box
            ) {
                return false
            }
            throw classifyLibGit2Error(operation: "git fetch", code: fetchCode, callbackBox: box)
        }

        var refPtr: OpaquePointer?
        let refExists = trackingRefName.withCString { git_reference_lookup(&refPtr, repo, $0) } == 0
        if let refPtr { git_reference_free(refPtr) }
        return refExists
    }

    private func pushBranch(
        remoteName: String,
        remoteURL: String,
        branch: String,
        credentials: GitCredentials,
        in repo: OpaquePointer
    ) throws {
        var remotePtr: OpaquePointer?
        let lookupCode = remoteName.withCString { git_remote_lookup(&remotePtr, repo, $0) }
        guard lookupCode == 0, let remote = remotePtr else {
            throw classifyLibGit2Error(operation: "git remote", code: lookupCode)
        }
        defer { git_remote_free(remote) }

        let sourceRef: String = {
            var headRef: OpaquePointer?
            if git_repository_head(&headRef, repo) == 0, let ref = headRef {
                defer { git_reference_free(ref) }
                if let name = git_reference_name(ref) {
                    return String(cString: name)
                }
            }
            return "refs/heads/\(branch)"
        }()
        let refspec = "\(sourceRef):refs/heads/\(branch)"

        let box = CallbackBox(
            credentials: credentials,
            remoteURL: remoteURL,
            knownHostsStore: knownHostsUserDefaults(),
            knownHostsKey: Self.knownHostsDefaultsKey
        )

        var pushOpts = git_push_options()
        git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))
        configureRemoteCallbacks(&pushOpts.callbacks, box: box)

        let pushCode: Int32 = withExtendedLifetime(box) {
            withGitStrArray([refspec]) { refspecs in
                git_remote_push(remote, refspecs, &pushOpts)
            }
        }

        if let rejection = box.lastPushRejection {
            throw GitSyncError.remoteRejected(rejection)
        }
        guard pushCode == 0 else {
            throw classifyLibGit2Error(operation: "git push", code: pushCode, callbackBox: box)
        }

        // Update local tracking ref `refs/remotes/<remoteName>/<branch>` to match pushed tip.
        if let headOID = try? resolveHeadCommitOID(in: repo) {
            var mutableOID = headOID
            var trackingRef: OpaquePointer?
            let trackingName = "refs/remotes/\(remoteName)/\(branch)"
            _ = trackingName.withCString { cName in
                git_reference_create(&trackingRef, repo, cName, &mutableOID, 1, "Corvanib sync push")
            }
            if let trackingRef { git_reference_free(trackingRef) }
        }
    }

    // MARK: - libgit2 Callbacks (Credentials, TLS/SSH Host Key, Push Status)

    private final class RemoteCreateBox {
        let remoteName: String
        init(remoteName: String) {
            self.remoteName = remoteName
        }
    }

    final class CallbackBox {
        let credentials: GitCredentials
        let remoteURL: String
        let knownHostsStore: UserDefaults
        let knownHostsKey: String

        var usernameAttempted = false
        var authAttempted = false
        var authRejected = false
        var missingCredentialsReason: String?
        var lastCertificateError: String?
        var lastPushRejection: String?

        var hasAuthOrCertFailure: Bool {
            missingCredentialsReason != nil || lastCertificateError != nil || authRejected
        }

        init(
            credentials: GitCredentials,
            remoteURL: String,
            knownHostsStore: UserDefaults,
            knownHostsKey: String
        ) {
            self.credentials = credentials
            self.remoteURL = remoteURL
            self.knownHostsStore = knownHostsStore
            self.knownHostsKey = knownHostsKey
        }
    }

    nonisolated static func shouldTreatFetchFailureAsMissingRemoteBranch(
        fetchCode: Int32,
        errorMessage: String,
        callbackBox: CallbackBox
    ) -> Bool {
        guard fetchCode != GIT_EAUTH.rawValue,
              fetchCode != GIT_ECERTIFICATE.rawValue,
              !callbackBox.hasAuthOrCertFailure else {
            return false
        }
        let lower = errorMessage.lowercased()
        return fetchCode == GIT_ENOTFOUND.rawValue
            || lower.contains("couldn't find remote ref")
            || lower.contains("could not find remote ref")
            || lower.contains("doesn't match any")
            || lower.contains("not found")
    }

    private func configureRemoteCallbacks(_ callbacks: inout git_remote_callbacks, box: CallbackBox) {
        git_remote_init_callbacks(&callbacks, UInt32(GIT_REMOTE_CALLBACKS_VERSION))
        callbacks.payload = Unmanaged.passUnretained(box).toOpaque()

        callbacks.credentials = { out, _, usernameFromURL, allowedTypes, payload in
            guard let payload, let out else { return GIT_ERROR.rawValue }
            let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()

            let urlUsername: String? = {
                guard let usernameFromURL else { return nil }
                let str = String(cString: usernameFromURL).trimmingCharacters(in: .whitespacesAndNewlines)
                return str.isEmpty ? nil : str
            }()

            let fallbackSSHUser = box.credentials.sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveSSHUser = urlUsername ?? (fallbackSSHUser.isEmpty ? "git" : fallbackSSHUser)

            // Step 1: SSH username pre-auth query when URL omitted username (does NOT consume authAttempted).
            if (allowedTypes & GIT_CREDENTIAL_USERNAME.rawValue) != 0 {
                if box.usernameAttempted {
                    box.authRejected = true
                    return GIT_EUSER.rawValue
                }
                box.usernameAttempted = true
                return effectiveSSHUser.withCString { git_credential_username_new(out, $0) }
            }

            // Guard against infinite retry loops when credentials are rejected by the server.
            if box.authAttempted {
                box.authRejected = true
                return GIT_EUSER.rawValue
            }

            // Step 2: In-memory SSH key authentication (Ed25519 / OpenSSH PEM via libssh2).
            let allowsSSHMemory = (allowedTypes & GIT_CREDENTIAL_SSH_MEMORY.rawValue) != 0
            let allowsSSHKey = (allowedTypes & GIT_CREDENTIAL_SSH_KEY.rawValue) != 0
            if allowsSSHMemory || allowsSSHKey {
                guard let keyPair = box.credentials.sshKeyPair,
                      !keyPair.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    box.missingCredentialsReason = "SSH authentication required. Generate or import an SSH key in Sync settings."
                    return GIT_EUSER.rawValue
                }
                box.authAttempted = true

                let trimmedPub = keyPair.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let pubKeyOpt: String? = trimmedPub.isEmpty ? nil : trimmedPub
                let passphraseOpt: String? = {
                    guard let pass = keyPair.passphrase, !pass.isEmpty else { return nil }
                    return pass
                }()

                return effectiveSSHUser.withCString { cUser in
                    keyPair.privateKeyPEM.withCString { cPriv in
                        let callWithPub: (UnsafePointer<CChar>?) -> Int32 = { cPub in
                            if let passphraseOpt {
                                return passphraseOpt.withCString { cPass in
                                    git_credential_ssh_key_memory_new(out, cUser, cPub, cPriv, cPass)
                                }
                            } else {
                                return git_credential_ssh_key_memory_new(out, cUser, cPub, cPriv, nil)
                            }
                        }

                        if let pubKeyOpt {
                            return pubKeyOpt.withCString { callWithPub($0) }
                        } else {
                            return callWithPub(nil)
                        }
                    }
                }
            }

            // Step 3: HTTPS Personal Access Token (userpass plaintext).
            if (allowedTypes & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue) != 0 {
                guard let token = box.credentials.httpsToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !token.isEmpty else {
                    box.missingCredentialsReason = "HTTPS authentication required. Add a personal access token in Sync settings."
                    return GIT_EUSER.rawValue
                }
                box.authAttempted = true
                let user = urlUsername ?? "x-access-token"
                return user.withCString { cUser in
                    token.withCString { cToken in
                        git_credential_userpass_plaintext_new(out, cUser, cToken)
                    }
                }
            }

            if (allowedTypes & GIT_CREDENTIAL_DEFAULT.rawValue) != 0 {
                box.authAttempted = true
                return git_credential_default_new(out)
            }

            return GIT_PASSTHROUGH.rawValue
        }

        callbacks.certificate_check = { cert, valid, host, payload in
            guard let payload else { return valid != 0 ? 0 : GIT_ECERTIFICATE.rawValue }
            let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
            let hostName = host.map { String(cString: $0) } ?? ""

            guard let cert else {
                if valid == 0 {
                    box.lastCertificateError = "Server certificate verification failed for \(hostName)."
                    return GIT_ECERTIFICATE.rawValue
                }
                return 0
            }

            switch cert.pointee.cert_type {
            case GIT_CERT_HOSTKEY_LIBSSH2:
                let hostKey = UnsafeRawPointer(cert).assumingMemoryBound(to: git_cert_hostkey.self).pointee
                let fingerprint = LibGit2SyncEngine.extractHostKeyFingerprint(hostKey)
                let hostKeyLookup = hostName.lowercased()
                if !hostKeyLookup.isEmpty, let fingerprint {
                    var known = box.knownHostsStore.dictionary(forKey: box.knownHostsKey) as? [String: String] ?? [:]
                    if let existing = known[hostKeyLookup] {
                        if existing != fingerprint {
                            DiagnosticLog.log(.app, "libgit2 ssh host key mismatch host=\(hostKeyLookup)")
                            box.lastCertificateError = "SSH host key changed for \(hostName) (expected \(existing), got \(fingerprint))."
                            return GIT_ECERTIFICATE.rawValue
                        }
                    } else {
                        // Trust On First Use (TOFU): persist SHA-256 fingerprint for subsequent verification.
                        known[hostKeyLookup] = fingerprint
                        box.knownHostsStore.set(known, forKey: box.knownHostsKey)
                        DiagnosticLog.log(.app, "libgit2 ssh host key trusted (TOFU) host=\(hostKeyLookup) fp=\(fingerprint)")
                    }
                }
                return 0

            case GIT_CERT_X509:
                if valid != 0 {
                    return 0
                }
                box.lastCertificateError = "TLS certificate verification failed for \(hostName)."
                return GIT_ECERTIFICATE.rawValue

            default:
                if valid != 0 {
                    return 0
                }
                box.lastCertificateError = "Certificate verification failed for \(hostName)."
                return GIT_ECERTIFICATE.rawValue
            }
        }

        callbacks.push_update_reference = { refname, status, payload in
            guard let status else { return 0 }
            let reason = String(cString: status)
            let ref = refname.map { String(cString: $0) } ?? "HEAD"
            if let payload {
                let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
                box.lastPushRejection = "\(ref): \(reason)"
            }
            return GIT_ENONFASTFORWARD.rawValue
        }
    }

    private static func extractHostKeyFingerprint(_ hostKey: git_cert_hostkey) -> String? {
        if (hostKey.type.rawValue & GIT_CERT_SSH_SHA256.rawValue) != 0 {
            var hash = hostKey.hash_sha256
            let data = withUnsafeBytes(of: &hash) { Data($0) }
            let encoded = data.base64EncodedString().replacingOccurrences(of: "=", with: "")
            return "SHA256:\(encoded)"
        }
        if (hostKey.type.rawValue & GIT_CERT_SSH_RAW.rawValue) != 0,
           let rawPtr = hostKey.hostkey,
           hostKey.hostkey_len > 0 {
            let rawData = Data(bytes: rawPtr, count: hostKey.hostkey_len)
            return GitSSHKeyStore.fingerprintSHA256(forPublicKeyBlob: rawData)
        }
        if (hostKey.type.rawValue & GIT_CERT_SSH_SHA1.rawValue) != 0 {
            var hash = hostKey.hash_sha1
            let data = withUnsafeBytes(of: &hash) { Data($0) }
            let hex = data.map { String(format: "%02x", $0) }.joined(separator: ":")
            return "SHA1:\(hex)"
        }
        return nil
    }

    // MARK: - Low-Level libgit2 Repository Helpers

    private func openRepository(at url: URL) throws -> OpaquePointer {
        var repoPtr: OpaquePointer?
        let code = url.path.withCString { git_repository_open(&repoPtr, $0) }
        guard code == 0, let repo = repoPtr else {
            if code == GIT_ENOTFOUND.rawValue {
                throw GitSyncError.notAGitRepository
            }
            throw classifyLibGit2Error(operation: "git open", code: code)
        }
        return repo
    }

    private func initRepository(at url: URL, initialBranch: String) throws -> OpaquePointer {
        var opts = git_repository_init_options()
        git_repository_init_options_init(&opts, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION))
        opts.flags = GIT_REPOSITORY_INIT_MKPATH.rawValue

        var repoPtr: OpaquePointer?
        let code: Int32 = initialBranch.withCString { cBranch in
            opts.initial_head = cBranch
            return url.path.withCString { cPath in
                git_repository_init_ext(&repoPtr, cPath, &opts)
            }
        }
        guard code == 0, let repo = repoPtr else {
            throw classifyLibGit2Error(operation: "git init", code: code)
        }
        return repo
    }

    private func configureRemote(name: String, url: String, in repo: OpaquePointer) throws {
        var existingPtr: OpaquePointer?
        let lookupCode = name.withCString { git_remote_lookup(&existingPtr, repo, $0) }
        if lookupCode == 0, let existing = existingPtr {
            defer { git_remote_free(existing) }
            let currentURL = git_remote_url(existing).map { String(cString: $0) } ?? ""
            if currentURL != url {
                let setCode = name.withCString { cName in
                    url.withCString { cURL in
                        git_remote_set_url(repo, cName, cURL)
                    }
                }
                guard setCode == 0 else {
                    throw classifyLibGit2Error(operation: "git remote set-url", code: setCode)
                }
            }
        } else {
            var createdPtr: OpaquePointer?
            let createCode = name.withCString { cName in
                url.withCString { cURL in
                    git_remote_create(&createdPtr, repo, cName, cURL)
                }
            }
            if let createdPtr { git_remote_free(createdPtr) }
            guard createCode == 0 else {
                throw classifyLibGit2Error(operation: "git remote add", code: createCode)
            }
        }
    }

    private func ensureGitIdentity(in repo: OpaquePointer) throws {
        var cfgPtr: OpaquePointer?
        let cfgCode = git_repository_config(&cfgPtr, repo)
        guard cfgCode == 0, let cfg = cfgPtr else {
            throw classifyLibGit2Error(operation: "git config", code: cfgCode)
        }
        defer { git_config_free(cfg) }

        if readConfigString("user.name", from: cfg) == nil {
            let code = git_config_set_string(cfg, "user.name", "Corvanib")
            guard code == 0 else {
                throw classifyLibGit2Error(operation: "git config user.name", code: code)
            }
        }
        if readConfigString("user.email", from: cfg) == nil {
            let code = git_config_set_string(cfg, "user.email", "corvanib@local")
            guard code == 0 else {
                throw classifyLibGit2Error(operation: "git config user.email", code: code)
            }
        }
    }

    private func readConfigString(_ key: String, from cfg: OpaquePointer) -> String? {
        var snapshotPtr: OpaquePointer?
        guard git_config_snapshot(&snapshotPtr, cfg) == 0, let snapshot = snapshotPtr else {
            return nil
        }
        defer { git_config_free(snapshot) }

        var rawVal: UnsafePointer<CChar>?
        guard key.withCString({ git_config_get_string(&rawVal, snapshot, $0) }) == 0,
              let rawVal else {
            return nil
        }
        let trimmed = String(cString: rawVal).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func makeSignature(in repo: OpaquePointer) throws -> UnsafeMutablePointer<git_signature> {
        var userName = "Corvanib"
        var userEmail = "corvanib@local"

        var cfgPtr: OpaquePointer?
        if git_repository_config(&cfgPtr, repo) == 0, let cfg = cfgPtr {
            defer { git_config_free(cfg) }
            if let name = readConfigString("user.name", from: cfg) { userName = name }
            if let email = readConfigString("user.email", from: cfg) { userEmail = email }
        }

        let now = nowProvider()
        let timestamp = git_time_t(now.timeIntervalSince1970)
        let offsetMinutes = Int32(TimeZone.current.secondsFromGMT(for: now) / 60)

        var sigPtr: UnsafeMutablePointer<git_signature>?
        let code = userName.withCString { cName in
            userEmail.withCString { cEmail in
                git_signature_new(&sigPtr, cName, cEmail, timestamp, offsetMinutes)
            }
        }
        guard code == 0, let sig = sigPtr else {
            throw classifyLibGit2Error(operation: "git signature", code: code)
        }
        return sig
    }

    private func resolveHeadCommitOID(in repo: OpaquePointer) throws -> git_oid? {
        if git_repository_head_unborn(repo) == 1 {
            return nil
        }
        var headRef: OpaquePointer?
        let code = git_repository_head(&headRef, repo)
        if code == GIT_EUNBORNBRANCH.rawValue || code == GIT_ENOTFOUND.rawValue {
            return nil
        }
        guard code == 0, let ref = headRef else {
            throw classifyLibGit2Error(operation: "git rev-parse HEAD", code: code)
        }
        defer { git_reference_free(ref) }

        var objPtr: OpaquePointer?
        let peelCode = git_reference_peel(&objPtr, ref, GIT_OBJECT_COMMIT)
        guard peelCode == 0, let obj = objPtr else {
            throw classifyLibGit2Error(operation: "git peel HEAD", code: peelCode)
        }
        defer { git_object_free(obj) }

        guard let oidPtr = git_object_id(obj) else { return nil }
        return oidPtr.pointee
    }

    private func resolveReferenceCommitOID(name: String, in repo: OpaquePointer) throws -> git_oid? {
        var refPtr: OpaquePointer?
        let code = name.withCString { git_reference_lookup(&refPtr, repo, $0) }
        if code == GIT_ENOTFOUND.rawValue {
            return nil
        }
        guard code == 0, let ref = refPtr else {
            throw classifyLibGit2Error(operation: "git rev-parse \(name)", code: code)
        }
        defer { git_reference_free(ref) }

        var objPtr: OpaquePointer?
        let peelCode = git_reference_peel(&objPtr, ref, GIT_OBJECT_COMMIT)
        guard peelCode == 0, let obj = objPtr else {
            throw classifyLibGit2Error(operation: "git peel \(name)", code: peelCode)
        }
        defer { git_object_free(obj) }

        guard let oidPtr = git_object_id(obj) else { return nil }
        return oidPtr.pointee
    }

    private func lookupCommit(oid: git_oid, in repo: OpaquePointer) throws -> OpaquePointer {
        var mutableOID = oid
        var commitPtr: OpaquePointer?
        let code = git_commit_lookup(&commitPtr, repo, &mutableOID)
        guard code == 0, let commit = commitPtr else {
            throw classifyLibGit2Error(operation: "git commit-lookup", code: code)
        }
        return commit
    }

    private func lookupTree(oid: git_oid, in repo: OpaquePointer) throws -> OpaquePointer {
        var mutableOID = oid
        var treePtr: OpaquePointer?
        let code = git_tree_lookup(&treePtr, repo, &mutableOID)
        guard code == 0, let tree = treePtr else {
            throw classifyLibGit2Error(operation: "git tree-lookup", code: code)
        }
        return tree
    }

    private func lookupCommitTree(commit: OpaquePointer) throws -> OpaquePointer {
        var treePtr: OpaquePointer?
        let code = git_commit_tree(&treePtr, commit)
        guard code == 0, let tree = treePtr else {
            throw classifyLibGit2Error(operation: "git commit-tree", code: code)
        }
        return tree
    }

    private func setLocalBranch(
        _ branch: String,
        to oid: git_oid,
        logMessage: String,
        in repo: OpaquePointer
    ) throws {
        let refName = "refs/heads/\(branch)"
        var mutableOID = oid
        var refPtr: OpaquePointer?
        let refCode = refName.withCString { cRef in
            logMessage.withCString { cMsg in
                git_reference_create(&refPtr, repo, cRef, &mutableOID, 1, cMsg)
            }
        }
        if let refPtr { git_reference_free(refPtr) }
        guard refCode == 0 else {
            throw classifyLibGit2Error(operation: "git update-ref", code: refCode)
        }

        let headCode = refName.withCString { git_repository_set_head(repo, $0) }
        guard headCode == 0 else {
            throw classifyLibGit2Error(operation: "git set-head", code: headCode)
        }
    }

    private func checkoutTreeAndSyncIndex(_ tree: OpaquePointer, in repo: OpaquePointer) throws {
        var checkoutOpts = git_checkout_options()
        git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        // `GIT_CHECKOUT_FORCE` updates tracked files cleanly while leaving untracked files intact.
        checkoutOpts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue

        let checkoutCode = git_checkout_tree(repo, tree, &checkoutOpts)
        guard checkoutCode == 0 else {
            throw classifyLibGit2Error(operation: "git checkout", code: checkoutCode)
        }

        var indexPtr: OpaquePointer?
        let indexCode = git_repository_index(&indexPtr, repo)
        guard indexCode == 0, let index = indexPtr else {
            throw classifyLibGit2Error(operation: "git index", code: indexCode)
        }
        defer { git_index_free(index) }

        let readCode = git_index_read_tree(index, tree)
        guard readCode == 0 else {
            throw classifyLibGit2Error(operation: "git index-read-tree", code: readCode)
        }
        let writeCode = git_index_write(index)
        guard writeCode == 0 else {
            throw classifyLibGit2Error(operation: "git index-write", code: writeCode)
        }
    }

    private func aheadBehindCounts(
        local: git_oid,
        upstream: git_oid,
        in repo: OpaquePointer
    ) throws -> (ahead: Int, behind: Int) {
        var localOID = local
        var upstreamOID = upstream
        var ahead: size_t = 0
        var behind: size_t = 0
        let code = git_graph_ahead_behind(&ahead, &behind, repo, &localOID, &upstreamOID)
        guard code == 0 else {
            throw classifyLibGit2Error(operation: "git ahead-behind", code: code)
        }
        return (Int(ahead), Int(behind))
    }

    private func countCommits(in repo: OpaquePointer, from oid: git_oid) -> Int {
        var walkPtr: OpaquePointer?
        guard git_revwalk_new(&walkPtr, repo) == 0, let walk = walkPtr else {
            return 0
        }
        defer { git_revwalk_free(walk) }

        var mutableOID = oid
        guard git_revwalk_push(walk, &mutableOID) == 0 else {
            return 0
        }

        var count = 0
        var nextOID = git_oid()
        while git_revwalk_next(&nextOID, walk) == 0 {
            count += 1
        }
        return count
    }

    private func remoteDeltaPaths(
        localOID: git_oid,
        remoteOID: git_oid,
        localCommit: OpaquePointer,
        remoteCommit: OpaquePointer,
        in repo: OpaquePointer
    ) -> [String] {
        guard let remoteTree = try? lookupCommitTree(commit: remoteCommit) else {
            return []
        }
        defer { git_tree_free(remoteTree) }

        var localMutable = localOID
        var remoteMutable = remoteOID
        var baseOID = git_oid()
        if git_merge_base(&baseOID, repo, &localMutable, &remoteMutable) == 0,
           let baseCommit = try? lookupCommit(oid: baseOID, in: repo) {
            defer { git_commit_free(baseCommit) }
            if let baseTree = try? lookupCommitTree(commit: baseCommit) {
                defer { git_tree_free(baseTree) }
                return diffTreePaths(oldTree: baseTree, newTree: remoteTree, in: repo)
            }
        }

        // Unrelated histories fallback: diff local tree -> remote tree.
        if let localTree = try? lookupCommitTree(commit: localCommit) {
            defer { git_tree_free(localTree) }
            return diffTreePaths(oldTree: localTree, newTree: remoteTree, in: repo)
        }
        return []
    }

    private func diffTreePaths(oldTree: OpaquePointer?, newTree: OpaquePointer?, in repo: OpaquePointer) -> [String] {
        var diffPtr: OpaquePointer?
        guard git_diff_tree_to_tree(&diffPtr, repo, oldTree, newTree, nil) == 0, let diff = diffPtr else {
            return []
        }
        defer { git_diff_free(diff) }

        var paths: [String] = []
        let count = git_diff_num_deltas(diff)
        paths.reserveCapacity(count)
        for i in 0..<count {
            guard let delta = git_diff_get_delta(diff, i)?.pointee else { continue }
            if let newPath = delta.new_file.path {
                paths.append(String(cString: newPath))
            } else if let oldPath = delta.old_file.path {
                paths.append(String(cString: oldPath))
            }
        }
        return paths
    }

    private final class TreePathCollector {
        var paths: [String] = []
    }

    private func listTreePaths(in tree: OpaquePointer) -> [String] {
        let collector = TreePathCollector()
        withExtendedLifetime(collector) {
            let payload = Unmanaged.passUnretained(collector).toOpaque()
            _ = git_tree_walk(tree, GIT_TREEWALK_PRE, { root, entry, payload in
                guard let payload, let entry else { return 0 }
                if git_tree_entry_type(entry) != GIT_OBJECT_BLOB {
                    return 0
                }
                guard let namePtr = git_tree_entry_name(entry) else { return 0 }
                let name = String(cString: namePtr)
                let prefix = root.map { String(cString: $0) } ?? ""
                let box = Unmanaged<TreePathCollector>.fromOpaque(payload).takeUnretainedValue()
                box.paths.append(prefix + name)
                return 0
            }, payload)
        }
        return collector.paths
    }

    // MARK: - Error Classification

    private func lastLibGit2ErrorMessage() -> String {
        guard let err = git_error_last()?.pointee, let msg = err.message else {
            return ""
        }
        return String(cString: msg).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func classifyLibGit2Error(
        operation: String,
        code: Int32,
        callbackBox: CallbackBox? = nil
    ) -> GitSyncError {
        let lastErr = git_error_last()?.pointee
        let klass = lastErr?.klass ?? Int32(GIT_ERROR_NONE.rawValue)
        let rawMessage: String = {
            if let msg = lastErr?.message {
                return String(cString: msg).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }()
        return Self.classifyLibGit2Error(
            operation: operation,
            code: code,
            klass: klass,
            rawMessage: rawMessage,
            callbackBox: callbackBox
        )
    }

    nonisolated static func classifyLibGit2Error(
        operation: String,
        code: Int32,
        klass: Int32,
        rawMessage: String,
        callbackBox: CallbackBox? = nil
    ) -> GitSyncError {
        if let pushRejection = callbackBox?.lastPushRejection {
            return .remoteRejected(pushRejection)
        }
        if let certError = callbackBox?.lastCertificateError {
            return .authenticationFailed(certError)
        }
        if let missingCreds = callbackBox?.missingCredentialsReason {
            return .authenticationFailed(missingCreds)
        }

        let lower = rawMessage.lowercased()

        if code == GIT_EAUTH.rawValue || code == GIT_ECERTIFICATE.rawValue {
            return .authenticationFailed(rawMessage)
        }
        if code == GIT_EUSER.rawValue && callbackBox?.authRejected == true {
            return .authenticationFailed(
                rawMessage.isEmpty
                    ? "Authentication was rejected by the remote server. Check your SSH key or personal access token."
                    : rawMessage
            )
        }
        if code == GIT_ENONFASTFORWARD.rawValue {
            return .remoteRejected(rawMessage)
        }
        if klass == Int32(GIT_ERROR_SSL.rawValue) {
            return .authenticationFailed(rawMessage)
        }
        if klass == Int32(GIT_ERROR_SSH.rawValue) {
            let sshAuthTerms = ["auth", "publickey", "permission denied", "key", "passphrase", "userauth", "callback"]
            if callbackBox?.authRejected == true || sshAuthTerms.contains(where: { lower.contains($0) }) {
                return .authenticationFailed(rawMessage)
            }
            return .networkUnavailable(rawMessage)
        }

        let authIndicators = [
            "authentication failed",
            "credentials",
            "unauthorized",
            "access denied",
            "permission denied",
            "publickey",
            "status code: 401",
            "status code: 403",
            "returned error: 401",
            "returned error: 403",
            "certificate",
            "host key",
        ]
        if authIndicators.contains(where: { lower.contains($0) }) {
            return .authenticationFailed(rawMessage)
        }

        let rejectionIndicators = [
            "non-fast-forward",
            "rejected",
            "fetch first",
            "cannot update",
        ]
        if rejectionIndicators.contains(where: { lower.contains($0) }) {
            return .remoteRejected(rawMessage)
        }

        let networkIndicators = [
            "failed to resolve",
            "could not resolve",
            "failed to connect",
            "connection refused",
            "connection reset",
            "timed out",
            "network is unreachable",
            "no route to host",
            "cannot connect",
            "unable to connect",
            "socket",
        ]
        if klass == Int32(GIT_ERROR_NET.rawValue) || networkIndicators.contains(where: { lower.contains($0) }) {
            return .networkUnavailable(rawMessage)
        }

        return .commandFailed(command: operation, exitCode: code, stderr: rawMessage)
    }

    // MARK: - Filesystem, Path, & Formatting Helpers

    private func isGitRepository(_ repoURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: repoURL.appendingPathComponent(".git").path)
    }

    private func isDirectoryMissingOrEmpty(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        guard let contents = try? fm.contentsOfDirectory(atPath: url.path) else { return false }
        return contents.isEmpty
    }

    private func copyMarkdownFilesNonDestructively(from sourceDir: URL, to destinationDir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDir.path) else { return }

        let resolvedSource = sourceDir.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedDestination = destinationDir.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedSource != resolvedDestination else { return }

        if !fm.fileExists(atPath: destinationDir.path) {
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        }

        let items = try fm.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        for item in items where item.pathExtension.lowercased() == "md" {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let target = destinationDir.appendingPathComponent(item.lastPathComponent)
            guard !fm.fileExists(atPath: target.path) else { continue }
            try fm.copyItem(at: item, to: target)
        }
    }

    private func statusEntryPath(_ entry: git_status_entry) -> String? {
        if let delta = entry.index_to_workdir?.pointee {
            if let path = delta.new_file.path { return String(cString: path) }
            if let path = delta.old_file.path { return String(cString: path) }
        }
        if let delta = entry.head_to_index?.pointee {
            if let path = delta.new_file.path { return String(cString: path) }
            if let path = delta.old_file.path { return String(cString: path) }
        }
        return nil
    }

    private func isNotesPath(_ relativePath: String) -> Bool {
        relativePath == "notes" || relativePath.hasPrefix("notes/")
    }

    private func sectionForRelativePath(_ relativePath: String) -> GitSyncSection? {
        if relativePath == "notes" || relativePath.hasPrefix("notes/") {
            return .notes
        }
        if relativePath == "meetings" || relativePath.hasPrefix("meetings/") {
            return .meetings
        }
        return nil
    }

    private func sections(for relativePaths: [String]) -> Set<GitSyncSection> {
        var result = Set<GitSyncSection>()
        for path in relativePaths {
            if let section = sectionForRelativePath(path) {
                result.insert(section)
            }
        }
        return result
    }

    private func extractNoteMetadata(
        from data: Data,
        relativePath: String,
        repoURL: URL
    ) -> (title: String, id: UUID?) {
        let url = repoURL.appendingPathComponent(relativePath)
        guard url.pathExtension.lowercased() == "md",
              let text = String(data: data, encoding: .utf8) else {
            return (url.deletingPathExtension().lastPathComponent, nil)
        }
        let doc = NoteMarkdownCodec.decode(text, fileURL: url)
        return (doc.displayTitle, doc.id)
    }

    private func uniqueConflictRelativePath(
        for originalRelativePath: String,
        now: Date,
        in index: OpaquePointer,
        reservedPaths: Set<String>,
        repoURL: URL
    ) -> String {
        let nsPath = originalRelativePath as NSString
        let dir = nsPath.deletingLastPathComponent
        let filename = nsPath.lastPathComponent as NSString
        let stem = filename.deletingPathExtension
        let ext = filename.pathExtension
        let stamp = Self.formatConflictFilenameTimestamp(now)

        func compose(suffix: Int?) -> String {
            let suffixPart = suffix.map { "-\($0)" } ?? ""
            let leaf = ext.isEmpty
                ? "\(stem) (Conflict \(stamp))\(suffixPart)"
                : "\(stem) (Conflict \(stamp))\(suffixPart).\(ext)"
            return dir.isEmpty ? leaf : "\(dir)/\(leaf)"
        }

        let fm = FileManager.default
        func isAvailable(_ candidate: String) -> Bool {
            if reservedPaths.contains(candidate) { return false }
            if fm.fileExists(atPath: repoURL.appendingPathComponent(candidate).path) { return false }
            let existsInIndex = candidate.withCString { git_index_get_bypath(index, $0, 0) != nil }
            return !existsInIndex
        }

        let initial = compose(suffix: nil)
        if isAvailable(initial) {
            return initial
        }

        var idx = 2
        while true {
            let candidate = compose(suffix: idx)
            if isAvailable(candidate) {
                return candidate
            }
            idx += 1
        }
    }

    private static func formatConflictFilenameTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        return formatter.string(from: date)
    }

    private static func formatConflictCalloutTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private func withGitStrArray<R>(
        _ strings: [String],
        _ body: (UnsafePointer<git_strarray>) throws -> R
    ) rethrows -> R {
        var cStrings: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        defer {
            for ptr in cStrings {
                if let ptr { free(ptr) }
            }
        }
        return try cStrings.withUnsafeMutableBufferPointer { buffer in
            var array = git_strarray(strings: buffer.baseAddress, count: strings.count)
            return try body(&array)
        }
    }
}
