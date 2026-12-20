import Foundation

/// How frequently Corvanib automatically runs two-way Git Sync.
public enum GitSyncFrequency: String, CaseIterable, Codable, Identifiable, Sendable {
    case manual
    case onChange
    case every5Minutes
    case every15Minutes
    case every30Minutes
    case hourly

    public var id: String { rawValue }

    /// Polling interval in seconds for periodic sync modes, or `nil` for `.manual` and `.onChange`.
    public var intervalSeconds: TimeInterval? {
        switch self {
        case .manual, .onChange:
            return nil
        case .every5Minutes:
            return 5 * 60
        case .every15Minutes:
            return 15 * 60
        case .every30Minutes:
            return 30 * 60
        case .hourly:
            return 60 * 60
        }
    }

    public var displayName: String {
        switch self {
        case .manual:
            return "Manual only"
        case .onChange:
            return "On changes (debounced)"
        case .every5Minutes:
            return "Every 5 minutes"
        case .every15Minutes:
            return "Every 15 minutes"
        case .every30Minutes:
            return "Every 30 minutes"
        case .hourly:
            return "Every hour"
        }
    }
}

/// Strategy used when both local and remote commits modified the same file in overlapping ways.
public enum GitConflictStrategy: String, CaseIterable, Codable, Identifiable, Sendable {
    case keepBoth
    case preferLocal
    case preferRemote

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .keepBoth:
            return "Keep both (conflict copy)"
        case .preferLocal:
            return "Prefer local version"
        case .preferRemote:
            return "Prefer remote version"
        }
    }
}

/// Content sections managed inside a Corvanib Git Sync repository.
public enum GitSyncSection: String, CaseIterable, Codable, Hashable, Sendable {
    case notes
    case meetings
}

/// Persistent configuration for Corvanib's local-first two-way Git Sync engine.
public struct GitSyncConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var repositoryPath: String
    public var remoteURL: String
    public var remoteName: String
    public var branch: String
    public var frequency: GitSyncFrequency
    public var syncNotes: Bool
    public var syncMeetings: Bool
    public var conflictStrategy: GitConflictStrategy
    public var useKeychainToken: Bool

    public init(
        isEnabled: Bool = false,
        repositoryPath: String = AppStorage.shared.defaultSyncDirectory().path,
        remoteURL: String = "",
        remoteName: String = "origin",
        branch: String = "main",
        frequency: GitSyncFrequency = .every15Minutes,
        syncNotes: Bool = true,
        syncMeetings: Bool = false,
        conflictStrategy: GitConflictStrategy = .keepBoth,
        useKeychainToken: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.repositoryPath = repositoryPath
        self.remoteURL = remoteURL
        self.remoteName = remoteName
        self.branch = branch
        self.frequency = frequency
        self.syncNotes = syncNotes
        self.syncMeetings = syncMeetings
        self.conflictStrategy = conflictStrategy
        self.useKeychainToken = useKeychainToken
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case repositoryPath
        case remoteURL
        case remoteName
        case branch
        case frequency
        case syncNotes
        case syncMeetings
        case conflictStrategy
        case useKeychainToken
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        self.repositoryPath = try container.decodeIfPresent(String.self, forKey: .repositoryPath)
            ?? AppStorage.shared.defaultSyncDirectory().path
        self.remoteURL = try container.decodeIfPresent(String.self, forKey: .remoteURL) ?? ""
        self.remoteName = try container.decodeIfPresent(String.self, forKey: .remoteName) ?? "origin"
        self.branch = try container.decodeIfPresent(String.self, forKey: .branch) ?? "main"
        self.frequency = try container.decodeIfPresent(GitSyncFrequency.self, forKey: .frequency) ?? .every15Minutes
        self.syncNotes = try container.decodeIfPresent(Bool.self, forKey: .syncNotes) ?? true
        self.syncMeetings = try container.decodeIfPresent(Bool.self, forKey: .syncMeetings) ?? false
        self.conflictStrategy = try container.decodeIfPresent(GitConflictStrategy.self, forKey: .conflictStrategy) ?? .keepBoth
        self.useKeychainToken = try container.decodeIfPresent(Bool.self, forKey: .useKeychainToken) ?? false
    }

    /// Root URL of the local Git Sync repository.
    public var repositoryURL: URL {
        let expanded = (repositoryPath as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    /// Subfolder storing synced Quill Markdown notes (`<repo>/notes`).
    public var notesDirectoryURL: URL {
        repositoryURL.appendingPathComponent("notes", isDirectory: true)
    }

    /// Subfolder storing synced Conspiracy/Murder Mode meeting Markdown files (`<repo>/meetings`).
    public var meetingsDirectoryURL: URL {
        repositoryURL.appendingPathComponent("meetings", isDirectory: true)
    }

    internal var trimmedRemoteURL: String {
        remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    internal var effectiveRemoteName: String {
        let trimmed = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "origin" : trimmed
    }

    internal var effectiveBranch: String {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "main" : trimmed
    }
}

/// Record of an automatically resolved merge conflict during Git Sync.
public struct GitSyncConflictRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let section: GitSyncSection
    public let originalRelativePath: String
    public let conflictCopyRelativePath: String
    public let originalTitle: String
    public let occurredAt: Date
    public let resolvedNoteID: UUID?
    public let conflictCopyNoteID: UUID?

    public init(
        id: UUID = UUID(),
        section: GitSyncSection,
        originalRelativePath: String,
        conflictCopyRelativePath: String,
        originalTitle: String,
        occurredAt: Date = Date(),
        resolvedNoteID: UUID? = nil,
        conflictCopyNoteID: UUID? = nil
    ) {
        self.id = id
        self.section = section
        self.originalRelativePath = originalRelativePath
        self.conflictCopyRelativePath = conflictCopyRelativePath
        self.originalTitle = originalTitle
        self.occurredAt = occurredAt
        self.resolvedNoteID = resolvedNoteID
        self.conflictCopyNoteID = conflictCopyNoteID
    }
}

/// Outcome of a completed `GitSyncEngine.sync(...)` run.
public struct GitSyncOutcome: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case upToDate
        case synced(pulledCommits: Int, pushedCommits: Int)
        case resolvedConflicts([GitSyncConflictRecord])
    }

    public let status: Status
    public let timestamp: Date
    public let changedSections: Set<GitSyncSection>

    public init(
        status: Status,
        timestamp: Date = Date(),
        changedSections: Set<GitSyncSection> = []
    ) {
        self.status = status
        self.timestamp = timestamp
        self.changedSections = changedSections
    }
}

