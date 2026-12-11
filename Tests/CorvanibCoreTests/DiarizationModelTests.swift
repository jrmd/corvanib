import FluidAudio
import XCTest
@testable import CorvanibCore

final class DiarizationModelTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-diar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDiarizationModelMetadataAndPresetMappings() {
        XCTAssertEqual(DiarizationModel.default, .nemotron3Fast32)
        XCTAssertEqual(DiarizationModel.allCases, [.nemotron3Fast32, .nemotron3Fast128, .nemotron3Compact128])

        XCTAssertEqual(DiarizationModel.nemotron3Fast32.approximateBytes, 190_000_000)
        XCTAssertEqual(DiarizationModel.nemotron3Fast128.approximateBytes, 190_000_000)
        XCTAssertEqual(DiarizationModel.nemotron3Compact128.approximateBytes, 95_000_000)

        XCTAssertEqual(DiarizationModel.nemotron3Fast32.nemotronConfig.modelFileName, Nemotron3Config.fast32.modelFileName)
        XCTAssertFalse(DiarizationModel.nemotron3Fast32.nemotronConfig.splitGraph)
        XCTAssertEqual(DiarizationModel.nemotron3Fast32.nemotronConfig.hubSubdirectory, "monolithic/v2")

        XCTAssertEqual(DiarizationModel.nemotron3Fast128.nemotronConfig.modelFileName, Nemotron3Config.fast128.modelFileName)
        XCTAssertFalse(DiarizationModel.nemotron3Fast128.nemotronConfig.splitGraph)

        let compactCfg = DiarizationModel.nemotron3Compact128.nemotronConfig
        XCTAssertTrue(compactCfg.splitGraph)
        XCTAssertEqual(compactCfg.hubSubdirectory, "split")
        XCTAssertEqual(compactCfg.modelFileName, Nemotron3Config.preset(named: "c128-split-w8a8")?.modelFileName)

        let diarRoot = ModelStorage.diarizationFolder.standardizedFileURL.path
        XCTAssertEqual(Set(DiarizationModel.allCases.map(\.bundleURL.standardizedFileURL.path)).count, 3)
        for model in DiarizationModel.allCases {
            XCTAssertEqual(model.directory.standardizedFileURL.path, diarRoot)
            XCTAssertTrue(model.bundleURL.standardizedFileURL.path.hasPrefix(diarRoot + "/"))
            XCTAssertFalse(model.displayName.isEmpty)
            XCTAssertFalse(model.shortName.isEmpty)
            XCTAssertFalse(model.detail.isEmpty)
            XCTAssertEqual(model.licenceURL.host, "huggingface.co")
        }
    }

    func testCacheLayoutInstallDetectionAndRemoval() throws {
        let fm = FileManager.default
        let fast32 = DiarizationModel.nemotron3Fast32
        let compact = DiarizationModel.nemotron3Compact128

        XCTAssertFalse(fast32.isInstalled(in: root))
        XCTAssertFalse(compact.isInstalled(in: root))
        XCTAssertEqual(fast32.installedBytes(in: root), 0)

        // Populate fast32 bundle + shared assets + version marker matching FluidAudio's layout.
        let fast32Bundle = fast32.bundleURL(in: root)
        try fm.createDirectory(at: fast32Bundle, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: fast32Bundle.appendingPathComponent("coremldata.bin"))
        XCTAssertFalse(fast32.isInstalled(in: root), "Missing silence embedding and version marker")

        try Data(repeating: 2, count: 2048).write(to: root.appendingPathComponent(ModelNames.Nemotron3.silenceEmbeddingFile))
        XCTAssertFalse(fast32.isInstalled(in: root), "Missing weights version marker")

        // Stale version marker must not count as installed.
        let markerURL = root.appendingPathComponent(ModelNames.Nemotron3.weightsVersionFile)
        try Data("preview-2025-01-01\n".utf8).write(to: markerURL)
        XCTAssertFalse(fast32.isInstalled(in: root), "Stale weights version must be rejected")

        try Data((ModelNames.Nemotron3.weightsVersion + "\n").utf8).write(to: markerURL)
        XCTAssertTrue(fast32.isInstalled(in: root))
        XCTAssertGreaterThan(fast32.installedBytes(in: root), 0)

        // Split-graph preset additionally requires pre_encode_proj_t.bin.
        let compactBundle = compact.bundleURL(in: root)
        try fm.createDirectory(at: compactBundle, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 4096).write(to: compactBundle.appendingPathComponent("coremldata.bin"))
        XCTAssertFalse(compact.isInstalled(in: root), "Split preset requires pre_encode_proj_t.bin")

        let projURL = root.appendingPathComponent(ModelNames.Nemotron3.preEncodeProjectionFile)
        try Data(repeating: 4, count: 2048).write(to: projURL)
        XCTAssertTrue(compact.isInstalled(in: root))
        XCTAssertGreaterThan(compact.installedBytes(in: root), 0)

        // Removing compact drops its bundle and split-only projection, while keeping fast32 intact.
        try ModelStorage.remove(compact, in: root)
        XCTAssertFalse(compact.isInstalled(in: root))
        XCTAssertFalse(fm.fileExists(atPath: projURL.path))
        XCTAssertTrue(fast32.isInstalled(in: root))

        // Removing the last preset cleans up shared root assets and prunes the empty root.
        try ModelStorage.remove(fast32, in: root)
        XCTAssertFalse(fast32.isInstalled(in: root))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(ModelNames.Nemotron3.silenceEmbeddingFile).path))
        XCTAssertFalse(fm.fileExists(atPath: markerURL.path))
    }

    func testAppStorageMeetingDirectoriesAndDiagnosticCategory() {
        let storage = AppStorage(baseDirectory: root)
        XCTAssertEqual(storage.defaultMeetingsDirectory(isDev: false).lastPathComponent, "Corvanib Meetings")
        XCTAssertEqual(storage.defaultMeetingsDirectory(isDev: true).lastPathComponent, "Corvanib Meetings (dev)")

        let releaseScratch = storage.meetingScratchDirectory(isDev: false)
        let devScratch = storage.meetingScratchDirectory(isDev: true)
        XCTAssertEqual(releaseScratch.lastPathComponent, "murder-mode-active")
        XCTAssertEqual(releaseScratch.deletingLastPathComponent().lastPathComponent, "Corvanib")
        XCTAssertEqual(devScratch.lastPathComponent, "murder-mode-active-dev")
        XCTAssertEqual(devScratch.deletingLastPathComponent().lastPathComponent, "Corvanib")

        XCTAssertEqual(DiagnosticLog.Category.meeting.rawValue, "meeting")
    }
}
