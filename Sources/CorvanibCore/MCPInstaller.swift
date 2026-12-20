#if os(macOS)
import Foundation

/// Supported MCP client configuration destination relative to the user's home directory.
public struct MCPClientTarget: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let relativeConfigPath: String
    public let relativeHostDirectories: [String]
    public let relativeHostFiles: [String]

    public init(
        id: String,
        name: String,
        relativeConfigPath: String,
        relativeHostDirectories: [String],
        relativeHostFiles: [String] = []
    ) {
        self.id = id
        self.name = name
        self.relativeConfigPath = relativeConfigPath
        self.relativeHostDirectories = relativeHostDirectories
        self.relativeHostFiles = relativeHostFiles
    }

    public static let antigravity = MCPClientTarget(
        id: "antigravity",
        name: "Antigravity",
        relativeConfigPath: ".gemini/config/mcp_config.json",
        relativeHostDirectories: [".gemini/config", ".gemini/antigravity"]
    )
    public static let claudeDesktop = MCPClientTarget(
        id: "claude-desktop",
        name: "Claude Desktop",
        relativeConfigPath: "Library/Application Support/Claude/claude_desktop_config.json",
        relativeHostDirectories: ["Library/Application Support/Claude"]
    )
    public static let claudeCode = MCPClientTarget(
        id: "claude-code",
        name: "Claude Code",
        relativeConfigPath: ".claude.json",
        relativeHostDirectories: [".claude"],
        relativeHostFiles: [".claude.json"]
    )
    public static let cursor = MCPClientTarget(
        id: "cursor",
        name: "Cursor",
        relativeConfigPath: ".cursor/mcp.json",
        relativeHostDirectories: [".cursor"]
    )

    public static let all: [MCPClientTarget] = [.antigravity, .claudeDesktop, .claudeCode, .cursor]

    public var displayPath: String { "~/\(relativeConfigPath)" }

    public func configFileURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        Self.appendRelativePath(relativeConfigPath, to: home, lastComponentIsDirectory: false)
    }

    public func isHostInstalled(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let fm = FileManager.default
        for relativeDir in relativeHostDirectories {
            let dirURL = Self.appendRelativePath(relativeDir, to: home, lastComponentIsDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
        }
        for relativeFile in relativeHostFiles {
            let fileURL = Self.appendRelativePath(relativeFile, to: home, lastComponentIsDirectory: false)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                return true
            }
        }
        return false
    }

    private static func appendRelativePath(
        _ path: String,
        to base: URL,
        lastComponentIsDirectory: Bool
    ) -> URL {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return base }
        var url = base
        for (index, component) in components.enumerated() {
            let isLast = index == components.count - 1
            url = url.appendingPathComponent(component, isDirectory: isLast ? lastComponentIsDirectory : true)
        }
        return url
    }
}

public enum MCPInstallStatus: Equatable, Sendable {
    case notInstalled
    case installedUpToDate
    case installedOutdated
}

public enum MCPInstallerError: Error, LocalizedError, Equatable, Sendable {
    case unreadableConfig(path: String)
    case malformedJSON(path: String)
    case invalidRootObject(path: String)
    case invalidMCPServersObject(path: String)
    case serializationFailed

    public var errorDescription: String? {
        switch self {
        case .unreadableConfig(let path):
            return "Could not read existing MCP configuration at \(path)."
        case .malformedJSON(let path):
            return "Existing MCP configuration at \(path) contains invalid JSON and was not modified."
        case .invalidRootObject(let path):
            return "Existing MCP configuration at \(path) must be a JSON object and was not modified."
        case .invalidMCPServersObject(let path):
            return "Existing \"mcpServers\" value in \(path) must be a JSON object and was not modified."
        case .serializationFailed:
            return "Could not encode MCP configuration as JSON."
        }
    }
}

/// Safely installs, inspects, and uninstalls Corvanib's MCP server entry in supported AI client configs.
public struct MCPInstaller: Sendable {
    public static let defaultServerName = "corvanib"