/// Result of probing a remote repository URL with `git ls-remote`.
public struct GitConnectionTestResult: Equatable, Sendable {
    public let isReachable: Bool
    public let detectedBranch: String?
    public let isEmptyRemote: Bool
    public let message: String

    public init(
        isReachable: Bool,
        detectedBranch: String? = nil,
        isEmptyRemote: Bool = false,
        message: String
    ) {
        self.isReachable = isReachable
        self.detectedBranch = detectedBranch
        self.isEmptyRemote = isEmptyRemote
        self.message = message
    }
}

/// Typed, user-facing errors produced by Git process execution and sync operations.
public enum GitSyncError: LocalizedError, Equatable, Sendable {
    case gitNotAvailable
    case invalidConfiguration(String)
    case notAGitRepository
    case authenticationFailed(String)
    case networkUnavailable(String)
    case remoteRejected(String)
    case timeout(String)
    case commandFailed(command: String, exitCode: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .gitNotAvailable:
            return "Git is not installed or could not be found on this Mac."
        case .invalidConfiguration(let reason):
            return "Invalid Git Sync configuration: \(reason)"
        case .notAGitRepository:
            return "The selected sync folder is not initialized as a Git repository."
        case .authenticationFailed(let details):
            return details.isEmpty
                ? "Git authentication failed. Check your SSH key or personal access token."
                : "Git authentication failed: \(details)"
        case .networkUnavailable(let details):
            return details.isEmpty
                ? "Unable to reach the Git remote. Check your network connection."
                : "Unable to reach the Git remote: \(details)"
        case .remoteRejected(let details):
            return details.isEmpty
                ? "The remote repository rejected the push."
                : "The remote repository rejected the push: \(details)"
        case .timeout(let details):
            return details.isEmpty
                ? "The Git operation timed out."
                : "Git operation timed out: \(details)"
        case .commandFailed(let command, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Git command '\(command)' failed with exit code \(exitCode)."
            }
            return "Git command '\(command)' failed (\(exitCode)): \(trimmed)"
        }
    }
}
