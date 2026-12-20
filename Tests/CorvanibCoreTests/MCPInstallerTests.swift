#if os(macOS)
import XCTest
@testable import CorvanibCore

final class MCPInstallerTests: XCTestCase {
    private var home: URL!
    private let command = "/Applications/Corvanib.app/Contents/Helpers/corvanib-mcp"
    private let args = ["--channel", "dev"]

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-mcp-installer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    func testBuiltInTargetPathsAndDisplayPaths() {
        XCTAssertEqual(
            MCPClientTarget.all.map(\.id),
            ["antigravity", "claude-desktop", "claude-code", "cursor"]
        )
        XCTAssertEqual(
            MCPClientTarget.antigravity.configFileURL(home: home).path,
            home.appendingPathComponent(".gemini/config/mcp_config.json").path
        )
        XCTAssertEqual(
            MCPClientTarget.claudeDesktop.configFileURL(home: home).path,
            home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json").path
        )
        XCTAssertEqual(
            MCPClientTarget.claudeCode.configFileURL(home: home).path,
            home.appendingPathComponent(".claude.json").path
        )
        XCTAssertEqual(
            MCPClientTarget.cursor.configFileURL(home: home).path,
            home.appendingPathComponent(".cursor/mcp.json").path
        )

        XCTAssertEqual(MCPClientTarget.antigravity.displayPath, "~/.gemini/config/mcp_config.json")
        XCTAssertEqual(
            MCPClientTarget.claudeDesktop.displayPath,
            "~/Library/Application Support/Claude/claude_desktop_config.json"
        )
        XCTAssertEqual(MCPClientTarget.claudeCode.displayPath, "~/.claude.json")
        XCTAssertEqual(MCPClientTarget.cursor.displayPath, "~/.cursor/mcp.json")
    }

    func testInstallUpdateUninstallLifecycleAndIdempotency() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        let target = MCPClientTarget.antigravity

        XCTAssertEqual(installer.status(for: target), .notInstalled)

