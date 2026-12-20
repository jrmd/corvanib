import CoreGraphics
import CorvanibCore
import XCTest

final class ScrollingStitcherTests: XCTestCase {
    // MARK: - Synthetic Image Helpers

    private struct RGBA: Equatable {
        var r: UInt8
        var g: UInt8
        var b: UInt8
        var a: UInt8 = 255
    }

    /// Creates a deterministic top-down RGBA bitmap (`pixels[y * width + x]`, y=0 is top).
    private func makeImage(width: Int, height: Int, pixelProvider: (Int, Int) -> RGBA) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let p = pixelProvider(x, y)
                let i = (y * width + x) * 4
                bytes[i] = p.r
                bytes[i + 1] = p.g
                bytes[i + 2] = p.b
                bytes[i + 3] = p.a
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func readPixels(_ image: CGImage) -> [RGBA] {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out = [RGBA]()
        out.reserveCapacity(w * h)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            out.append(RGBA(r: bytes[i], g: bytes[i + 1], b: bytes[i + 2], a: bytes[i + 3]))
        }
        return out
    }

    /// Generates a rich, non-repeating vertical page with distinct bands, diagonal stripes, and bars.
    private func makeSyntheticPage(width: Int, height: Int, topBlankRows: Int = 0) -> CGImage {
        makeImage(width: width, height: height) { x, y in
            if y < topBlankRows {
                return RGBA(r: 255, g: 255, b: 255)
            }
            let by = y - topBlankRows
            let band = by / 40
            let inBandY = by % 40
            // Deterministic pseudo-random per band + position so every vertical offset is uniquely identifiable.
            let h1 = (band &* 73 &+ 19) % 200
            let h2 = (band &* 137 &+ 53) % 200
            let h3 = (band &* 41 &+ 97) % 200
            let stripe = ((x + band * 17) / 16) % 2 == 0
            let barWidth = 40 + ((band * 67) % max(40, width - 80))
            if inBandY >= 12 && inBandY < 26 && x >= 24 && x < barWidth {
                return RGBA(r: UInt8(30 + h2), g: UInt8(40 + h3), b: UInt8(50 + h1))
            }
            if inBandY == 0 {
                return RGBA(r: 20, g: 20, b: 25)
            }
            let baseR = 140 + (h1 % 90) + (stripe ? 12 : -12)
            let baseG = 140 + (h2 % 90) + (stripe ? -8 : 8)
            let baseB = 140 + (h3 % 90) + ((x / 32) % 2 == 0 ? 10 : -10)
            return RGBA(
                r: UInt8(max(0, min(255, baseR))),
                g: UInt8(max(0, min(255, baseG))),
                b: UInt8(max(0, min(255, baseB)))
            )
        }
    }

    private func cropViewport(
        from page: CGImage,
        yOffset: Int,
        viewportHeight: Int,
        stickyTop: Int = 0,
        stickyBottom: Int = 0,
        scrollbarThumbY: Int? = nil,
        staticLeftWidth: Int = 0
    ) -> CGImage {
        let w = page.width
        let pagePixels = readPixels(page)
        return makeImage(width: w, height: viewportHeight) { x, y in
            if x < staticLeftWidth {
                let s = ((y / 24) * 53 + (x / 16) * 29) % 180
                return RGBA(r: UInt8(35 + s / 2), g: UInt8(40 + s / 3), b: UInt8(55 + s / 2))
            }
            if y < stickyTop {
                let n = ((x / 12) + (y / 8) * 3) % 2 == 0
                return n ? RGBA(r: 22, g: 30, b: 60) : RGBA(r: 210, g: 160, b: 70)
            }
            if stickyBottom > 0 && y >= viewportHeight - stickyBottom {
                let f = ((x / 14) + ((viewportHeight - y) / 6) * 5) % 2 == 0
                return f ? RGBA(r: 55, g: 18, b: 40) : RGBA(r: 90, g: 220, b: 190)
            }
            if let thumbY = scrollbarThumbY, x >= w - 14 && x < w - 3, y >= thumbY && y < thumbY + 90 {
                return RGBA(r: 90, g: 90, b: 95)
            }
            let sy = yOffset + y
            return pagePixels[sy * w + x]
        }
    }

    private func maxChannelError(_ a: CGImage, _ b: CGImage, ignoringRightColumns: Int = 0) -> Int {
        XCTAssertEqual(a.width, b.width)
        XCTAssertEqual(a.height, b.height)
        let pa = readPixels(a)
        let pb = readPixels(b)
        var maxErr = 0
        for y in 0..<a.height {
            for x in 0..<(a.width - ignoringRightColumns) {
                let i = y * a.width + x
                maxErr = max(maxErr, abs(Int(pa[i].r) - Int(pb[i].r)))
                maxErr = max(maxErr, abs(Int(pa[i].g) - Int(pb[i].g)))
                maxErr = max(maxErr, abs(Int(pa[i].b) - Int(pb[i].b)))
            }
        }
        return maxErr
    }

    private func countHeaderMarkers(in image: CGImage, markerColor: RGBA) -> Int {
        let pixels = readPixels(image)
        var rows = 0
        for y in 0..<image.height {
            let p = pixels[y * image.width + 6]
            if abs(Int(p.r) - Int(markerColor.r)) <= 4,
               abs(Int(p.g) - Int(markerColor.g)) <= 4,
               abs(Int(p.b) - Int(markerColor.b)) <= 4 {
                rows += 1
            }
        }
        return rows
    }

    // MARK: - Tests

    func testCleanVerticalScrollExactHeightAndPixels() {
        let page = makeSyntheticPage(width: 400, height: 3000)
        let viewH = 600
        let deltas = [220, 310, 180, 290, 250]
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        var y = 0
        XCTAssertEqual(stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH)), .initialFrame(totalPixelHeight: viewH))

        for dy in deltas {
            y += dy
            let outcome = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH))
            if case .appended(let measuredDy, let totalH, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
                XCTAssertEqual(totalH, y + viewH)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }

        let stitched = stitcher.finalize()!
        let expectedTotal = y + viewH
        XCTAssertEqual(stitched.height, expectedTotal)
        let expected = page.cropping(to: CGRect(x: 0, y: 0, width: 400, height: expectedTotal))!
        XCTAssertEqual(maxChannelError(stitched, expected), 0)
    }

    func testStickyTopHeaderAppearsOnce() {
        let page = makeSyntheticPage(width: 400, height: 2200)
        let viewH = 600
        let stickyTop = 64
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        var y = 0
        _ = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyTop: stickyTop))
        for dy in [240, 260, 250] {
            y += dy
            let outcome = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyTop: stickyTop))
            if case .appended(let measuredDy, _, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }

        XCTAssertGreaterThanOrEqual(stitcher.topStickyHeight, stickyTop - 2)
        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, y + viewH)
        let topMarkerRows = countHeaderMarkers(in: stitched, markerColor: RGBA(r: 22, g: 30, b: 60))
        XCTAssertLessThanOrEqual(topMarkerRows, stickyTop + 4)
        // Ensure body right below the sticky header is not duplicated in the middle.
        let midMarkerColor = RGBA(r: 22, g: 30, b: 60)
        let pixels = readPixels(stitched)
        for row in (stickyTop + 20)..<stitched.height {
            let p = pixels[row * stitched.width + 6]
            XCTAssertFalse(p == midMarkerColor, "Unexpected duplicate sticky header row at \(row)")
        }
    }

    func testStickyBottomFooterAppearsOnce() {
        let page = makeSyntheticPage(width: 400, height: 2200)
        let viewH = 600
        let stickyBottom = 48
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        var y = 0
        _ = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyBottom: stickyBottom))
        for dy in [240, 260, 250] {
            y += dy
            let outcome = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyBottom: stickyBottom))
            if case .appended(let measuredDy, _, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }

        XCTAssertGreaterThanOrEqual(stitcher.bottomStickyHeight, stickyBottom - 2)
        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, y + viewH)
        let footerColor = RGBA(r: 55, g: 18, b: 40)
        let pixels = readPixels(stitched)
        for row in 0..<(stitched.height - stickyBottom - 16) {
            let p = pixels[row * stitched.width + 6]
            XCTAssertFalse(p == footerColor, "Unexpected duplicate sticky footer row at \(row)")
        }
    }

    func testStickyHeaderAndFooterCombined() {
        let page = makeSyntheticPage(width: 400, height: 2200)
        let viewH = 600
        let stickyTop = 64
        let stickyBottom = 48
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        var y = 0
        _ = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyTop: stickyTop, stickyBottom: stickyBottom))
        for dy in [220, 250, 230] {
            y += dy
            let outcome = stitcher.append(cropViewport(from: page, yOffset: y, viewportHeight: viewH, stickyTop: stickyTop, stickyBottom: stickyBottom))
            if case .appended(let measuredDy, _, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }

        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, y + viewH)
        XCTAssertGreaterThanOrEqual(stitcher.topStickyHeight, stickyTop - 2)
        XCTAssertGreaterThanOrEqual(stitcher.bottomStickyHeight, stickyBottom - 2)
    }

    func testBlankWhiteTopMarginNotMistakenForStickyHeader() {
        let page = makeSyntheticPage(width: 400, height: 2000, topBlankRows: 120)
        let viewH = 600
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 0, viewportHeight: viewH))
        let outcome = stitcher.append(cropViewport(from: page, yOffset: 60, viewportHeight: viewH))
        if case .appended(let dy, _, _) = outcome {
            XCTAssertEqual(dy, 60)
        } else {
            XCTFail("Expected .appended, got \(outcome)")
        }
        XCTAssertEqual(stitcher.topStickyHeight, 0)
    }

    func testMovingScrollbarOnRightEdgeIgnored() {
        let page = makeSyntheticPage(width: 400, height: 2200)
        let viewH = 600
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 0, viewportHeight: viewH, scrollbarThumbY: 40))
        var y = 0
        for (i, dy) in [230, 270, 240].enumerated() {
            y += dy
            let outcome = stitcher.append(
                cropViewport(from: page, yOffset: y, viewportHeight: viewH, scrollbarThumbY: 140 + i * 110)
            )
            if case .appended(let measuredDy, _, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }

        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, y + viewH)
        let expected = page.cropping(to: CGRect(x: 0, y: 0, width: 400, height: y + viewH))!
        XCTAssertEqual(maxChannelError(stitched, expected, ignoringRightColumns: 16), 0)
    }

    func testStaticLeftSidebarColumnMasking() {
        let page = makeSyntheticPage(width: 400, height: 2200)
        let viewH = 600
        let sidebarW = 140 // 35% static left sidebar
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 0, viewportHeight: viewH, staticLeftWidth: sidebarW))
        for dy in [240, 210, 260] {
            let outcome = stitcher.append(
                cropViewport(from: page, yOffset: stitcher.totalPixelHeight - viewH + dy, viewportHeight: viewH, staticLeftWidth: sidebarW)
            )
            if case .appended(let measuredDy, _, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
            } else {
                XCTFail("Expected .appended, got \(outcome)")
            }
        }
    }

    func testReverseProbeDetectsUpwardScroll() {
        let page = makeSyntheticPage(width: 400, height: 1800)
        let viewH = 600
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 400, viewportHeight: viewH))
        let outcome = stitcher.append(cropViewport(from: page, yOffset: 280, viewportHeight: viewH), allowReverseProbe: true)
        XCTAssertEqual(outcome, .scrolledUp(deltaY: 120))
        XCTAssertEqual(stitcher.totalPixelHeight, viewH)
    }

    func testOverscrollBounceIgnoredDuringDownwardCapture() {
        let page = makeSyntheticPage(width: 400, height: 1800)
        let viewH = 600
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 200, viewportHeight: viewH))
        let bounce = stitcher.append(cropViewport(from: page, yOffset: 160, viewportHeight: viewH), allowReverseProbe: false)
        XCTAssertEqual(bounce, .scrolledUp(deltaY: 40))
        XCTAssertEqual(stitcher.totalPixelHeight, viewH)
    }

    func testIdenticalFrameReturnsUnchanged() {
        let page = makeSyntheticPage(width: 400, height: 1000)
        let view = cropViewport(from: page, yOffset: 0, viewportHeight: 500)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        XCTAssertEqual(stitcher.append(view), .initialFrame(totalPixelHeight: 500))
        XCTAssertEqual(stitcher.append(view), .unchanged)
    }

    func testOverlapLostOnUnrelatedFrame() {
        let page = makeSyntheticPage(width: 400, height: 1000)
        let unrelated = makeImage(width: 400, height: 500) { x, y in
            RGBA(r: UInt8((x * 13) % 256), g: UInt8((y * 29) % 256), b: UInt8(((x ^ y) * 7) % 256))
        }
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 0, viewportHeight: 500))
        XCTAssertEqual(stitcher.append(unrelated), .overlapLost)
    }

    func testMaxPixelHeightCapEnforced() {
        let page = makeSyntheticPage(width: 400, height: 2400)
        let viewH = 500
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(maxPixelHeight: 1200, displayScale: 1.0))

        _ = stitcher.append(cropViewport(from: page, yOffset: 0, viewportHeight: viewH))
        XCTAssertEqual(stitcher.append(cropViewport(from: page, yOffset: 300, viewportHeight: viewH)), .appended(deltaY: 300, totalPixelHeight: 800, confidence: 1.0))
        XCTAssertEqual(stitcher.append(cropViewport(from: page, yOffset: 600, viewportHeight: viewH)), .appended(deltaY: 300, totalPixelHeight: 1100, confidence: 1.0))
        XCTAssertEqual(stitcher.append(cropViewport(from: page, yOffset: 900, viewportHeight: viewH)), .reachedMaxHeight(totalPixelHeight: 1200))

        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, 1200)
    }

    func testSingleFrameFinalizeReturnsOriginal() {
        let page = makeSyntheticPage(width: 320, height: 480)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))

        _ = stitcher.append(page)
        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.width, 320)
        XCTAssertEqual(stitched.height, 480)
        XCTAssertEqual(maxChannelError(stitched, page), 0)
    }

    func testSparseWhitePageWithNarrowTextColumnDetectsMovementAndStitches() {
        // Wide white margins with only a narrow 140px central content column.
        let page = makeImage(width: 800, height: 2000) { x, y in
            guard x >= 330 && x < 470 else {
                return RGBA(r: 255, g: 255, b: 255)
            }
            let band = y / 36
            let inBand = y % 36
            if inBand >= 10 && inBand < 22 {
                let len = 40 + ((band * 43) % 90)
                if x < 330 + len {
                    let shade = UInt8(30 + ((band * 29 + x) % 90))
                    return RGBA(r: shade, g: shade, b: UInt8(min(255, Int(shade) + 20)))
                }
            }
            return RGBA(r: 252, g: 252, b: 252)
        }

        let viewH = 600
        let f0 = cropViewport(from: page, yOffset: 0, viewportHeight: viewH)
        let f1 = cropViewport(from: page, yOffset: 240, viewportHeight: viewH)
        let f2 = cropViewport(from: page, yOffset: 480, viewportHeight: viewH)

        XCTAssertGreaterThan(ScrollingStitcher.frameDifference(f0, f1), 0.5)

        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 1.0))
        _ = stitcher.append(f0)
        if case .appended(let dy1, let h1, _) = stitcher.append(f1) {
            XCTAssertEqual(dy1, 240)
            XCTAssertEqual(h1, 840)
        } else {
            XCTFail("Expected f1 to append cleanly on sparse white page")
        }
        if case .appended(let dy2, let h2, _) = stitcher.append(f2) {
            XCTAssertEqual(dy2, 240)
            XCTAssertEqual(h2, 1080)
        } else {
            XCTFail("Expected f2 to append cleanly on sparse white page")
        }

        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, 1080)
        let expected = page.cropping(to: CGRect(x: 0, y: 0, width: 800, height: 1080))!
        XCTAssertEqual(maxChannelError(stitched, expected), 0)
    }

    func testRetinaViewportFastStitching() {
        let page = makeSyntheticPage(width: 1200, height: 3000)
        let viewH = 900
        let dy = 650 // ~72% of viewport height
        let frames = [0, dy, dy * 2, dy * 3].map { cropViewport(from: page, yOffset: $0, viewportHeight: viewH) }

        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(displayScale: 2.0))
        let start = CFAbsoluteTimeGetCurrent()
        _ = stitcher.append(frames[0])
        for i in 1..<frames.count {
            let outcome = stitcher.append(frames[i])
            if case .appended(let measuredDy, let totalH, _) = outcome {
                XCTAssertEqual(measuredDy, dy)
                XCTAssertEqual(totalH, i * dy + viewH)
            } else {
                XCTFail("Expected .appended at step \(i), got \(outcome)")
            }
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.5, "Expected Retina stitching to complete in < 0.5s, took \(elapsed)s")

        let expectedTotal = (frames.count - 1) * dy + viewH
        let stitched = stitcher.finalize()!
        XCTAssertEqual(stitched.height, expectedTotal)
        let expected = page.cropping(to: CGRect(x: 0, y: 0, width: 1200, height: expectedTotal))!
        XCTAssertEqual(maxChannelError(stitched, expected), 0)
    }
}
