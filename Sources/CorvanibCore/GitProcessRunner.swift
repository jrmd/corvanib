import Foundation
import Security

/// Stores an optional HTTPS personal access token for Git Sync securely in the macOS Keychain.
public struct GitKeychainTokenStore: Sendable {
    public static let defaultServiceName = "com.bonusobjective.corvanib.gitsync"
    public static let defaultAccountName = "https-pat"

    public static let shared = GitKeychainTokenStore()

    public let service: String
    public let account: String

    public init(
        service: String? = nil,
        account: String = GitKeychainTokenStore.defaultAccountName,
        isDev: Bool = AppStorage.isDevBundle
    ) {
        if let service {
            self.service = service
        } else {
            self.service = isDev ? "\(Self.defaultServiceName).dev" : Self.defaultServiceName
        }
        self.account = account
    }

    /// Saves (or replaces) the HTTPS personal access token in the user's Keychain.
    /// Passing an empty/whitespace-only string deletes any stored token.
    public func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteToken()
        guard !trimmed.isEmpty else { return }

        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw GitSyncError.authenticationFailed("Could not store token in Keychain (status \(status)).")
        }
    }

    /// Loads the stored HTTPS personal access token from Keychain, or `nil` if unset.
    public func loadToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    /// Removes the stored HTTPS personal access token from Keychain if present.
    public func deleteToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Returns `true` if a token entry exists in Keychain for this service and account.
    public func hasToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}

#if os(macOS)
/// Captured output of a completed `git` subprocess invocation.
public struct GitCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let stdoutData: Data

    public init(exitCode: Int32, stdout: String, stderr: String, stdoutData: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutData = stdoutData
    }
}

/// Non-interactive, timeout-protected asynchronous runner for `git` subprocesses.
///
/// Guarantees:
/// - Never blocks Swift concurrency cooperative threads.
/// - Never prompts interactively (`GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never`, SSH `BatchMode=yes`).
/// - Never passes tokens via CLI arguments or writes tokens into `.git/config`; uses an ephemeral `0700`
///   `GIT_ASKPASS` helper script deleted immediately in `defer`.
public struct GitProcessRunner: Sendable {
    public static let defaultTimeout: TimeInterval = 30
    public static let networkTimeout: TimeInterval = 60

    public static let candidateGitPaths: [String] = [
        "/usr/bin/git",
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
    ]

    private static let runnerQueue = DispatchQueue(
        label: "com.corvanib.git-process-runner",
        qos: .utility,
        attributes: .concurrent
    )

    private let explicitGitURL: URL?

    public init(gitExecutableURL: URL? = nil) {
        self.explicitGitURL = gitExecutableURL
    }

