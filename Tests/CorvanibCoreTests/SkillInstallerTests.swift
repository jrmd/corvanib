import XCTest
@testable import CorvanibCore

final class SkillInstallerTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-skill-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    func testBuiltInTargetPaths() {
        XCTAssertEqual(SkillTarget.all.map(\.id), ["claude-code", "codex", "antigravity", "agents"])
        XCTAssertEqual(
            SkillTarget.claudeCode.skillFileURL(home: home).path,
            home.appendingPathComponent(".claude/skills/corvanib-dictionary/SKILL.md").path
        )
        XCTAssertEqual(
            SkillTarget.codex.skillFileURL(home: home).path,
            home.appendingPathComponent(".codex/skills/corvanib-dictionary/SKILL.md").path
        )
        XCTAssertEqual(
            SkillTarget.antigravity.skillFileURL(home: home).path,
            home.appendingPathComponent(".gemini/antigravity/skills/corvanib-dictionary/SKILL.md").path
        )
        XCTAssertEqual(
            SkillTarget.agents.skillFileURL(home: home).path,
            home.appendingPathComponent(".agents/skills/corvanib-dictionary/SKILL.md").path
        )
        XCTAssertEqual(SkillTarget.claudeCode.displayPath, "~/.claude/skills")
        XCTAssertEqual(SkillTarget.antigravity.displayPath, "~/.gemini/antigravity/skills")
    }

    func testInstallStatusLifecycleAndReinstall() throws {
        let installer = SkillInstaller(homeDirectory: home)
        let target = SkillTarget.claudeCode

        XCTAssertEqual(installer.status(for: target), .notInstalled)

        let installedURL = try installer.install(to: target)
        XCTAssertEqual(installedURL.path, target.skillFileURL(home: home).path)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)
        XCTAssertEqual(try String(contentsOf: installedURL, encoding: .utf8), CorvanibDictionarySkill.markdown)

        // Modifying the installed file marks it outdated.
        try Data("# outdated\n".utf8).write(to: installedURL, options: .atomic)
        XCTAssertEqual(installer.status(for: target), .installedOutdated)

        // Reinstalling updates it cleanly back to up-to-date.
        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)
        XCTAssertEqual(try String(contentsOf: installedURL, encoding: .utf8), CorvanibDictionarySkill.markdown)
    }

    func testInstallCreatesNestedDirectoriesForAntigravity() throws {
        let installer = SkillInstaller(homeDirectory: home)
        let installedURL = try installer.install(to: .antigravity)

        XCTAssertTrue(FileManager.default.fileExists(atPath: installedURL.path))
        XCTAssertEqual(installer.status(for: .antigravity), .installedUpToDate)
    }

    func testInstallToCustomDirectory() throws {
        let installer = SkillInstaller(homeDirectory: home, skillContent: "custom skill body\n")
        let customRoot = home.appendingPathComponent("my-agent/skills", isDirectory: true)

        XCTAssertEqual(installer.status(inCustomDirectory: customRoot), .notInstalled)

        let url = try installer.install(toCustomDirectory: customRoot)
        XCTAssertEqual(url.path, customRoot.appendingPathComponent("corvanib-dictionary/SKILL.md").path)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "custom skill body\n")
        XCTAssertEqual(installer.status(inCustomDirectory: customRoot), .installedUpToDate)
    }

    func testUninstallRemovesSkillAndEmptyFolderAndIsIdempotent() throws {
        let installer = SkillInstaller(homeDirectory: home)
        let target = SkillTarget.codex

        // Uninstalling before installation is a no-op.
        try installer.uninstall(from: target)
        XCTAssertEqual(installer.status(for: target), .notInstalled)

        try installer.install(to: target)
        XCTAssertEqual(installer.status(for: target), .installedUpToDate)

        try installer.uninstall(from: target)
        XCTAssertEqual(installer.status(for: target), .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.skillDirectoryURL(home: home).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.skillsRoot(home: home).path))
    }

    func testUninstallPreservesExtraFilesInSkillDirectory() throws {
        let installer = SkillInstaller(homeDirectory: home)
        let target = SkillTarget.agents
        try installer.install(to: target)

        let extraFile = target.skillDirectoryURL(home: home).appendingPathComponent("notes.md")
        try Data("user notes".utf8).write(to: extraFile)

        try installer.uninstall(from: target)
        XCTAssertEqual(installer.status(for: target), .notInstalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraFile.path))
    }

    func testDetectedTargetsChecksHostDirectories() throws {
        let installer = SkillInstaller(homeDirectory: home)
        XCTAssertEqual(installer.detectedTargets(), [])

        // A regular file named `.claude` does not count as an installed host directory.
        try Data("not a dir".utf8).write(to: home.appendingPathComponent(".claude"))
        // Only `~/.gemini` without `antigravity` should not match Antigravity.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        XCTAssertEqual(installer.detectedTargets(), [])

        // Real host directories are detected in canonical order.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity"), withIntermediateDirectories: true)
        XCTAssertEqual(installer.detectedTargets(), [.codex, .antigravity])
    }

    func testLoadMarkdownFromResourceURLWithFallback() throws {
        XCTAssertEqual(CorvanibDictionarySkill.loadMarkdown(fromResourceURL: nil), CorvanibDictionarySkill.markdown)

        let missing = home.appendingPathComponent("does-not-exist.md")
        XCTAssertEqual(CorvanibDictionarySkill.loadMarkdown(fromResourceURL: missing), CorvanibDictionarySkill.markdown)

        let blank = home.appendingPathComponent("blank.md")
        try Data("   \n\t\n".utf8).write(to: blank)
        XCTAssertEqual(CorvanibDictionarySkill.loadMarkdown(fromResourceURL: blank), CorvanibDictionarySkill.markdown)

        let overrideFile = home.appendingPathComponent("SKILL.md")
        let overrideText = "---\nname: corvanib-dictionary\ndescription: override\n---\nBody\n"
        try Data(overrideText.utf8).write(to: overrideFile)
        XCTAssertEqual(CorvanibDictionarySkill.loadMarkdown(fromResourceURL: overrideFile), overrideText)

        let installer = SkillInstaller(homeDirectory: home, resourceURL: overrideFile)
        let installed = try installer.install(to: .agents)
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), overrideText)
    }

    func testEmbeddedMarkdownMatchesRepoSkillFileAndHasValidFrontmatter() throws {
        let embedded = CorvanibDictionarySkill.markdown
        assertValidSkillFrontmatter(embedded)

        // Resolve repo root from Tests/CorvanibCoreTests/SkillInstallerTests.swift.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let repoSkillURL = repoRoot.appendingPathComponent("skills/corvanib-dictionary/SKILL.md")
        guard FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Package.swift").path) else {
            return
        }

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: repoSkillURL.path),
            "Expected skills/corvanib-dictionary/SKILL.md at repo root"
        )
        let onDisk = try String(contentsOf: repoSkillURL, encoding: .utf8)
        XCTAssertEqual(
            embedded,
            onDisk,
            "CorvanibDictionarySkill.markdown must stay in sync with skills/corvanib-dictionary/SKILL.md"
        )
    }

    private func assertValidSkillFrontmatter(_ markdown: String, file: StaticString = #filePath, line: UInt = #line) {
        let lines = markdown.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "---", "SKILL.md must start with YAML frontmatter delimiter", file: file, line: line)
        guard let closingIndex = lines.dropFirst().firstIndex(of: "---") else {
            XCTFail("SKILL.md is missing closing YAML frontmatter delimiter", file: file, line: line)
            return
        }
        let frontmatterLines = Array(lines[1..<closingIndex])
        XCTAssertTrue(
            frontmatterLines.contains("name: corvanib-dictionary"),
            "YAML frontmatter must declare name: corvanib-dictionary",
            file: file,
            line: line
        )
        let descriptionLine = frontmatterLines.first { $0.hasPrefix("description:") }
        let descriptionValue = descriptionLine?
            .dropFirst("description:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertFalse(descriptionValue.isEmpty, "YAML frontmatter must include a non-empty description", file: file, line: line)
    }
}
