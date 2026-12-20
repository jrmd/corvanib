import CorvanibCore
import Darwin
import Foundation

private struct CLIOptions {
    enum Channel: String {
        case auto
        case dev
        case release
    }

    var channel: Channel = .auto
    var dataDir: URL?
    var meetingsDir: URL?
    var notesDir: URL?
    var screenshotsDir: URL?
    var ignorePrivacyConfig = false
    var showVersion = false
    var showHelp = false
}

private func writeStderr(_ message: String) {
    let line = message.hasSuffix("\n") ? message : message + "\n"
    if let data = line.data(using: .utf8) {
        try? FileHandle.standardError.write(contentsOf: data)
    }
}

private func printHelp() {
    let text = """
    corvanib-mcp \(MCPServer.serverVersion) — Local stdio MCP server for Corvanib

    USAGE:
      corvanib-mcp [options]

    OPTIONS:
      --channel auto|dev|release   Select Corvanib data channel (default: auto)
      --data-dir <path>            Override data directory holding context-index.sqlite, mcp-config.json, dictation-log.jsonl
      --meetings-dir <path>        Override Conspiracy Meetings Markdown directory
      --notes-dir <path>           Override Quill Notes Markdown directory
      --screenshots-dir <path>     Override Talon saved screenshots directory
      --ignore-privacy-config      Ignore mcp-config.json gates (for local debugging/testing)
      --version                    Print version and exit
      --help                       Show this help and exit
    """
    print(text)
    fflush(stdout)
}

private func parseOptions(arguments: [String]) throws -> CLIOptions {
    var options = CLIOptions()
    var index = 1

    func nextValue(for flag: String) throws -> String {
        guard index + 1 < arguments.count else {
            throw NSError(domain: "corvanib-mcp", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing value for \(flag)"])
        }
        index += 1
        return arguments[index]
    }

    while index < arguments.count {
        let arg = arguments[index]
        switch arg {
        case "--channel":
            let raw = try nextValue(for: arg).lowercased()
            guard let channel = CLIOptions.Channel(rawValue: raw) else {
                throw NSError(
                    domain: "corvanib-mcp",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid --channel '\(raw)'. Expected auto, dev, or release."]
                )
            }
            options.channel = channel
        case "--data-dir":
            options.dataDir = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true)
        case "--meetings-dir":
            options.meetingsDir = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true)
        case "--notes-dir":
            options.notesDir = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true)
        case "--screenshots-dir":
            options.screenshotsDir = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true)
        case "--ignore-privacy-config":
            options.ignorePrivacyConfig = true
        case "--version", "-v":
            options.showVersion = true
        case "--help", "-h":
            options.showHelp = true
        default:
            throw NSError(domain: "corvanib-mcp", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unknown argument: \(arg)"])
        }
        index += 1
    }

    return options
}

private func newestModificationDate(for urls: [URL], fileManager: FileManager = .default) -> Date? {
    var newest: Date?
    for url in urls {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date else { continue }
        if let current = newest {
            if modified > current { newest = modified }
        } else {
            newest = modified
        }
    }
    return newest
}

private func resolveIsDev(channel: CLIOptions.Channel, storage: AppStorage) -> Bool {
    switch channel {
    case .dev:
        return true
    case .release:
        return false
    case .auto:
        let devEnabled = MCPPrivacyConfig.load(from: storage.mcpConfigURL(isDev: true)).enabled
        let releaseEnabled = MCPPrivacyConfig.load(from: storage.mcpConfigURL(isDev: false)).enabled
        if devEnabled != releaseEnabled {
            return devEnabled
        }

        let devNewest = newestModificationDate(for: [
            storage.contextIndexURL(isDev: true),
            storage.dictationLogURL(isDev: true)
        ])
        let releaseNewest = newestModificationDate(for: [
            storage.contextIndexURL(isDev: false),
            storage.dictationLogURL(isDev: false)
        ])

        switch (devNewest, releaseNewest) {
        case (.some(let devDate), .some(let releaseDate)):
            return devDate > releaseDate
        case (.some, .none):
            return true
        case (.none, .some), (.none, .none):
            return false
        }
    }
}

private func customDirectory(from defaults: UserDefaults?, key: String) -> URL? {
    guard let raw = defaults?.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else {
        return nil
    }
    return URL(fileURLWithPath: raw, isDirectory: true)
}

/// Writes one UTF-8 JSON line to stdout and flushes immediately.
/// Returns `false` if stdout was closed (broken pipe).
private func writeStdoutLine(_ line: String) -> Bool {
    var bytes = Array(line.utf8)
    bytes.append(0x0A)
    let written = bytes.withUnsafeBytes { rawBuffer -> Int in
        guard let base = rawBuffer.baseAddress else { return 0 }
        return fwrite(base, 1, rawBuffer.count, stdout)
    }
    fflush(stdout)
    return written == bytes.count
}