    /// Locates an executable `git` binary in standard macOS locations.
    public static func findGitExecutable(fileManager: FileManager = .default) -> URL? {
        for path in candidateGitPaths {
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// Returns `true` if a runnable `git` binary is available.
    public var isGitAvailable: Bool {
        resolveGitExecutable() != nil
    }

    /// Returns `true` if the URL uses HTTP(S) transport where PAT askpass applies.
    public static func isHTTPURL(_ remoteURL: String) -> Bool {
        let lower = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    /// Executes `git <arguments>` and returns its exit code and captured output without throwing on non-zero exit.
    /// Throws `GitSyncError.gitNotAvailable` if `git` cannot be found, or `GitSyncError.timeout` on timeout.
    public func run(
        _ arguments: [String],
        in workingDirectory: URL? = nil,
        timeout: TimeInterval = GitProcessRunner.defaultTimeout,
        httpsToken: String? = nil,
        remoteURL: String? = nil,
        extraEnvironment: [String: String] = [:]
    ) async throws -> GitCommandResult {
        guard let gitURL = resolveGitExecutable() else {
            throw GitSyncError.gitNotAvailable
        }

        let trimmedToken = httpsToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldAttachAskPass: Bool = {
            guard let token = trimmedToken, !token.isEmpty else { return false }
            if let remoteURL {
                return Self.isHTTPURL(remoteURL)
            }
            return true
        }()

        var askPassScriptURL: URL?
        if shouldAttachAskPass {
            askPassScriptURL = try createAskPassScript()
        }
        defer {
            if let url = askPassScriptURL {
                try? FileManager.default.removeItem(at: url)
            }
        }

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in extraEnvironment {
            environment[key] = value
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        environment["GCM_INTERACTIVE"] = "never"

        let existingSSHCommand = environment["GIT_SSH_COMMAND"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingSSHCommand.isEmpty {
            environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=10"
        }

        var effectiveArguments = arguments
        if let scriptURL = askPassScriptURL, let token = trimmedToken {
            environment["GIT_ASKPASS"] = scriptURL.path
            environment["GIT_USERNAME"] = "x-access-token"
            environment["CORVANIB_GIT_ASKPASS_TOKEN"] = token
            // Bypass interactive/stale credential helpers only when an explicit PAT is supplied.
            effectiveArguments = ["-c", "credential.helper="] + arguments
        }

        let commandLabel = Self.displayCommand(arguments)
        let effectiveTimeout = max(1, timeout)

        return try await withCheckedThrowingContinuation { continuation in
            Self.runnerQueue.async {
                let process = Process()
                process.executableURL = gitURL
                process.arguments = effectiveArguments
                process.environment = environment
                if let workingDirectory {
                    process.currentDirectoryURL = workingDirectory
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = FileHandle.nullDevice

                let state = ProcessCompletionState(continuation: continuation)
                let group = DispatchGroup()

                group.enter() // process termination
                group.enter() // stdout EOF
                group.enter() // stderr EOF

                process.terminationHandler = { _ in
                    group.leave()
                }

                do {
                    try process.run()
                } catch {
                    // Clean up group balance and resume immediately without registering notify.
                    group.leave()
                    group.leave()
                    group.leave()
                    state.resume(throwing: GitSyncError.commandFailed(
                        command: commandLabel,
                        exitCode: -1,
                        stderr: error.localizedDescription
                    ))
                    return
                }

                // Drain both pipes concurrently so outputs larger than the 64 KB pipe buffer never deadlock.
                Self.runnerQueue.async {
                    defer { group.leave() }
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    state.setStdout(data)
                }
                Self.runnerQueue.async {
                    defer { group.leave() }
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    state.setStderr(data)
                }

                let timeoutWorkItem = DispatchWorkItem {
                    guard state.markTimedOutIfRunning() else { return }
                    if process.isRunning {
                        process.terminate()
                        // Escalate to SIGKILL if child ignores SIGTERM so pipes always close.
                        Self.runnerQueue.asyncAfter(deadline: .now() + 1.0) {
                            if process.isRunning {
                                kill(process.processIdentifier, SIGKILL)
                            }
                        }
                    }
                }
                Self.runnerQueue.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutWorkItem)

                group.notify(queue: Self.runnerQueue) {
                    timeoutWorkItem.cancel()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()

                    if state.didTimeOut {
                        state.resume(throwing: GitSyncError.timeout(
                            "'\(commandLabel)' exceeded \(Int(effectiveTimeout))s."
                        ))
                        return
                    }

                    let outData = state.stdoutData
                    let errData = state.stderrData
                    let outString = String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
                    let errString = String(data: errData, encoding: .utf8) ?? String(decoding: errData, as: UTF8.self)

                    state.resume(returning: GitCommandResult(
                        exitCode: process.terminationStatus,
                        stdout: outString,
                        stderr: errString,
                        stdoutData: outData
                    ))
                }
            }
        }
    }

    /// Executes `git <arguments>` and throws a classified `GitSyncError` if the exit code is non-zero.
    @discardableResult
    public func runChecked(
        _ arguments: [String],
        in workingDirectory: URL? = nil,
        timeout: TimeInterval = GitProcessRunner.defaultTimeout,
        httpsToken: String? = nil,
        remoteURL: String? = nil,
        extraEnvironment: [String: String] = [:]
    ) async throws -> GitCommandResult {
        let result = try await run(
            arguments,
            in: workingDirectory,
            timeout: timeout,
            httpsToken: httpsToken,
            remoteURL: remoteURL,
            extraEnvironment: extraEnvironment
        )
        guard result.exitCode == 0 else {
            throw Self.classifyError(
                command: Self.displayCommand(arguments),
                exitCode: result.exitCode,
                stderr: result.stderr
            )
        }
        return result
    }

    /// Classifies raw `git` stderr output into a typed `GitSyncError`.
    public static func classifyError(command: String, exitCode: Int32, stderr: String) -> GitSyncError {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if lower.contains("not a git repository") {
            return .notAGitRepository
        }

        // Check authentication failures before generic "unable to access" network checks,
        // because HTTP 401/403 messages include "unable to access ... returned error: 403".
        let authIndicators = [
            "authentication failed",
            "could not read username",
            "could not read password",
            "terminal prompts disabled",
            "permission denied (publickey",
            "permission denied,",
            "host key verification failed",
            "invalid username or token",
            "invalid username or password",
            "http basic: access denied",
            "access denied",
            "returned error: 401",
            "returned error: 403",
            "the requested url returned error: 401",
            "the requested url returned error: 403",
            "fatal: could not read from remote repository",
        ]
        if authIndicators.contains(where: { lower.contains($0) }) {
            return .authenticationFailed(trimmed)
        }

        let rejectionIndicators = [
            "[rejected]",
            "non-fast-forward",
            "fetch first",
            "failed to push some refs",
            "cannot lock ref",
            "rejected because the remote contains work",
        ]
        if rejectionIndicators.contains(where: { lower.contains($0) }) {
            return .remoteRejected(trimmed)
        }

        let networkIndicators = [
            "could not resolve host",
            "could not resolve hostname",
            "temporary failure in name resolution",
            "network is unreachable",
            "no route to host",
            "connection timed out",
            "operation timed out",
            "connection refused",
            "connection reset",
            "failed to connect to",
            "unable to access",
            "could not connect to server",
        ]
        if networkIndicators.contains(where: { lower.contains($0) }) {
            return .networkUnavailable(trimmed)
        }

        return .commandFailed(command: command, exitCode: exitCode, stderr: trimmed)
    }

    private func resolveGitExecutable() -> URL? {
        if let explicitGitURL {
            return FileManager.default.isExecutableFile(atPath: explicitGitURL.path) ? explicitGitURL : nil
        }
        return Self.findGitExecutable()
    }

    private func createAskPassScript() throws -> URL {
        let filename = "corvanib-git-askpass-\(UUID().uuidString).sh"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        // Token is passed via process environment (`CORVANIB_GIT_ASKPASS_TOKEN`), never written to disk
        // and never interpolated into shell syntax.
        let script = """
        #!/bin/sh
        case "$1" in
          *[Uu]sername*) printf '%s\\n' "${GIT_USERNAME:-x-access-token}" ;;
          *) printf '%s\\n' "$CORVANIB_GIT_ASKPASS_TOKEN" ;;
        esac
        """
        let created = FileManager.default.createFile(
            atPath: url.path,
            contents: Data(script.utf8),
            attributes: [.posixPermissions: 0o700]
        )
        guard created else {
            throw GitSyncError.authenticationFailed("Could not create temporary Git askpass helper.")
        }
        return url
    }

    private static func displayCommand(_ arguments: [String]) -> String {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "-c" && idx + 1 < arguments.count {
                idx += 2
                continue
            }
            if !arg.hasPrefix("-") {
                return "git \(arg)"
            }
            idx += 1
        }
        return "git"
    }
}

/// Thread-safe accumulator and single-resume guard for a running `Process`.
private final class ProcessCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<GitCommandResult, Error>?
    private var _stdoutData = Data()
    private var _stderrData = Data()
    private var _timedOut = false
    private var _completed = false

    init(continuation: CheckedContinuation<GitCommandResult, Error>) {
        self.continuation = continuation
    }

    var stdoutData: Data {
        lock.withLock { _stdoutData }
    }

    var stderrData: Data {
        lock.withLock { _stderrData }
    }

    var didTimeOut: Bool {
        lock.withLock { _timedOut }
    }

    func setStdout(_ data: Data) {
        lock.withLock { _stdoutData = data }
    }

    func setStderr(_ data: Data) {
        lock.withLock { _stderrData = data }
    }

    func markTimedOutIfRunning() -> Bool {
        lock.withLock {
            guard !_completed else { return false }
            _timedOut = true
            return true
        }
    }

    func resume(returning value: GitCommandResult) {
        let cont: CheckedContinuation<GitCommandResult, Error>? = lock.withLock {
            guard !_completed else { return nil }
            _completed = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont: CheckedContinuation<GitCommandResult, Error>? = lock.withLock {
            guard !_completed else { return nil }
            _completed = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(throwing: error)
    }
}
#endif