        // Uninstall before install is a no-op and does not create the file.
        try installer.uninstall(from: target)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.configFileURL(home: home).path))

        // First install creates missing parent directories and writes entry.
        let installedURL = try installer.install(to: target)
        XCTAssertEqual(installedURL.path, target.configFileURL(home: home).path)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        let installed = try readJSON(at: installedURL)
        let servers = try XCTUnwrap(installed["mcpServers"] as? [String: Any])
        let entry = try XCTUnwrap(servers[MCPInstaller.defaultServerName] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, command)
        XCTAssertEqual(entry["args"] as? [String], args)

        // Re-install is idempotent.
        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        // Changing command or args marks existing install outdated.
        let upgradedInstaller = MCPInstaller(
            homeDirectory: home,
            serverCommand: "/New/Path/corvanib-mcp",
            serverArgs: ["--channel", "release"]
        )
        XCTAssertEqual(upgradedInstaller.status(for: target), .installedOutdated)

        // Installing updates the entry to match the new configuration.
        try upgradedInstaller.install(to: target)
        XCTAssertEqual(upgradedInstaller.status(for: target), .installedUpToDate)
        XCTAssertEqual(installer.status(for: target), .installedOutdated)

        // Uninstall removes the entry cleanly and leaves valid JSON.
        try upgradedInstaller.uninstall(from: target)
        XCTAssertEqual(upgradedInstaller.status(for: target), .notInstalled)
        let afterUninstall = try readJSON(at: installedURL)
        let remainingServers = try XCTUnwrap(afterUninstall["mcpServers"] as? [String: Any])
        XCTAssertTrue(remainingServers.isEmpty)

        // Second uninstall is an idempotent no-op.
        let beforeSecondUninstall = try Data(contentsOf: installedURL)
        try upgradedInstaller.uninstall(from: target)
        XCTAssertEqual(try Data(contentsOf: installedURL), beforeSecondUninstall)
    }

    func testInstallWithoutArgsOmitsOrAcceptsEmptyArgs() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command)
        let target = MCPClientTarget.cursor
        let fileURL = try installer.install(to: target)

        let root = try readJSON(at: fileURL)
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let entry = try XCTUnwrap(servers["corvanib"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, command)
        XCTAssertNil(entry["args"])
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        // An existing entry with explicit empty args array is also considered up-to-date.
        let withEmptyArgs: [String: Any] = [
            "mcpServers": [
                "corvanib": [
                    "command": command,
                    "args": [] as [String],
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: withEmptyArgs).write(to: fileURL)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        // Non-array args is outdated.
        let withBadArgs: [String: Any] = [
            "mcpServers": [
                "corvanib": [
                    "command": command,
                    "args": "--dev",
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: withBadArgs).write(to: fileURL)
        XCTAssertEqual(installer.status(for: target), .installedOutdated)
    }

    func testPreservesUnrelatedServersAndTopLevelKeysAndPermissions() throws {
        let target = MCPClientTarget.claudeCode
        let fileURL = target.configFileURL(home: home)
        let initialJSON = """
        {
          "autoUpdates": true,
          "numStartups": 42,
          "projects": {
            "/tmp/demo": {
              "hasTrustDialogAccepted": true,
              "allowedTools": ["Bash", "Read"]
            }
          },
          "theme": "dark",
          "nullableSetting": null,
          "mcpServers": {
            "other-server": {
              "command": "npx",
              "args": ["-y", "@example/mcp-server"],
              "env": {
                "API_KEY": "keep-me"
              }
            }
          }
        }
        """
        try Data(initialJSON.utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        XCTAssertEqual(installer.status(for: target), .notInstalled)

        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        let afterInstall = try readJSON(at: fileURL)
        XCTAssertEqual(afterInstall["autoUpdates"] as? Bool, true)
        XCTAssertEqual(afterInstall["numStartups"] as? Int, 42)
        XCTAssertEqual(afterInstall["theme"] as? String, "dark")
        XCTAssertTrue(afterInstall["nullableSetting"] is NSNull)
        let projects = try XCTUnwrap(afterInstall["projects"] as? [String: Any])
        let demoProject = try XCTUnwrap(projects["/tmp/demo"] as? [String: Any])
        XCTAssertEqual(demoProject["allowedTools"] as? [String], ["Bash", "Read"])

        let servers = try XCTUnwrap(afterInstall["mcpServers"] as? [String: Any])
        let other = try XCTUnwrap(servers["other-server"] as? [String: Any])
        XCTAssertEqual(other["command"] as? String, "npx")
        XCTAssertEqual(other["args"] as? [String], ["-y", "@example/mcp-server"])
        XCTAssertEqual((other["env"] as? [String: String])?["API_KEY"], "keep-me")

        let corvanib = try XCTUnwrap(servers["corvanib"] as? [String: Any])
        XCTAssertEqual(corvanib["command"] as? String, command)
        XCTAssertEqual(corvanib["args"] as? [String], args)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Uninstall removes only Corvanib and leaves everything else intact.
        try installer.uninstall(from: target)
        let afterUninstall = try readJSON(at: fileURL)
        XCTAssertEqual(afterUninstall["theme"] as? String, "dark")
        let remainingServers = try XCTUnwrap(afterUninstall["mcpServers"] as? [String: Any])
        XCTAssertNil(remainingServers["corvanib"])
        XCTAssertNotNil(remainingServers["other-server"])
    }

    func testEmptyObjectConfigIsHandledCleanly() throws {
        let target = MCPClientTarget.claudeDesktop
        let fileURL = target.configFileURL(home: home)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: fileURL)

        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        XCTAssertEqual(installer.status(for: target), .notInstalled)

        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        let root = try readJSON(at: fileURL)
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["corvanib"])
    }

    func testRefusesMalformedAndInvalidConfigsWithoutOverwriting() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        let target = MCPClientTarget.cursor
        let fileURL = target.configFileURL(home: home)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let cases: [(String, MCPInstallerError)] = [
            ("{not valid json", .malformedJSON(path: fileURL.path)),
            ("", .malformedJSON(path: fileURL.path)),
            ("[\"array\", \"root\"]", .invalidRootObject(path: fileURL.path)),
            ("\"string root\"", .invalidRootObject(path: fileURL.path)),
            ("null", .invalidRootObject(path: fileURL.path)),
            ("{\"mcpServers\": [\"not\", \"a\", \"dict\"]}", .invalidMCPServersObject(path: fileURL.path)),
            ("{\"mcpServers\": \"nope\"}", .invalidMCPServersObject(path: fileURL.path)),
            ("{\"mcpServers\": null}", .invalidMCPServersObject(path: fileURL.path)),
        ]

        for (raw, expectedError) in cases {
            let originalBytes = Data(raw.utf8)
            try originalBytes.write(to: fileURL)

            XCTAssertEqual(installer.status(for: target), .notInstalled)

            XCTAssertThrowsError(try installer.install(to: target)) { error in
                XCTAssertEqual(error as? MCPInstallerError, expectedError)
            }
            XCTAssertEqual(
                try Data(contentsOf: fileURL),
                originalBytes,
                "install() must not overwrite invalid file content: \(raw)"
            )

            XCTAssertThrowsError(try installer.uninstall(from: target)) { error in
                XCTAssertEqual(error as? MCPInstallerError, expectedError)
            }
            XCTAssertEqual(
                try Data(contentsOf: fileURL),
                originalBytes,
                "uninstall() must not overwrite invalid file content: \(raw)"
            )
        }
    }

    func testExistingEntryWithExtraKeyOrNonDictValueIsOutdated() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        let target = MCPClientTarget.antigravity
        let fileURL = target.configFileURL(home: home)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let extraKeyConfig: [String: Any] = [
            "mcpServers": [
                "corvanib": [
                    "command": command,
                    "args": args,
                    "env": ["DEBUG": "1"],
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: extraKeyConfig).write(to: fileURL)
        XCTAssertEqual(installer.status(for: target), .installedOutdated)

        let nonDictEntry: [String: Any] = [
            "mcpServers": [
                "corvanib": "corrupted"
            ]
        ]
        try JSONSerialization.data(withJSONObject: nonDictEntry).write(to: fileURL)
        XCTAssertEqual(installer.status(for: target), .installedOutdated)

        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)
    }

    func testHostDetectionLogic() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        XCTAssertEqual(installer.detectedTargets(), [])

        // A stray file named `.cursor` does not count as an installed directory host.
        try Data("not a dir".utf8).write(to: home.appendingPathComponent(".cursor"))
        // Bare `~/.gemini` without `config` or `antigravity` does not detect Antigravity.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        XCTAssertEqual(installer.detectedTargets(), [])

        // Antigravity detects via `~/.gemini/antigravity` alone.
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".gemini/antigravity"),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(installer.detectedTargets(), [.antigravity])

        // Antigravity also detects via `~/.gemini/config` alone.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini/antigravity"))
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".gemini/config"),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(installer.detectedTargets(), [.antigravity])

        // Claude Code detects via `~/.claude.json` file even without `~/.claude/` directory.
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(installer.detectedTargets(), [.antigravity, .claudeCode])

        // Claude Code also detects via `~/.claude/` directory alone.
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude.json"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        XCTAssertEqual(installer.detectedTargets(), [.antigravity, .claudeCode])

        // Claude Desktop and Cursor directories detect in canonical order.
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Application Support/Claude"),
            withIntermediateDirectories: true
        )
        try FileManager.default.removeItem(at: home.appendingPathComponent(".cursor"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        XCTAssertEqual(installer.detectedTargets(), MCPClientTarget.all)
    }

    func testConfigSnippetJSONValidityAndFormatting() throws {
        let installer = MCPInstaller(homeDirectory: home, serverCommand: command, serverArgs: args)
        let snippet = installer.configSnippetJSON()

        XCTAssertTrue(snippet.contains("\n"), "Snippet should be pretty-printed")
        XCTAssertFalse(snippet.contains("\\/"), "Snippet should not escape forward slashes")

        let data = try XCTUnwrap(snippet.data(using: .utf8))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let entry = try XCTUnwrap(servers["corvanib"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, command)
        XCTAssertEqual(entry["args"] as? [String], args)
    }

    private func readJSON(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
#endif