/// Streams newline-delimited UTF-8 lines from stdin without a fixed line length limit.
private func runStdioLoop(server: MCPServer) {
    var buffer = Data()
    buffer.reserveCapacity(16 * 1024)

    func processLine(_ lineData: Data) -> Bool {
        var trimmed = lineData
        if trimmed.last == 0x0D {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return true }
        guard let line = String(data: trimmed, encoding: .utf8) else {
            let err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Invalid UTF-8 input\"}}"
            return writeStdoutLine(err)
        }
        if let response = server.handleLine(line) {
            return writeStdoutLine(response)
        }
        return true
    }

    var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let bytesRead = readBuffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return 0 }
            return Darwin.read(STDIN_FILENO, base, rawBuffer.count)
        }
        if bytesRead < 0 {
            if errno == EINTR { continue }
            writeStderr("corvanib-mcp error: failed reading stdin (errno=\(errno))")
            break
        }
        if bytesRead == 0 {
            if !buffer.isEmpty {
                _ = processLine(buffer)
                buffer.removeAll(keepingCapacity: false)
            }
            break
        }
        buffer.append(contentsOf: readBuffer[0..<bytesRead])

        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newlineIndex]
            let shouldContinue = processLine(Data(lineData))
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if !shouldContinue {
                return
            }
        }
    }
}

private func main() {
    signal(SIGPIPE, SIG_IGN)

    let options: CLIOptions
    do {
        options = try parseOptions(arguments: CommandLine.arguments)
    } catch {
        writeStderr("corvanib-mcp error: \(error.localizedDescription)")
        exit(2)
    }

    if options.showHelp {
        printHelp()
        exit(0)
    }
    if options.showVersion {
        print(MCPServer.serverVersion)
        fflush(stdout)
        exit(0)
    }

    let storage = AppStorage.shared
    let isDev = resolveIsDev(channel: options.channel, storage: storage)
    let suiteName = isDev ? "com.bonusobjective.murmur.dev" : "com.bonusobjective.murmur"
    let suiteDefaults = UserDefaults(suiteName: suiteName)

    let dataDir = options.dataDir ?? storage.dictionaryDirectory(isDev: isDev)
    let indexURL = options.dataDir?.appendingPathComponent("context-index.sqlite") ?? storage.contextIndexURL(isDev: isDev)
    let configURL = options.dataDir?.appendingPathComponent("mcp-config.json") ?? storage.mcpConfigURL(isDev: isDev)
    let dictationLogURL = options.dataDir?.appendingPathComponent("dictation-log.jsonl") ?? storage.dictationLogURL(isDev: isDev)

    let meetingsDir = options.meetingsDir
        ?? customDirectory(from: suiteDefaults, key: MeetingStore.folderDefaultsKey)
        ?? storage.defaultMeetingsDirectory(isDev: isDev)
    let notesDir = options.notesDir
        ?? customDirectory(from: suiteDefaults, key: NoteStore.folderDefaultsKey)
        ?? storage.defaultNotesDirectory(isDev: isDev)
    let screenshotsDir = options.screenshotsDir
        ?? customDirectory(from: suiteDefaults, key: "screenshotSaveDirectoryPath")
        ?? storage.defaultScreenshotsDirectory(isDev: isDev)

    // Defer opening context-index.sqlite until the first authorized tools/call so running
    // corvanib-mcp while MCP is disabled creates zero files on disk.
    let initialConfig = MCPPrivacyConfig.load(from: configURL)
    if !options.ignorePrivacyConfig && !initialConfig.enabled {
        writeStderr("corvanib-mcp: channel=\(isDev ? "dev" : "release") dataDir=\(dataDir.path) (privacy gate currently disabled; lazy DB open deferred)")
    } else {
        writeStderr("corvanib-mcp: channel=\(isDev ? "dev" : "release") dataDir=\(dataDir.path)")
    }

    let meetingStore = MeetingStore(defaultDirectory: meetingsDir)
    let noteStore = NoteStore(defaultDirectory: notesDir)
    let server = MCPServer(
        storeProvider: {
            try ContextIndexStore(databaseURL: indexURL)
        },
        syncerProvider: { openedStore in
            ContextIndexSyncer(
                store: openedStore,
                dictationLogURL: dictationLogURL,
                meetingsDirectory: meetingsDir,
                notesDirectory: notesDir,
                screenshotsDirectory: screenshotsDir
            )
        },
        privacyConfigURL: configURL,
        ignorePrivacyConfig: options.ignorePrivacyConfig,
        meetingStore: meetingStore,
        noteStore: noteStore,
        meetingsDirectory: meetingsDir,
        notesDirectory: notesDir
    )

    runStdioLoop(server: server)
}

main()
