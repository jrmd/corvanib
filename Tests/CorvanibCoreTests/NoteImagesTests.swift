import CorvanibCore
import Foundation
import XCTest

final class NoteImagesTests: XCTestCase {
    private var tempRoot: URL!
    private var store: NoteStore!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoteImagesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsSuiteName = "NoteImagesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        store = NoteStore(defaultDirectory: tempRoot, userDefaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: defaultsSuiteName)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testExtractReferencesIgnoresCodeBlocksAndInlineCode() {
        let md = """
        Here is a real image:
        ![](assets/shot.png)
        And one with alt and title:
        ![Diagram](<assets/my diagram.png> "Architecture")
        Inline code `![fake](assets/nope.png)` must be ignored.
        ```markdown
        ![fenced](assets/fenced.png)
        ```
        Remote: ![logo](https://example.com/logo.png)
        """

        let refs = NoteImages.extractReferences(in: md)
        XCTAssertEqual(refs.count, 3)
        XCTAssertEqual(refs[0].altText, "")
        XCTAssertEqual(refs[0].destination, "assets/shot.png")
        XCTAssertFalse(refs[0].isRemoteURL)

        XCTAssertEqual(refs[1].altText, "Diagram")
        XCTAssertEqual(refs[1].destination, "assets/my diagram.png")
        XCTAssertFalse(refs[1].isRemoteURL)

        XCTAssertEqual(refs[2].altText, "logo")
        XCTAssertEqual(refs[2].destination, "https://example.com/logo.png")
        XCTAssertTrue(refs[2].isRemoteURL)
    }

    func testResolveLocalURLPreventsTraversalAndRemoteSchemes() {
        let valid = NoteImages.resolveLocalURL(for: "assets/photo.png", notesDirectory: tempRoot)
        XCTAssertNotNil(valid)
        XCTAssertEqual(valid?.relativePath, "assets/photo.png")

        XCTAssertNil(NoteImages.resolveLocalURL(for: "../secret.png", notesDirectory: tempRoot))
        XCTAssertNil(NoteImages.resolveLocalURL(for: "assets/../../etc/passwd", notesDirectory: tempRoot))
        XCTAssertNil(NoteImages.resolveLocalURL(for: "/tmp/abs.png", notesDirectory: tempRoot))
        XCTAssertNil(NoteImages.resolveLocalURL(for: "https://example.com/a.png", notesDirectory: tempRoot))
        XCTAssertNil(NoteImages.resolveLocalURL(for: "data:image/png;base64,abc", notesDirectory: tempRoot))
    }

    func testSaveLoadAndDeleteUnreferencedAssets() throws {
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let rel1 = try store.saveImageAsset(data: pngData, fileExtension: "png", baseName: "Screenshot 1")
        let rel2 = try store.saveImageAsset(data: pngData, fileExtension: "jpg", baseName: "Orphan")

        XCTAssertTrue(rel1.hasPrefix("assets/screenshot-1-"))
        XCTAssertTrue(rel1.hasSuffix(".png"))
        XCTAssertTrue(rel2.hasPrefix("assets/orphan-"))
        XCTAssertTrue(rel2.hasSuffix(".jpg"))

        let bodyA = "Hello\n![](\(rel1))\nWorld"
        let assetsA = store.localImageAssets(in: bodyA)
        XCTAssertEqual(assetsA.count, 1)
        XCTAssertTrue(assetsA[0].existsOnDisk)
        XCTAssertEqual(assetsA[0].fileSizeBytes, Int64(pngData.count))

        let unused = store.unusedImageAssets(referencedByBodies: [bodyA])
        XCTAssertEqual(unused.map(\.relativePath), [rel2])

        // Keep rel1 while another body still references it.
        let deletedShared = try store.deleteImageAssetIfUnreferenced(
            relativePath: rel1,
            remainingBodies: [bodyA],
            moveToTrash: false
        )
        XCTAssertFalse(deletedShared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(rel1).path))

        // Delete rel2 cleanly since no note references it.
        let deletedOrphan = try store.deleteImageAssetIfUnreferenced(
            relativePath: rel2,
            remainingBodies: [bodyA],
            moveToTrash: false
        )
        XCTAssertTrue(deletedOrphan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(rel2).path))

        // Delete rel1 once no note references it; empty assets/ folder is cleaned up.
        let deletedLast = try store.deleteImageAssetIfUnreferenced(
            relativePath: rel1,
            remainingBodies: [],
            moveToTrash: false
        )
        XCTAssertTrue(deletedLast)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.assetsDirectory.path))
    }

    func testDeleteImageAssetRejectsPathOutsideNotesDirectory() {
        let outside = tempRoot.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).png")
        XCTAssertThrowsError(try store.deleteImageAsset(at: outside, moveToTrash: false)) { error in
            XCTAssertEqual(error as? NoteImageError, .unsafePath)
        }
    }

    func testRemovingReferenceCleansStandaloneLineAndCollapsesExtraBlankLine() {
        let body = "First\n\n![](assets/a.png)\n\nSecond"
        let refs = NoteImages.extractReferences(in: body)
        XCTAssertEqual(refs.count, 1)
        let updated = NoteImages.removingReference(refs[0], from: body)
        XCTAssertEqual(updated, "First\n\nSecond")
    }

    func testRemovingInlineReferenceAvoidsDoubleSpaces() {
        let body = "Before ![icon](assets/i.png) after"
        let refs = NoteImages.extractReferences(in: body)
        XCTAssertEqual(refs.count, 1)
        let updated = NoteImages.removingReference(refs[0], from: body)
        XCTAssertEqual(updated, "Before after")
    }

    func testCopyAssetsNonDestructivelyCopiesOnlyMissingImages() throws {
        let source = tempRoot.appendingPathComponent("src", isDirectory: true)
        let dest = tempRoot.appendingPathComponent("dst", isDirectory: true)
        let srcAssets = source.appendingPathComponent("assets", isDirectory: true)
        let dstAssets = dest.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: srcAssets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstAssets, withIntermediateDirectories: true)

        try Data("new".utf8).write(to: srcAssets.appendingPathComponent("a.png"))
        try Data("src-existing".utf8).write(to: srcAssets.appendingPathComponent("b.png"))
        try Data("dst-existing".utf8).write(to: dstAssets.appendingPathComponent("b.png"))
        try Data("ignore".utf8).write(to: srcAssets.appendingPathComponent("notes.txt"))

        try NoteImages.copyAssetsNonDestructively(from: source, to: dest)

        XCTAssertEqual(try Data(contentsOf: dstAssets.appendingPathComponent("a.png")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: dstAssets.appendingPathComponent("b.png")), Data("dst-existing".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstAssets.appendingPathComponent("notes.txt").path))
    }

    func testEmptyAltImageStrippedFromPreviewAndWordCount() {
        let body = "Intro\n![](assets/image-20261229-abc123.png)\nOutro"
        XCTAssertEqual(NoteMarkdownCodec.makePreview(from: body), "Intro Outro")
        XCTAssertEqual(NoteMarkdownCodec.wordCount(in: body), 2)
    }
}
