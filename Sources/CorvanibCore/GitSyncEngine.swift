#if os(macOS)
import Foundation

/// Single-flight, local-first two-way Git Sync engine for Corvanib's Markdown notes and meetings.
///
/// All Git operations are serialized by this actor so no two commands ever contend on `.git/index.lock`.
public actor GitSyncEngine {
    public static let managedGitignoreBegin = "# BEGIN CORVANIB MANAGED"
    public static let managedGitignoreEnd = "# END CORVANIB MANAGED"

    private let runner: GitProcessRunner
    private let hostNameProvider: @Sendable () -> String
    private let nowProvider: @Sendable () -> Date

    public init(
        runner: GitProcessRunner = GitProcessRunner(),
        hostNameProvider: @escaping @Sendable () -> String = {
            Host.current().localizedName ?? "Mac"
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.hostNameProvider = hostNameProvider
        self.nowProvider = nowProvider
    }

    // MARK: - Connection Testing

    /// Probes `remoteURL` with `git ls-remote` to verify reachability, detect the default branch,
    /// and check whether the remote repository is empty.
    public func testConnection(remoteURL: String, token: String? = nil) async -> GitConnectionTestResult {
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
            let probe = try await probeRemote(remoteURL: trimmed, token: token)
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

    /// Prepares the local Git Sync repository: clones a non-empty remote into an empty folder or
    /// initializes a fresh repository, configures the remote and fallback identity, maintains the
    /// managed `.gitignore` block, and non-destructively migrates existing Markdown files.
    public func prepareRepository(
        config: GitSyncConfig,
        existingNotesDir: URL? = nil,
        existingMeetingsDir: URL? = nil,
        token: String? = nil
    ) async throws {
        let trimmedRepoPath = config.repositoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRepoPath.isEmpty else {
            throw GitSyncError.invalidConfiguration("Repository path cannot be empty.")
        }

        let fm = FileManager.default
        let repoURL = config.repositoryURL
        let remoteURL = config.trimmedRemoteURL
        let remoteName = config.effectiveRemoteName
        let branch = config.effectiveBranch
        let effectiveToken = effectiveHTTPSToken(token, remoteURL: remoteURL)

        if !isGitRepository(repoURL) {
            var cloned = false
            if !remoteURL.isEmpty && isDirectoryMissingOrEmpty(repoURL) {
                let probe = try await probeRemote(remoteURL: remoteURL, token: effectiveToken)
                if !probe.isEmptyRemote {
                    let parentDir = repoURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parentDir.path) {
                        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    }

                    let branchClone = try await runner.run(
                        ["clone", "--origin", remoteName, "--branch", branch, remoteURL, repoURL.path],
                        timeout: GitProcessRunner.networkTimeout,
                        httpsToken: effectiveToken,
                        remoteURL: remoteURL
                    )
                    if branchClone.exitCode == 0 {
                        cloned = true
                    } else if isRemoteBranchMissingError(branchClone.stderr) {
                        // Fall back to cloning the remote's default branch if the configured branch does not exist yet.
                        if !isGitRepository(repoURL) {
                            try await runner.runChecked(
                                ["clone", "--origin", remoteName, remoteURL, repoURL.path],
                                timeout: GitProcessRunner.networkTimeout,
                                httpsToken: effectiveToken,
                                remoteURL: remoteURL
                            )
                            cloned = true
                        }
                    } else {
                        throw GitProcessRunner.classifyError(
                            command: "git clone",
                            exitCode: branchClone.exitCode,
                            stderr: branchClone.stderr
                        )
                    }
                }
            }

            if !cloned {
                if !fm.fileExists(atPath: repoURL.path) {
                    try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
                }
                let initResult = try await runner.run(["init", "-b", branch], in: repoURL)
                if initResult.exitCode != 0 {
                    // Fallback for older Git binaries without `init -b`.
                    try await runner.runChecked(["init"], in: repoURL)
                    try await runner.runChecked(["symbolic-ref", "HEAD", "refs/heads/\(branch)"], in: repoURL)
                }
                if !remoteURL.isEmpty {
                    try await configureRemote(name: remoteName, url: remoteURL, in: repoURL)
                }
            }
        } else if !remoteURL.isEmpty {
            try await configureRemote(name: remoteName, url: remoteURL, in: repoURL)
        }

        try await ensureGitIdentity(in: repoURL)

        if !fm.fileExists(atPath: config.notesDirectoryURL.path) {
            try fm.createDirectory(at: config.notesDirectoryURL, withIntermediateDirectories: true)
        }
        if config.syncMeetings && !fm.fileExists(atPath: config.meetingsDirectoryURL.path) {
            try fm.createDirectory(at: config.meetingsDirectoryURL, withIntermediateDirectories: true)
        }

        try updateManagedGitignore(in: repoURL, syncMeetings: config.syncMeetings)

        if let existingNotesDir {
            try copyMarkdownFilesNonDestructively(from: existingNotesDir, to: config.notesDirectoryURL)
            try NoteImages.copyAssetsNonDestructively(from: existingNotesDir, to: config.notesDirectoryURL)
        }
        if config.syncMeetings, let existingMeetingsDir {
            try copyMarkdownFilesNonDestructively(from: existingMeetingsDir, to: config.meetingsDirectoryURL)
        }

        DiagnosticLog.log(.app, "git sync repository prepared syncMeetings=\(config.syncMeetings) hasRemote=\(!remoteURL.isEmpty)")
    }

    // MARK: - Quick Status Check

    /// Fast `git status --porcelain` check used to gate debounced UI/background sync triggers.
    public func hasLocalChanges(in repoURL: URL) async -> Bool {
        guard isGitRepository(repoURL) else { return false }
        guard let result = try? await runner.run(["status", "--porcelain"], in: repoURL, timeout: 10) else {
            return false
        }
        return result.exitCode == 0 && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Two-Way Sync

    /// Performs a complete self-healing, two-way Git synchronization cycle:
    /// 1. Heals any interrupted merge/rebase/cherry-pick state.
    /// 2. Updates managed `.gitignore` rules and ensures local commit identity.
    /// 3. Commits local working-tree changes.
    /// 4. Fetches, fast-forwards or merges remote commits, resolves any conflicts per `config.conflictStrategy`,
    ///    and pushes local changes back to the remote.
    public func sync(config: GitSyncConfig, token: String? = nil) async throws -> GitSyncOutcome {
        let trimmedRepoPath = config.repositoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRepoPath.isEmpty else {
            throw GitSyncError.invalidConfiguration("Repository path cannot be empty.")
        }

        let repoURL = config.repositoryURL
        guard isGitRepository(repoURL) else {
            throw GitSyncError.notAGitRepository
        }

        let remoteURL = config.trimmedRemoteURL
        let remoteName = config.effectiveRemoteName
        let branch = config.effectiveBranch
        let effectiveToken = effectiveHTTPSToken(token, remoteURL: remoteURL)

        // 1. Self-healing pre-check.
        try await healRepositoryIfNeeded(in: repoURL)

        // 2. Keep managed `.gitignore` aligned with `syncMeetings`.
        try updateManagedGitignore(in: repoURL, syncMeetings: config.syncMeetings)

        // 3. Ensure remote configuration and local identity.
        if !remoteURL.isEmpty {
            try await configureRemote(name: remoteName, url: remoteURL, in: repoURL)
        }
        try await ensureGitIdentity(in: repoURL)

        // 4. Stage & commit any local changes (respecting `.gitignore`).
        let didCommitLocal = try await commitLocalChangesIfNeeded(in: repoURL)

        // Local-only mode (no remote URL configured): versioning still works cleanly.
        if remoteURL.isEmpty {
            return GitSyncOutcome(
                status: didCommitLocal ? .synced(pulledCommits: 0, pushedCommits: 0) : .upToDate,
                timestamp: nowProvider(),
                changedSections: []
            )
        }

        // 5. Remote sync loop (1 automatic retry if remote advances mid-push).
        var totalPulled = 0
        var totalPushed = 0
        var changedSections = Set<GitSyncSection>()
        var allConflictRecords: [GitSyncConflictRecord] = []

        for attempt in 0...1 {
            let hasLocalHead = await revExists("HEAD", in: repoURL)

            let fetchResult = try await runner.run(
                ["fetch", "--prune", remoteName, branch],
                in: repoURL,
                timeout: GitProcessRunner.networkTimeout,
                httpsToken: effectiveToken,
                remoteURL: remoteURL
            )

            if fetchResult.exitCode != 0 {
                if isRemoteBranchMissingError(fetchResult.stderr) {
                    // Empty remote or remote branch does not exist yet.
                    if hasLocalHead {
                        let count = await commitCount(ref: "HEAD", in: repoURL)
                        try await pushBranch(
                            remoteName: remoteName,
                            branch: branch,
                            in: repoURL,
                            token: effectiveToken,
                            remoteURL: remoteURL
                        )
                        totalPushed += max(1, count)
                    }
                    break
                }
                throw GitProcessRunner.classifyError(
                    command: "git fetch",
                    exitCode: fetchResult.exitCode,
                    stderr: fetchResult.stderr
                )
            }

            let remoteRef = await resolveFetchedRemoteRef(remoteName: remoteName, branch: branch, in: repoURL)

            if !hasLocalHead {
                let remoteFiles = await listTreeFiles(ref: remoteRef, in: repoURL)
                changedSections.formUnion(sections(for: remoteFiles))
                let pulled = await commitCount(ref: remoteRef, in: repoURL)
                try await runner.runChecked(
                    ["checkout", "-B", branch, "--track", remoteRef],
                    in: repoURL
                )
                totalPulled += pulled
                break
            }

            let (ahead, behind) = try await aheadBehindCounts(
                localRef: "HEAD",
                remoteRef: remoteRef,
                in: repoURL
            )

            if ahead == 0 && behind == 0 {
                break
            }

            if ahead > 0 && behind == 0 {
                do {
                    try await pushBranch(
                        remoteName: remoteName,
                        branch: branch,
                        in: repoURL,
                        token: effectiveToken,
                        remoteURL: remoteURL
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
                let remoteChanged = await diffNameOnly(from: "HEAD", to: remoteRef, threeDot: false, in: repoURL)
                changedSections.formUnion(sections(for: remoteChanged))
                try await runner.runChecked(["merge", "--ff-only", remoteRef], in: repoURL)
                totalPulled += behind
                break
            }

            // Diverged: ahead > 0 && behind > 0.
            let remoteChanged = await diffNameOnly(from: "HEAD", to: remoteRef, threeDot: true, in: repoURL)
            changedSections.formUnion(sections(for: remoteChanged))

            var mergeResult = try await runner.run(
                ["-c", "commit.gpgsign=false", "merge", "--no-edit", "-X", "patience", remoteRef],
                in: repoURL
            )
            if mergeResult.exitCode != 0 && mergeResult.stderr.lowercased().contains("refusing to merge unrelated histories") {
                mergeResult = try await runner.run(
                    ["-c", "commit.gpgsign=false", "merge", "--no-edit", "--allow-unrelated-histories", "-X", "patience", remoteRef],
                    in: repoURL
                )
            }

            if mergeResult.exitCode == 0 {
                totalPulled += behind
                do {
                    try await pushBranch(
                        remoteName: remoteName,
                        branch: branch,
                        in: repoURL,
                        token: effectiveToken,
                        remoteURL: remoteURL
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

            // Check for unmerged conflict paths.
            let unmergedPaths = await listUnmergedPaths(in: repoURL)
            if unmergedPaths.isEmpty {
                try? await healRepositoryIfNeeded(in: repoURL)
                throw GitProcessRunner.classifyError(
                    command: "git merge",
                    exitCode: mergeResult.exitCode,
                    stderr: mergeResult.stderr
                )
            }

            do {
                let resolved = try await resolveConflicts(
                    paths: unmergedPaths,
                    config: config,
                    repoURL: repoURL
                )
                allConflictRecords.append(contentsOf: resolved.records)
                changedSections.formUnion(resolved.changedSections)

                try await runner.runChecked(
                    ["-c", "commit.gpgsign=false", "commit", "--no-edit"],
                    in: repoURL
                )
            } catch {
                try? await healRepositoryIfNeeded(in: repoURL)
                throw error
            }
            totalPulled += behind

            do {
                try await pushBranch(
                    remoteName: remoteName,
                    branch: branch,
                    in: repoURL,
                    token: effectiveToken,
                    remoteURL: remoteURL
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
            "git sync finished pulled=\(totalPulled) pushed=\(totalPushed) conflicts=\(allConflictRecords.count) sections=\(changedSections.count)"
        )

        return GitSyncOutcome(
            status: status,
            timestamp: nowProvider(),
            changedSections: changedSections
        )
    }

    // MARK: - Conflict Resolution

    private func resolveConflicts(
        paths: [String],
        config: GitSyncConfig,
        repoURL: URL
    ) async throws -> (records: [GitSyncConflictRecord], changedSections: Set<GitSyncSection>) {
        var records: [GitSyncConflictRecord] = []
        var changedSections = Set<GitSyncSection>()
        let now = nowProvider()

        for relativePath in paths {
            let section = sectionForRelativePath(relativePath)
            if let section {
                changedSections.insert(section)
            }

            let oursData = await readIndexStage(stage: 2, path: relativePath, in: repoURL)
            let theirsData = await readIndexStage(stage: 3, path: relativePath, in: repoURL)

            // Special case: managed `.gitignore` always preserves user rules + current `syncMeetings` rule.
            if relativePath == ".gitignore" {
                let baseData = oursData ?? theirsData ?? Data()
                let targetURL = repoURL.appendingPathComponent(relativePath)
                try baseData.write(to: targetURL, options: .atomic)
                try updateManagedGitignore(in: repoURL, syncMeetings: config.syncMeetings)
                try await runner.runChecked(["add", "--", relativePath], in: repoURL)
                continue
            }

            // Delete/delete conflict: both sides deleted the file.
            if oursData == nil && theirsData == nil {
                try await runner.runChecked(["rm", "-f", "--ignore-unmatch", "--", relativePath], in: repoURL)
                continue
            }

            switch config.conflictStrategy {
            case .preferLocal:
                if let oursData {
                    try writeFileData(oursData, relativePath: relativePath, in: repoURL)
                    try await runner.runChecked(["add", "--", relativePath], in: repoURL)
                    if let section {
                        let meta = extractMarkdownMetadata(from: oursData, section: section, relativePath: relativePath, repoURL: repoURL)
                        records.append(GitSyncConflictRecord(
                            section: section,
                            originalRelativePath: relativePath,
                            conflictCopyRelativePath: "",
                            originalTitle: meta.title,
                            occurredAt: now,
                            resolvedNoteID: meta.id,
                            conflictCopyNoteID: nil
                        ))
                    }
                } else {
                    try await runner.runChecked(["rm", "-f", "--ignore-unmatch", "--", relativePath], in: repoURL)
                    if let section, let theirsData {
                        let meta = extractMarkdownMetadata(from: theirsData, section: section, relativePath: relativePath, repoURL: repoURL)
                        records.append(GitSyncConflictRecord(
                            section: section,
                            originalRelativePath: relativePath,
                            conflictCopyRelativePath: "",
                            originalTitle: meta.title,
                            occurredAt: now,
                            resolvedNoteID: nil,
                            conflictCopyNoteID: nil
                        ))
                    }
                }

            case .preferRemote:
                if let theirsData {
                    try writeFileData(theirsData, relativePath: relativePath, in: repoURL)
                    try await runner.runChecked(["add", "--", relativePath], in: repoURL)
                    if let section {
                        let meta = extractMarkdownMetadata(from: theirsData, section: section, relativePath: relativePath, repoURL: repoURL)
                        records.append(GitSyncConflictRecord(
                            section: section,
                            originalRelativePath: relativePath,
                            conflictCopyRelativePath: "",
                            originalTitle: meta.title,
                            occurredAt: now,
                            resolvedNoteID: meta.id,
                            conflictCopyNoteID: nil
                        ))
                    }
                } else {
                    try await runner.runChecked(["rm", "-f", "--ignore-unmatch", "--", relativePath], in: repoURL)
                    if let section, let oursData {
                        let meta = extractMarkdownMetadata(from: oursData, section: section, relativePath: relativePath, repoURL: repoURL)
                        records.append(GitSyncConflictRecord(
                            section: section,
                            originalRelativePath: relativePath,
                            conflictCopyRelativePath: "",
                            originalTitle: meta.title,
                            occurredAt: now,
                            resolvedNoteID: nil,
                            conflictCopyNoteID: nil
                        ))
                    }
                }

            case .keepBoth:
                // Modify/delete conflict: keep whichever side still has the file (zero data loss).
                if oursData == nil || theirsData == nil {
                    let survivingData = (oursData ?? theirsData)!
                    try writeFileData(survivingData, relativePath: relativePath, in: repoURL)
                    try await runner.runChecked(["add", "--", relativePath], in: repoURL)
                    if let section {
                        let meta = extractMarkdownMetadata(from: survivingData, section: section, relativePath: relativePath, repoURL: repoURL)
                        records.append(GitSyncConflictRecord(
                            section: section,
                            originalRelativePath: relativePath,
                            conflictCopyRelativePath: "",
                            originalTitle: meta.title,
                            occurredAt: now,
                            resolvedNoteID: meta.id,
                            conflictCopyNoteID: nil
                        ))
                    }
                    continue
                }

                // Both sides modified (or added) the same path.
                let ours = oursData!
                let theirs = theirsData!
                let record = try await resolveKeepBothConflict(
                    relativePath: relativePath,
                    section: section,
                    oursData: ours,
                    theirsData: theirs,
                    now: now,
                    repoURL: repoURL
                )
                if let record {
                    records.append(record)
                }
            }
        }

        return (records, changedSections)
    }

    private func resolveKeepBothConflict(
        relativePath: String,
        section: GitSyncSection?,
        oursData: Data,
        theirsData: Data,
        now: Date,
        repoURL: URL
    ) async throws -> GitSyncConflictRecord? {
        let originalURL = repoURL.appendingPathComponent(relativePath)
        let isMarkdown = originalURL.pathExtension.lowercased() == "md"

        if isMarkdown,
           let oursText = String(data: oursData, encoding: .utf8),
           let theirsText = String(data: theirsData, encoding: .utf8) {
            switch section {
            case .notes:
                let oursDoc = NoteMarkdownCodec.decode(oursText, fileURL: originalURL)
                let theirsDoc = NoteMarkdownCodec.decode(theirsText, fileURL: originalURL)

                // Keep the newer version at the original path; ties prefer local (ours).
                let keepOurs = oursDoc.updatedAt >= theirsDoc.updatedAt
                let keptData = keepOurs ? oursData : theirsData
                let keptDoc = keepOurs ? oursDoc : theirsDoc
                let otherDoc = keepOurs ? theirsDoc : oursDoc

                try writeFileData(keptData, relativePath: relativePath, in: repoURL)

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

                let copyRelPath = uniqueConflictRelativePath(for: relativePath, now: now, in: repoURL)
                let encodedCopy = NoteMarkdownCodec.encode(conflictDoc)
                try writeFileData(Data(encodedCopy.utf8), relativePath: copyRelPath, in: repoURL)
                try await runner.runChecked(["add", "--", relativePath, copyRelPath], in: repoURL)

                return GitSyncConflictRecord(
                    section: .notes,
                    originalRelativePath: relativePath,
                    conflictCopyRelativePath: copyRelPath,
                    originalTitle: originalTitle,
                    occurredAt: now,
                    resolvedNoteID: keptDoc.id,
                    conflictCopyNoteID: copyID
                )

            case .meetings:
                let oursDoc = MeetingMarkdownCodec.decode(oursText, fileURL: originalURL)
                let theirsDoc = MeetingMarkdownCodec.decode(theirsText, fileURL: originalURL)

                let oursTimestamp = Self.extractMeetingTimestamp(from: oursText) ?? oursDoc.date
                let theirsTimestamp = Self.extractMeetingTimestamp(from: theirsText) ?? theirsDoc.date

                let keepOurs = oursTimestamp >= theirsTimestamp
                let keptData = keepOurs ? oursData : theirsData
                let keptDoc = keepOurs ? oursDoc : theirsDoc
                let otherText = keepOurs ? theirsText : oursText

                try writeFileData(keptData, relativePath: relativePath, in: repoURL)

                let originalTitle = keptDoc.title
                let copyID = UUID()
                let conflictMarkdown = Self.makeMeetingConflictCopyMarkdown(
                    from: otherText,
                    newID: copyID,
                    conflictTitle: "\(originalTitle) (Conflict)"
                )

                let copyRelPath = uniqueConflictRelativePath(for: relativePath, now: now, in: repoURL)
                try writeFileData(Data(conflictMarkdown.utf8), relativePath: copyRelPath, in: repoURL)
                try await runner.runChecked(["add", "--", relativePath, copyRelPath], in: repoURL)

                return GitSyncConflictRecord(
                    section: .meetings,
                    originalRelativePath: relativePath,
                    conflictCopyRelativePath: copyRelPath,
                    originalTitle: originalTitle,
                    occurredAt: now,
                    resolvedNoteID: keptDoc.id,
                    conflictCopyNoteID: copyID
                )

            case nil:
                break
            }
        }

        // Generic / non-section or binary file fallback: keep ours at original path and save theirs as a conflict copy.
        try writeFileData(oursData, relativePath: relativePath, in: repoURL)
        let copyRelPath = uniqueConflictRelativePath(for: relativePath, now: now, in: repoURL)
        try writeFileData(theirsData, relativePath: copyRelPath, in: repoURL)
        try await runner.runChecked(["add", "--", relativePath, copyRelPath], in: repoURL)

        if let section {
            let title = originalURL.deletingPathExtension().lastPathComponent
            return GitSyncConflictRecord(
                section: section,
                originalRelativePath: relativePath,
                conflictCopyRelativePath: copyRelPath,
                originalTitle: title,
                occurredAt: now,
                resolvedNoteID: nil,
                conflictCopyNoteID: nil
            )
        }
        return nil
    }

    // MARK: - Self-Healing & Git Helpers

    private func healRepositoryIfNeeded(in repoURL: URL) async throws {
        let fm = FileManager.default
        let gitDir = await resolveGitDir(in: repoURL)

        let mergeHead = gitDir.appendingPathComponent("MERGE_HEAD")
        if fm.fileExists(atPath: mergeHead.path) {
            _ = try? await runner.run(["merge", "--abort"], in: repoURL)
            if fm.fileExists(atPath: mergeHead.path) {
                _ = try? await runner.run(["reset", "--merge"], in: repoURL)
            }
            if fm.fileExists(atPath: mergeHead.path) {
                // Clean up synthetic/corrupted state markers if git could not unwind them.
                try? fm.removeItem(at: mergeHead)
                try? fm.removeItem(at: gitDir.appendingPathComponent("MERGE_MSG"))
                try? fm.removeItem(at: gitDir.appendingPathComponent("MERGE_MODE"))
            }
        }

        let rebaseMerge = gitDir.appendingPathComponent("rebase-merge")
        let rebaseApply = gitDir.appendingPathComponent("rebase-apply")
        if fm.fileExists(atPath: rebaseMerge.path) || fm.fileExists(atPath: rebaseApply.path) {
            _ = try? await runner.run(["rebase", "--abort"], in: repoURL)
        }

        let cherryPickHead = gitDir.appendingPathComponent("CHERRY_PICK_HEAD")
        if fm.fileExists(atPath: cherryPickHead.path) {
            _ = try? await runner.run(["cherry-pick", "--abort"], in: repoURL)
        }
    }

    private func probeRemote(
        remoteURL: String,
        token: String?
    ) async throws -> (detectedBranch: String?, isEmptyRemote: Bool) {
        let effectiveToken = effectiveHTTPSToken(token, remoteURL: remoteURL)
        let result = try await runner.runChecked(
            ["ls-remote", "--symref", remoteURL, "HEAD", "refs/heads/*"],
            timeout: GitProcessRunner.networkTimeout,
            httpsToken: effectiveToken,
            remoteURL: remoteURL
        )

        var symrefBranch: String?
        var hasHeadSHA = false
        var branches: [String] = []

        for rawLine in result.stdout.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("ref: refs/heads/"), line.hasSuffix("\tHEAD") {
                let start = line.index(line.startIndex, offsetBy: "ref: refs/heads/".count)
                let end = line.index(line.endIndex, offsetBy: -"\tHEAD".count)
                if start < end {
                    symrefBranch = String(line[start..<end])
                }
            } else if line.hasSuffix("\tHEAD"), !line.hasPrefix("ref:") {
                hasHeadSHA = true
            } else if let tabIdx = line.firstIndex(of: "\t") {
                let ref = String(line[line.index(after: tabIdx)...])
                if ref.hasPrefix("refs/heads/") {
                    branches.append(String(ref.dropFirst("refs/heads/".count)))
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
        return (detectedBranch, isEmptyRemote)
    }

    private func configureRemote(name: String, url: String, in repoURL: URL) async throws {
        let existing = try await runner.run(["remote", "get-url", name], in: repoURL)
        if existing.exitCode == 0 {
            let currentURL = existing.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentURL != url {
                try await runner.runChecked(["remote", "set-url", name, url], in: repoURL)
            }
        } else {
            try await runner.runChecked(["remote", "add", name, url], in: repoURL)
        }
    }

    private func ensureGitIdentity(in repoURL: URL) async throws {
        let nameCheck = try await runner.run(["config", "user.name"], in: repoURL)
        if nameCheck.exitCode != 0 || nameCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await runner.runChecked(["config", "--local", "user.name", "Corvanib"], in: repoURL)
        }

        let emailCheck = try await runner.run(["config", "user.email"], in: repoURL)
        if emailCheck.exitCode != 0 || emailCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await runner.runChecked(["config", "--local", "user.email", "corvanib@local"], in: repoURL)
        }
    }

    private func commitLocalChangesIfNeeded(in repoURL: URL) async throws -> Bool {
        let status = try await runner.runChecked(["status", "--porcelain"], in: repoURL)
        guard !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        try await runner.runChecked(["add", "-A"], in: repoURL)

        let stagedCheck = try await runner.run(["diff", "--cached", "--quiet"], in: repoURL)
        guard stagedCheck.exitCode != 0 else {
            return false
        }

        let host = hostNameProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        let hostLabel = host.isEmpty ? "Mac" : host
        try await runner.runChecked(
            ["-c", "commit.gpgsign=false", "commit", "-m", "Corvanib sync (\(hostLabel))"],
            in: repoURL
        )
        return true
    }

    private func pushBranch(
        remoteName: String,
        branch: String,
        in repoURL: URL,
        token: String?,
        remoteURL: String
    ) async throws {
        let currentBranch = try? await runner.run(["symbolic-ref", "--short", "HEAD"], in: repoURL)
            .stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let refspec = (currentBranch == branch) ? branch : "HEAD:\(branch)"
        try await runner.runChecked(
            ["push", "-u", remoteName, refspec],
            in: repoURL,
            timeout: GitProcessRunner.networkTimeout,
            httpsToken: token,
            remoteURL: remoteURL
        )
    }

    private func revExists(_ rev: String, in repoURL: URL) async -> Bool {
        guard let result = try? await runner.run(["rev-parse", "--verify", "--quiet", rev], in: repoURL) else {
            return false
        }
        return result.exitCode == 0
    }

    private func resolveFetchedRemoteRef(remoteName: String, branch: String, in repoURL: URL) async -> String {
        let trackingRef = "refs/remotes/\(remoteName)/\(branch)"
        if await revExists(trackingRef, in: repoURL) {
            return "\(remoteName)/\(branch)"
        }
        return "FETCH_HEAD"
    }

    private func commitCount(ref: String, in repoURL: URL) async -> Int {
        guard let result = try? await runner.run(["rev-list", "--count", ref], in: repoURL),
              result.exitCode == 0,
              let count = Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 0
        }
        return count
    }

    private func aheadBehindCounts(
        localRef: String,
        remoteRef: String,
        in repoURL: URL
    ) async throws -> (ahead: Int, behind: Int) {
        let result = try await runner.runChecked(
            ["rev-list", "--left-right", "--count", "\(localRef)...\(remoteRef)"],
            in: repoURL
        )
        let parts = result.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, let ahead = Int(parts[0]), let behind = Int(parts[1]) else {
            throw GitSyncError.commandFailed(
                command: "git rev-list",
                exitCode: result.exitCode,
                stderr: "Unexpected rev-list output: \(result.stdout)"
            )
        }
        return (ahead, behind)
    }

    private func diffNameOnly(
        from base: String,
        to target: String,
        threeDot: Bool,
        in repoURL: URL
    ) async -> [String] {
        let args = threeDot
            ? ["diff", "--name-only", "-z", "\(base)...\(target)"]
            : ["diff", "--name-only", "-z", base, target]
        if let result = try? await runner.run(args, in: repoURL), result.exitCode == 0 {
            return parseNullSeparatedPaths(result.stdoutData)
        }
        if threeDot,
           let fallback = try? await runner.run(["diff", "--name-only", "-z", base, target], in: repoURL),
           fallback.exitCode == 0 {
            return parseNullSeparatedPaths(fallback.stdoutData)
        }
        return []
    }

    private func listTreeFiles(ref: String, in repoURL: URL) async -> [String] {
        guard let result = try? await runner.run(["ls-tree", "-r", "--name-only", "-z", ref], in: repoURL),
              result.exitCode == 0 else {
            return []
        }
        return parseNullSeparatedPaths(result.stdoutData)
    }

    private func listUnmergedPaths(in repoURL: URL) async -> [String] {
        guard let result = try? await runner.run(["diff", "--name-only", "--diff-filter=U", "-z"], in: repoURL),
              result.exitCode == 0 else {
            return []
        }
        return parseNullSeparatedPaths(result.stdoutData)
    }

    private func readIndexStage(stage: Int, path: String, in repoURL: URL) async -> Data? {
        guard let result = try? await runner.run(["show", ":\(stage):\(path)"], in: repoURL),
              result.exitCode == 0 else {
            return nil
        }
        return result.stdoutData
    }

    private func resolveGitDir(in repoURL: URL) async -> URL {
        if let result = try? await runner.run(["rev-parse", "--git-dir"], in: repoURL),
           result.exitCode == 0 {
            let raw = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                if raw.hasPrefix("/") {
                    return URL(fileURLWithPath: raw, isDirectory: true)
                }
                return repoURL.appendingPathComponent(raw, isDirectory: true)
            }
        }
        return repoURL.appendingPathComponent(".git", isDirectory: true)
    }

    // MARK: - Filesystem & Managed `.gitignore`

    private func isGitRepository(_ repoURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: repoURL.appendingPathComponent(".git").path)
    }

    private func isDirectoryMissingOrEmpty(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        guard let contents = try? fm.contentsOfDirectory(atPath: url.path) else { return false }
        return contents.isEmpty
    }

    private func updateManagedGitignore(in repoURL: URL, syncMeetings: Bool) throws {
        let gitignoreURL = repoURL.appendingPathComponent(".gitignore")
        var managedLines: [String] = [
            Self.managedGitignoreBegin,
            ".DS_Store",
            "*.tmp",
            "*.swp",
        ]
        if !syncMeetings {
            managedLines.append("meetings/")
        }
        managedLines.append(Self.managedGitignoreEnd)
        let managedBlock = managedLines.joined(separator: "\n")

        let existing = (try? String(contentsOf: gitignoreURL, encoding: .utf8)) ?? ""
        let updated: String
        if let beginRange = existing.range(of: Self.managedGitignoreBegin),
           let endRange = existing.range(of: Self.managedGitignoreEnd, range: beginRange.upperBound..<existing.endIndex) {
            var next = existing
            next.replaceSubrange(beginRange.lowerBound..<endRange.upperBound, with: managedBlock)
            updated = next.hasSuffix("\n") ? next : next + "\n"
        } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated = managedBlock + "\n"
        } else {
            let trimmedTail = existing.hasSuffix("\n") ? existing : existing + "\n"
            updated = trimmedTail + "\n" + managedBlock + "\n"
        }

        if updated != existing {
            try Data(updated.utf8).write(to: gitignoreURL, options: .atomic)
        }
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

    private func writeFileData(_ data: Data, relativePath: String, in repoURL: URL) throws {
        let targetURL = repoURL.appendingPathComponent(relativePath)
        let parentDir = targetURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        try data.write(to: targetURL, options: .atomic)
    }

    private func uniqueConflictRelativePath(for originalRelativePath: String, now: Date, in repoURL: URL) -> String {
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
        let initial = compose(suffix: nil)
        if !fm.fileExists(atPath: repoURL.appendingPathComponent(initial).path) {
            return initial
        }

        var idx = 2
        while true {
            let candidate = compose(suffix: idx)
            if !fm.fileExists(atPath: repoURL.appendingPathComponent(candidate).path) {
                return candidate
            }
            idx += 1
        }
    }

    // MARK: - Parsing & Formatting Helpers

    private func effectiveHTTPSToken(_ token: String?, remoteURL: String) -> String? {
        guard let token else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, GitProcessRunner.isHTTPURL(remoteURL) else { return nil }
        return trimmed
    }

    private func isRemoteBranchMissingError(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("couldn't find remote ref")
            || lower.contains("could not find remote ref")
            || (lower.contains("remote branch") && lower.contains("not found"))
    }

    private func parseNullSeparatedPaths(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        return data.split(separator: 0).compactMap { slice in
            guard !slice.isEmpty else { return nil }
            return String(data: Data(slice), encoding: .utf8)
        }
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

    private func extractMarkdownMetadata(
        from data: Data,
        section: GitSyncSection,
        relativePath: String,
        repoURL: URL
    ) -> (title: String, id: UUID?) {
        let url = repoURL.appendingPathComponent(relativePath)
        guard url.pathExtension.lowercased() == "md",
              let text = String(data: data, encoding: .utf8) else {
            return (url.deletingPathExtension().lastPathComponent, nil)
        }
        switch section {
        case .notes:
            let doc = NoteMarkdownCodec.decode(text, fileURL: url)
            return (doc.displayTitle, doc.id)
        case .meetings:
            let doc = MeetingMarkdownCodec.decode(text, fileURL: url)
            return (doc.title, doc.id)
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

    private static func extractMeetingTimestamp(from markdown: String) -> Date? {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        guard let closing = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return nil
        }

        var updated: Date?
        var created: Date?
        var date: Date?

        for line in lines[1..<closing] {
            if line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let rawVal = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let val = stripYAMLQuotes(rawVal)
            switch key {
            case "updated", "updated_at":
                updated = parseISO8601(val)
            case "created", "created_at":
                created = parseISO8601(val)
            case "date":
                date = parseISO8601(val)
            default:
                break
            }
        }
        return updated ?? created ?? date
    }

    private static func makeMeetingConflictCopyMarkdown(
        from markdown: String,
        newID: UUID,
        conflictTitle: String
    ) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let closing = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            var replacedID = false
            for i in 1..<closing {
                if !lines[i].hasPrefix(" ") && !lines[i].hasPrefix("\t"),
                   let colon = lines[i].firstIndex(of: ":") {
                    let key = lines[i][..<colon].trimmingCharacters(in: .whitespaces)
                    if key == "id" {
                        lines[i] = "id: \"\(newID.uuidString)\""
                        replacedID = true
                        break
                    }
                }
            }
            if !replacedID {
                lines.insert("id: \"\(newID.uuidString)\"", at: 1)
            }
            let withNewID = lines.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
            return MeetingMarkdownCodec.renameTitle(in: withNewID, newTitle: conflictTitle)
        }

        // Foreign meeting file without frontmatter: prepend minimal YAML frontmatter with fresh ID and title.
        let escapedTitle = conflictTitle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let header = [
            "---",
            "id: \"\(newID.uuidString)\"",
            "title: \"\(escapedTitle)\"",
            "---",
            "",
        ].joined(separator: "\n")
        let body = normalized.hasSuffix("\n") ? normalized : normalized + "\n"
        return header + "\n" + body
    }

    private static func stripYAMLQuotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: string) { return date }

        let dayOnly = DateFormatter()
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.timeZone = TimeZone(secondsFromGMT: 0)
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: string)
    }
}
#endif