    public let homeDirectory: URL
    public let serverName: String
    public let serverCommand: String
    public let serverArgs: [String]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        serverName: String = defaultServerName,
        serverCommand: String,
        serverArgs: [String] = []
    ) {
        self.homeDirectory = homeDirectory
        self.serverName = serverName
        self.serverCommand = serverCommand
        self.serverArgs = serverArgs
    }

    public func status(for target: MCPClientTarget) -> MCPInstallStatus {
        let fileURL = target.configFileURL(home: homeDirectory)
        guard let root = try? readValidatedConfig(at: fileURL),
              let servers = root["mcpServers"] as? [String: Any],
              let entry = servers[serverName] else {
            return .notInstalled
        }
        return isDesiredEntry(entry) ? .installedUpToDate : .installedOutdated
    }

    @discardableResult
    public func install(to target: MCPClientTarget) throws -> URL {
        let fileURL = target.configFileURL(home: homeDirectory)
        let existingPermissions = existingPosixPermissions(at: fileURL)

        var root = try readValidatedConfig(at: fileURL) ?? [:]
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers[serverName] = desiredServerEntry
        root["mcpServers"] = servers

        let encoded = try encodeJSONObject(root)
        let parentDir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try writeAtomically(encoded, to: fileURL, restoringPermissions: existingPermissions)
        return fileURL
    }

    public func uninstall(from target: MCPClientTarget) throws {
        let fileURL = target.configFileURL(home: homeDirectory)
        let existingPermissions = existingPosixPermissions(at: fileURL)

        guard var root = try readValidatedConfig(at: fileURL),
              var servers = root["mcpServers"] as? [String: Any],
              servers[serverName] != nil else {
            return
        }

        servers.removeValue(forKey: serverName)
        root["mcpServers"] = servers

        let encoded = try encodeJSONObject(root)
        try writeAtomically(encoded, to: fileURL, restoringPermissions: existingPermissions)
    }

    public func detectedTargets(from targets: [MCPClientTarget] = MCPClientTarget.all) -> [MCPClientTarget] {
        targets.filter { $0.isHostInstalled(home: homeDirectory) }
    }

    public func configSnippetJSON() -> String {
        let snippet: [String: Any] = [
            "mcpServers": [
                serverName: desiredServerEntry
            ]
        ]
        guard let data = try? encodeJSONObject(snippet),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private var desiredServerEntry: [String: Any] {
        if serverArgs.isEmpty {
            return ["command": serverCommand]
        }
        return [
            "command": serverCommand,
            "args": serverArgs,
        ]
    }

    private func isDesiredEntry(_ value: Any) -> Bool {
        guard let entry = value as? [String: Any],
              let command = entry["command"] as? String,
              command == serverCommand else {
            return false
        }
        if serverArgs.isEmpty {
            if entry.count == 1 {
                return true
            }
            if entry.count == 2, let args = entry["args"] as? [Any], args.isEmpty {
                return true
            }
            return false
        }
        guard entry.count == 2,
              let args = entry["args"] as? [String] else {
            return false
        }
        return args == serverArgs
    }

    /// Returns `nil` when the config file does not exist; throws without touching the file on any invalid state.
    private func readValidatedConfig(at fileURL: URL) throws -> [String: Any]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return nil
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw MCPInstallerError.unreadableConfig(path: fileURL.path)
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MCPInstallerError.malformedJSON(path: fileURL.path)
        }

        guard let root = parsed as? [String: Any] else {
            throw MCPInstallerError.invalidRootObject(path: fileURL.path)
        }

        if let serversValue = root["mcpServers"], !(serversValue is [String: Any]) {
            throw MCPInstallerError.invalidMCPServersObject(path: fileURL.path)
        }

        return root
    }

    private func encodeJSONObject(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            throw MCPInstallerError.serializationFailed
        }
        var output = data
        output.append(0x0A) // trailing newline
        return output
    }

    private func existingPosixPermissions(at fileURL: URL) -> NSNumber? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            return nil
        }
        return attrs[.posixPermissions] as? NSNumber
    }

    private func writeAtomically(_ data: Data, to fileURL: URL, restoringPermissions permissions: NSNumber?) throws {
        try data.write(to: fileURL, options: .atomic)
        if let permissions {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: fileURL.path)
        }
    }
}
#endif
