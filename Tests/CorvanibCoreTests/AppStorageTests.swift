import XCTest
@testable import CorvanibCore

final class AppStorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-storage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFreshInstallUsesCorvanibFolder() {
        let storage = AppStorage(baseDirectory: root)
        let report = storage.migrateIfNeeded(isDev: false)

        XCTAssertEqual(report.sharedOutcome, .current)
        XCTAssertEqual(report.sharedDirectory.lastPathComponent, "Corvanib")
        XCTAssertEqual(storage.modelsDirectory.path, root.appendingPathComponent("Corvanib/models").path)
        XCTAssertEqual(storage.dictionaryDirectory(isDev: false).path, root.appendingPathComponent("Corvanib").path)
    }

    func testCleanMigrationMovesMurmurFolderAndRenamesModels() throws {
        let legacy = root.appendingPathComponent("Murmur")
        let models = legacy.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("dict".utf8).write(to: legacy.appendingPathComponent("dictionary.json"))
        try Data("gguf".utf8).write(to: models.appendingPathComponent("murmur-clean-v2-q8_0.gguf"))
        try Data("part".utf8).write(to: models.appendingPathComponent("murmur-clean-1.7b-q4_k_m.gguf.part"))

        let storage = AppStorage(baseDirectory: root)
        let report = storage.migrateIfNeeded(isDev: false)

        XCTAssertEqual(report.sharedOutcome, .migrated)
        XCTAssertEqual(report.sharedDirectory.lastPathComponent, "Corvanib")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Corvanib/dictionary.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Corvanib/models/corvanib-clean-v2-q8_0.gguf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Corvanib/models/corvanib-clean-1.7b-q4_k_m.gguf.part").path))
        XCTAssertEqual(Set(report.renamedModelFiles), ["corvanib-clean-v2-q8_0.gguf", "corvanib-clean-1.7b-q4_k_m.gguf.part"])
    }

    func testFailedMoveFallsBackToLegacyFolder() throws {
        let legacy = root.appendingPathComponent("Murmur")
        let models = legacy.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("dict".utf8).write(to: legacy.appendingPathComponent("dictionary.json"))
        try Data("gguf".utf8).write(to: models.appendingPathComponent("murmur-clean-v2-q8_0.gguf"))

        enum MoveFailure: LocalizedError {
            case denied
            var errorDescription: String? { "permission denied" }
        }

        let storage = AppStorage(baseDirectory: root) { _, _ in throw MoveFailure.denied }
        let report = storage.migrateIfNeeded(isDev: false)

        XCTAssertEqual(report.sharedOutcome, .fallbackToLegacy("permission denied"))
        XCTAssertEqual(report.sharedDirectory.lastPathComponent, "Murmur")
        XCTAssertEqual(storage.sharedDirectory.path, legacy.path)
        XCTAssertEqual(storage.dictionaryDirectory(isDev: false).path, legacy.path)
        XCTAssertEqual(storage.modelsDirectory.path, models.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("dictionary.json").path))
    }

    func testMergeWhenBothFoldersExistPreservesNewerFiles() throws {
        let legacy = root.appendingPathComponent("Murmur")
        let legacyModels = legacy.appendingPathComponent("models")
        let current = root.appendingPathComponent("Corvanib")
        try FileManager.default.createDirectory(at: legacyModels, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try Data("old-dict".utf8).write(to: legacy.appendingPathComponent("dictionary.json"))
        try Data("new-dict".utf8).write(to: current.appendingPathComponent("dictionary.json"))
        try Data("gguf".utf8).write(to: legacyModels.appendingPathComponent("murmur-clean-1.7b-q8_0.gguf"))

        let storage = AppStorage(baseDirectory: root)
        let report = storage.migrateIfNeeded(isDev: false)

        XCTAssertEqual(report.sharedOutcome, .merged)
        XCTAssertEqual(try String(contentsOf: current.appendingPathComponent("dictionary.json"), encoding: .utf8), "new-dict")
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.appendingPathComponent("models/corvanib-clean-1.7b-q8_0.gguf").path))
    }

    func testDevBuildMigratesDevFolderSeparately() throws {
        let legacyDev = root.appendingPathComponent("Murmur (dev)")
        try FileManager.default.createDirectory(at: legacyDev, withIntermediateDirectories: true)
        try Data("dev-dict".utf8).write(to: legacyDev.appendingPathComponent("dictionary.json"))

        let storage = AppStorage(baseDirectory: root)
        let report = storage.migrateIfNeeded(isDev: true)

        XCTAssertEqual(report.devOutcome, .migrated)
        XCTAssertEqual(report.devDirectory?.lastPathComponent, "Corvanib (dev)")
        XCTAssertEqual(storage.dictionaryDirectory(isDev: true).lastPathComponent, "Corvanib (dev)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Corvanib (dev)/dictionary.json").path))
    }

    func testCleanupModelDecodesLegacyAndCurrentRawValues() {
        XCTAssertEqual(CleanupModel(storedRawValue: "murmurCleanV2"), .corvanibCleanV2)
        XCTAssertEqual(CleanupModel(storedRawValue: "murmurClean1_7B"), .corvanibClean1_7B)
        XCTAssertEqual(CleanupModel(storedRawValue: "murmurClean1_7BQ4"), .corvanibClean1_7BQ4)
        XCTAssertEqual(CleanupModel(storedRawValue: "murmurClean"), .corvanibClean)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibCleanV2"), .corvanibCleanV2)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibClean1_7B"), .corvanibClean1_7B)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibClean1_7BQ4"), .corvanibClean1_7BQ4)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibClean"), .corvanibClean)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibTagger68M"), .corvanibTagger68M)
        XCTAssertEqual(CleanupModel(storedRawValue: "corvanibTagger32M"), .corvanibTagger32M)
        XCTAssertEqual(CleanupModel(storedRawValue: "custom"), .custom)
        XCTAssertNil(CleanupModel(storedRawValue: "unknown"))
    }
}
