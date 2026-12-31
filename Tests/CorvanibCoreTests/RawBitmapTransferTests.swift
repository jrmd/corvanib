import CoreGraphics
import CorvanibCore
import Foundation
import XCTest

final class RawBitmapTransferTests: XCTestCase {
    private func makeTestImage(width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        // Fill with four distinct colored quadrants so any crop/swizzle/stride bug is obvious.
        ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0.1, green: 0.8, blue: 0.3, alpha: 1.0)
        ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height / 2))
        ctx.setFillColor(red: 0.15, green: 0.35, blue: 0.95, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height - height / 2))
        ctx.setFillColor(red: 0.95, green: 0.85, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: width / 2, y: height / 2, width: width - width / 2, height: height - height / 2))
        return ctx.makeImage()!
    }

    private func sampleBGRA(of image: CGImage, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        var pixel: [UInt8] = [0, 0, 0, 0]
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: bitmapInfo
        )!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    func testRoundTripPreservesDimensionsPixelsAndDisplayP3ColorSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let source = makeTestImage(width: 120, height: 80, colorSpace: p3)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("raw-bitmap-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("capture.rawimg")
        XCTAssertTrue(RawBitmapTransfer.write(source, to: fileURL))

        let loaded = try XCTUnwrap(RawBitmapTransfer.read(atPath: fileURL.path, unlinkAfterMap: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "File should be unlinked immediately after mmap")
        XCTAssertEqual(loaded.width, source.width)
        XCTAssertEqual(loaded.height, source.height)
        XCTAssertEqual(loaded.colorSpace?.copyICCData() as Data?, p3.copyICCData() as Data?)

        for (x, y) in [(10, 10), (100, 10), (10, 70), (100, 70)] {
            let expected = sampleBGRA(of: source, x: x, y: y)
            let actual = sampleBGRA(of: loaded, x: x, y: y)
            XCTAssertEqual(actual.r, expected.r, "R mismatch at (\(x),\(y))")
            XCTAssertEqual(actual.g, expected.g, "G mismatch at (\(x),\(y))")
            XCTAssertEqual(actual.b, expected.b, "B mismatch at (\(x),\(y))")
            XCTAssertEqual(actual.a, expected.a, "A mismatch at (\(x),\(y))")
        }
    }

    func testRoundTripCroppedSubImageMatchesPixels() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let parent = makeTestImage(width: 200, height: 160, colorSpace: srgb)
        let cropped = try XCTUnwrap(parent.cropping(to: CGRect(x: 80, y: 60, width: 60, height: 50)))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("raw-bitmap-crop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("crop.rawimg")
        XCTAssertTrue(RawBitmapTransfer.write(cropped, to: fileURL))

        let loaded = try XCTUnwrap(RawBitmapTransfer.read(atPath: fileURL.path, unlinkAfterMap: true))
        XCTAssertEqual(loaded.width, 60)
        XCTAssertEqual(loaded.height, 50)

        for (x, y) in [(5, 5), (50, 5), (5, 45), (50, 45)] {
            let expected = sampleBGRA(of: cropped, x: x, y: y)
            let actual = sampleBGRA(of: loaded, x: x, y: y)
            XCTAssertEqual(actual.r, expected.r)
            XCTAssertEqual(actual.g, expected.g)
            XCTAssertEqual(actual.b, expected.b)
            XCTAssertEqual(actual.a, expected.a)
        }
    }

    func testFallbackReadsStandardPNG() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = makeTestImage(width: 40, height: 30, colorSpace: srgb)
        let pngData = try XCTUnwrap(ScreenshotRenderer.encodePNG(source, scale: 2))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("raw-bitmap-png-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("legacy.png")
        try pngData.write(to: fileURL)

        let loaded = try XCTUnwrap(RawBitmapTransfer.read(atPath: fileURL.path, unlinkAfterMap: true))
        XCTAssertEqual(loaded.width, 40)
        XCTAssertEqual(loaded.height, 30)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }
}
