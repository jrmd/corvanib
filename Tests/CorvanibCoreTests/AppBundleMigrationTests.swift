import XCTest
@testable import CorvanibCore

final class AppBundleMigrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("corvanib-bundle-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeBundle(named name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("marker".utf8).write(to: url.appendingPathComponent("Info.plist"))
        return url
    }

    func testFreshInstallAlreadyNamedCorvanibDoesNothing() throws {
        let bundle = try makeBundle(named: "Corvanib.app")
        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: bundle, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    func testCustomUserBundleNameIsLeftAlone() throws {
        let bundle = try makeBundle(named: "MyDictation.app")
        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: bundle, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
    }

    func testLegacyMurmurBundleIsRenamedAndRelaunched() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        var relaunchTarget: URL?
        var relaunchSource: URL?
        let migration = AppBundleMigration { destination, previous in
            relaunchTarget = destination
            relaunchSource = previous
        }

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])
        let expectedSource = URL(fileURLWithPath: legacy.standardizedFileURL.path, isDirectory: true)
        let expected = URL(fileURLWithPath: root.appendingPathComponent("Corvanib.app").standardizedFileURL.path, isDirectory: true)

        XCTAssertEqual(outcome, .migratedAndRelaunched(from: expectedSource, to: expected))
        XCTAssertEqual(relaunchTarget, expected)
        XCTAssertEqual(relaunchSource, expectedSource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.appendingPathComponent("Info.plist").path))
    }

    func testCaseInsensitiveLegacyBundleNameIsMigrated() throws {
        let legacy = try makeBundle(named: "murmur.app")
        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])
        let expectedSource = URL(fileURLWithPath: legacy.standardizedFileURL.path, isDirectory: true)
        let expected = URL(fileURLWithPath: root.appendingPathComponent("Corvanib.app").standardizedFileURL.path, isDirectory: true)

        XCTAssertEqual(outcome, .migratedAndRelaunched(from: expectedSource, to: expected))
        XCTAssertTrue(relaunched)
    }

    func testDevBuildSkipsMigration() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: true, arguments: [])

        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testSkipArgumentPreventsRelaunchLoop() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(
            bundleURL: legacy,
            isDev: false,
            arguments: ["Corvanib", AppBundleMigration.skipRenameArgument]
        )

        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testTranslocatedBundleIsSkipped() {
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/1234/d/Murmur.app")
        var moved = false
        let migration = AppBundleMigration(
            mover: { _, _ in moved = true },
            relauncher: { _, _ in }
        )

        let outcome = migration.migrateIfNeeded(bundleURL: translocated, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .skipped(.translocated))
        XCTAssertFalse(moved)
    }

    func testReadOnlyVolumeIsSkipped() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        var moved = false
        let migration = AppBundleMigration(
            isVolumeReadOnly: { _ in true },
            mover: { _, _ in moved = true },
            relauncher: { _, _ in }
        )

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .skipped(.readOnlyVolume))
        XCTAssertFalse(moved)
    }

    func testSymbolicLinkIsSkipped() throws {
        let target = try makeBundle(named: "Actual.app")
        let link = root.appendingPathComponent("Murmur.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: link, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .skipped(.symbolicLink))
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
    }

    func testExistingCorvanibBundleIsNotOverwritten() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        let existing = try makeBundle(named: "Corvanib.app")
        try Data("keep".utf8).write(to: existing.appendingPathComponent("Info.plist"))

        var relaunched = false
        let migration = AppBundleMigration { _, _ in relaunched = true }

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])
        let expectedExisting = URL(fileURLWithPath: existing.standardizedFileURL.path, isDirectory: true)

        XCTAssertEqual(outcome, .skipped(.destinationExists(expectedExisting)))
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(
            try String(contentsOf: existing.appendingPathComponent("Info.plist"), encoding: .utf8),
            "keep"
        )
    }

    func testMoveFailureReportsFailureWithoutRelaunching() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        enum MoveFailure: LocalizedError {
            case denied
            var errorDescription: String? { "permission denied" }
        }
        var relaunched = false
        let migration = AppBundleMigration(
            mover: { _, _ in throw MoveFailure.denied },
            relauncher: { _, _ in relaunched = true }
        )

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .failed("permission denied"))
        XCTAssertFalse(relaunched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testRelaunchFailureRollsBackRename() throws {
        let legacy = try makeBundle(named: "Murmur.app")
        let expectedDestination = root.appendingPathComponent("Corvanib.app")
        enum LaunchFailure: LocalizedError {
            case launchFailed
            var errorDescription: String? { "open exited with status 1" }
        }
        let migration = AppBundleMigration { destination, _ in
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
            throw LaunchFailure.launchFailed
        }

        let outcome = migration.migrateIfNeeded(bundleURL: legacy, isDev: false, arguments: [])

        XCTAssertEqual(outcome, .failed("renamed bundle but could not relaunch: open exited with status 1"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("Info.plist").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedDestination.path))
    }

    func testRelaunchArgumentsAndPostMigrationParsing() {
        let previous = URL(fileURLWithPath: "/Applications/My Apps/Murmur.app")
        let destination = URL(fileURLWithPath: "/Applications/My Apps/Corvanib.app")

        let argsWithLogin = AppBundleMigration.relaunchArguments(
            destinationURL: destination,
            previousBundleURL: previous,
            refreshLoginItem: true
        )
        XCTAssertEqual(argsWithLogin, [
            "-n",
            "/Applications/My Apps/Corvanib.app",
            "--args",
            "--skip-bundle-rename",
            "--migrated-from-bundle",
            "/Applications/My Apps/Murmur.app",
            "--refresh-login-item",
        ])

        let parsed = AppBundleMigration.postMigrationContext(from: ["Corvanib"] + argsWithLogin)
        XCTAssertEqual(
            parsed,
            AppBundleMigration.PostMigrationContext(
                previousBundleURL: URL(fileURLWithPath: previous.standardizedFileURL.path, isDirectory: true),
                shouldRefreshLoginItem: true
            )
        )

        let argsWithoutLogin = AppBundleMigration.relaunchArguments(
            destinationURL: destination,
            previousBundleURL: previous,
            refreshLoginItem: false
        )
        XCTAssertFalse(argsWithoutLogin.contains("--refresh-login-item"))
        XCTAssertEqual(
            AppBundleMigration.postMigrationContext(from: argsWithoutLogin)?.shouldRefreshLoginItem,
            false
        )

        XCTAssertNil(AppBundleMigration.postMigrationContext(from: ["Corvanib"]))
        XCTAssertNil(AppBundleMigration.postMigrationContext(from: ["Corvanib", "--migrated-from-bundle", "/Applications/Other.app"]))
    }
}
