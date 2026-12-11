import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import CorvanibCore

final class ScreenshotAnnotationTests: XCTestCase {

    // MARK: - Tool & Color

    func testToolsAndColorPresets() throws {
        XCTAssertEqual(AnnotationTool.allCases.count, 11)
        XCTAssertEqual(AnnotationTool.voiceCallout.id, "voiceCallout")
        XCTAssertEqual(AnnotationColor.presets.count, 8)

        let encoded = try JSONEncoder().encode(AnnotationColor.coralRed)
        let decoded = try JSONDecoder().decode(AnnotationColor.self, from: encoded)
        XCTAssertEqual(decoded, .coralRed)
        XCTAssertEqual(decoded.cgColor.alpha, 1.0, accuracy: 0.001)
    }

    // MARK: - AnnotationHistory (Undo / Redo)

    func testHistoryPushUndoRedoAndBranchClear() {
        let base = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300))
        let itemA = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 40), cornerRadius: 4))
        let itemB = AnnotationItem(kind: .ellipse(rect: CGRect(x: 60, y: 60, width: 50, height: 30)))
        let itemC = AnnotationItem(kind: .arrow(start: CGPoint(x: 5, y: 5), end: CGPoint(x: 50, y: 50)))

        var doc1 = base; doc1.items = [itemA]
        var doc2 = base; doc2.items = [itemA, itemB]
        var doc3 = base; doc3.items = [itemA, itemC]

        var history = AnnotationHistory(initial: base)
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)

        history.push(doc1)
        history.push(doc1) // no-op duplicate
        history.push(doc2)
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.current, doc2)

        history.undo()
        XCTAssertEqual(history.current, doc1)
        XCTAssertTrue(history.canRedo)

        history.undo()
        XCTAssertEqual(history.current, base)
        XCTAssertFalse(history.canUndo)

        history.redo()
        XCTAssertEqual(history.current, doc1)

        // Pushing after undo clears redo branch
        history.push(doc3)
        XCTAssertEqual(history.current, doc3)
        XCTAssertFalse(history.canRedo)

        history.undo()
        XCTAssertEqual(history.current, doc1)
    }

    func testHistoryLiveReplaceAndCommitDrag() {
        let base = AnnotationDocument(canvasSize: CGSize(width: 200, height: 200))
        let rectItem = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 40), cornerRadius: 0))
        var startDoc = base; startDoc.items = [rectItem]

        var history = AnnotationHistory(initial: startDoc)
        let midDoc = startDoc.translated(itemID: rectItem.id, by: CGSize(width: 15, height: 0))
        let endDoc = startDoc.translated(itemID: rectItem.id, by: CGSize(width: 40, height: 20))

        history.replaceCurrent(midDoc)
        XCTAssertFalse(history.canUndo, "live preview drags must not spam the undo stack")
        XCTAssertEqual(history.current, midDoc)

        history.commitDrag(before: startDoc, after: startDoc)
        XCTAssertFalse(history.canUndo, "zero-delta drag should not record an undo entry")

        history.commitDrag(before: startDoc, after: endDoc)
        XCTAssertTrue(history.canUndo)
        XCTAssertEqual(history.current, endDoc)

        history.undo()
        XCTAssertEqual(history.current, startDoc)
        history.redo()
        XCTAssertEqual(history.current, endDoc)
    }

    func testHistoryMaxStepsBound() {
        let base = AnnotationDocument(canvasSize: CGSize(width: 100, height: 100))
        var history = AnnotationHistory(initial: base, maxSteps: 3)

        for i in 1...5 {
            var doc = base
            doc.items = [AnnotationItem(kind: .text(origin: CGPoint(x: CGFloat(i), y: 0), text: "\(i)", maxWidth: 80))]
            history.push(doc)
        }

        var undoCount = 0
        while history.canUndo {
            history.undo()
            undoCount += 1
        }
        XCTAssertEqual(undoCount, 3)
    }

    // MARK: - Document Crop, Callout Numbering, Mutations & Hit-Testing

    func testCropRectNormalizationAndEffectiveRect() {
        let size = CGSize(width: 200, height: 100)
        var doc = AnnotationDocument(canvasSize: size)
        XCTAssertEqual(doc.effectiveRect, CGRect(x: 0, y: 0, width: 200, height: 100))

        // Out-of-bounds and reversed rect gets standardized & clamped
        doc.cropRect = CGRect(x: 50, y: 20, width: -80, height: 120)
        XCTAssertEqual(doc.cropRect, CGRect(x: 0, y: 20, width: 50, height: 80))
        XCTAssertEqual(doc.effectiveRect, CGRect(x: 0, y: 20, width: 50, height: 80))

        // Completely outside canvas collapses to nil
        doc.cropRect = CGRect(x: 300, y: 300, width: 40, height: 40)
        XCTAssertNil(doc.cropRect)
    }

    func testNextCalloutNumber() {
        var doc = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300))
        XCTAssertEqual(doc.nextCalloutNumber(), 1)

        let c1 = AnnotationItem(kind: .callout(anchor: CGPoint(x: 20, y: 20), labelOrigin: CGPoint(x: 50, y: 20), text: "First", number: 1))
        let c2 = AnnotationItem(kind: .callout(anchor: CGPoint(x: 80, y: 80), labelOrigin: CGPoint(x: 120, y: 80), text: "Third", number: 3))
        let cUnnumbered = AnnotationItem(kind: .callout(anchor: CGPoint(x: 10, y: 90), labelOrigin: CGPoint(x: 40, y: 90), text: "Note", number: nil))
        doc.items = [c1, c2, cUnnumbered]

        XCTAssertEqual(doc.nextCalloutNumber(), 4)
        let afterDelete = doc.removing(itemID: c2.id)
        XCTAssertEqual(afterDelete.nextCalloutNumber(), 2)
    }

    func testHitTestingAllAnnotationKinds() {
        let arrow = AnnotationItem(kind: .arrow(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 110, y: 10)), strokeWidth: 3)
        let freehand = AnnotationItem(kind: .freehand(points: [CGPoint(x: 10, y: 40), CGPoint(x: 60, y: 40), CGPoint(x: 60, y: 80)]), strokeWidth: 3)
        let highlighter = AnnotationItem(kind: .highlighter(points: [CGPoint(x: 10, y: 120), CGPoint(x: 100, y: 120)]), strokeWidth: 4)
        let rect = AnnotationItem(kind: .rectangle(rect: CGRect(x: 150, y: 10, width: 80, height: 60), cornerRadius: 6), strokeWidth: 3)
        let ellipse = AnnotationItem(kind: .ellipse(rect: CGRect(x: 150, y: 100, width: 100, height: 60)), strokeWidth: 2)
        let text = AnnotationItem(kind: .text(origin: CGPoint(x: 280, y: 10), text: "Hello", maxWidth: 160), fontSize: 16)
        let callout = AnnotationItem(kind: .callout(anchor: CGPoint(x: 300, y: 140), labelOrigin: CGPoint(x: 360, y: 180), text: "Check this", number: 1), fontSize: 15)
        let blur = AnnotationItem(kind: .blur(rect: CGRect(x: 10, y: 200, width: 80, height: 50), pixelScale: 10))
        let spotlight = AnnotationItem(kind: .spotlight(rect: CGRect(x: 120, y: 200, width: 80, height: 50), cornerRadius: 8))

        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 600, height: 400),
            items: [arrow, freehand, highlighter, rect, ellipse, text, callout, blur, spotlight]
        )

        // Arrow segment hit & miss
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 60, y: 14), tolerance: 8), arrow.id)
        XCTAssertNil(doc.hitTest(point: CGPoint(x: 60, y: 26), tolerance: 4))

        // Freehand polyline hit
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 60, y: 65), tolerance: 8), freehand.id)

        // Highlighter wide stroke hit
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 55, y: 127), tolerance: 4), highlighter.id)

        // Rectangle edge & interior hit
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 150, y: 40), tolerance: 6), rect.id)
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 190, y: 40), tolerance: 6), rect.id)

        // Ellipse interior hit, bounding-box corner miss
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 200, y: 130), tolerance: 4), ellipse.id)
        XCTAssertNil(doc.hitTest(point: CGPoint(x: 152, y: 102), tolerance: 2))

        // Text card hit
        let textBox = doc.boundingBox(of: text)
        XCTAssertGreaterThan(textBox.width, 30)
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: textBox.midX, y: textBox.midY), tolerance: 4), text.id)

        // Callout anchor pin hit & bubble hit
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 300, y: 140), tolerance: 4), callout.id)
        let bubble = try! XCTUnwrap(doc.calloutBubbleRect(for: callout))
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: bubble.midX, y: bubble.midY), tolerance: 4), callout.id)

        // Blur & Spotlight hit
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 50, y: 225), tolerance: 4), blur.id)
        XCTAssertEqual(doc.hitTest(point: CGPoint(x: 160, y: 225), tolerance: 4), spotlight.id)

        // Topmost z-order wins when overlapping
        let bottom = AnnotationItem(kind: .rectangle(rect: CGRect(x: 400, y: 300, width: 60, height: 60), cornerRadius: 0))
        let top = AnnotationItem(kind: .rectangle(rect: CGRect(x: 410, y: 310, width: 60, height: 60), cornerRadius: 0))
        let overlapDoc = AnnotationDocument(canvasSize: CGSize(width: 600, height: 400), items: [bottom, top])
        XCTAssertEqual(overlapDoc.hitTest(point: CGPoint(x: 430, y: 330)), top.id)
    }

    func testDocumentMutations() {
        let rect = AnnotationItem(kind: .rectangle(rect: CGRect(x: 10, y: 20, width: 50, height: 40), cornerRadius: 4))
        let arrow = AnnotationItem(kind: .arrow(start: CGPoint(x: 5, y: 5), end: CGPoint(x: 30, y: 40)))
        let text = AnnotationItem(kind: .text(origin: CGPoint(x: 100, y: 100), text: "Old", maxWidth: 200))
        let callout = AnnotationItem(kind: .callout(anchor: CGPoint(x: 20, y: 80), labelOrigin: CGPoint(x: 70, y: 90), text: "Voice", number: 1))

        var doc = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300), items: [rect, arrow, text, callout])

        doc = doc.translated(itemID: rect.id, by: CGSize(width: 15, height: -5))
        XCTAssertEqual(doc.boundingBox(of: doc.items[0]), CGRect(x: 25, y: 15, width: 50, height: 40))

        doc = doc.resized(itemID: rect.id, to: CGRect(x: 30, y: 20, width: 90, height: 70))
        XCTAssertEqual(doc.boundingBox(of: doc.items[0]), CGRect(x: 30, y: 20, width: 90, height: 70))

        doc = doc.updatedEndpoint(itemID: arrow.id, start: CGPoint(x: 12, y: 14), end: nil)
        XCTAssertEqual(doc.items[1].kind, .arrow(start: CGPoint(x: 12, y: 14), end: CGPoint(x: 30, y: 40)))

        doc = doc.updatedText(itemID: text.id, text: "Updated")
        XCTAssertEqual(doc.items[2].kind, .text(origin: CGPoint(x: 100, y: 100), text: "Updated", maxWidth: 200))

        doc = doc.updatedCallout(itemID: callout.id, anchor: CGPoint(x: 25, y: 85), labelOrigin: nil, text: "Edited")
        XCTAssertEqual(doc.items[3].kind, .callout(anchor: CGPoint(x: 25, y: 85), labelOrigin: CGPoint(x: 70, y: 90), text: "Edited", number: 1))

        doc = doc.removing(itemID: arrow.id)
        XCTAssertEqual(doc.items.count, 3)
        XCTAssertFalse(doc.items.contains { $0.id == arrow.id })
    }

    // MARK: - ScreenshotRenderer

    func testRenderScaleAndCropDimensions() throws {
        let base = try makeSolidImage(width: 400, height: 200, r: 40, g: 120, b: 220)
        var doc = AnnotationDocument(canvasSize: CGSize(width: 200, height: 100))

        let full = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 2))
        XCTAssertEqual(full.width, 400)
        XCTAssertEqual(full.height, 200)

        doc.cropRect = CGRect(x: 50, y: 25, width: 100, height: 50)
        let cropped = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 2))
        XCTAssertEqual(cropped.width, 200)
        XCTAssertEqual(cropped.height, 100)
    }

    func testRenderPreservesTopDownOrientationWithAndWithoutCrop() throws {
        // Top half pure red, bottom half pure blue (pixel height 100 -> logical height 50 @ 2x)
        let base = try makeSplitImage(width: 100, height: 100)
        var doc = AnnotationDocument(canvasSize: CGSize(width: 50, height: 50))

        let full = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 2))
        let topPixel = try pixelRGBA(in: full, x: 50, y: 10)
        let bottomPixel = try pixelRGBA(in: full, x: 50, y: 90)
        XCTAssertGreaterThan(topPixel.r, 230, "top half should remain red (not vertically flipped)")
        XCTAssertLessThan(topPixel.b, 20)
        XCTAssertGreaterThan(bottomPixel.b, 230, "bottom half should remain blue")
        XCTAssertLessThan(bottomPixel.r, 20)

        // Crop strictly inside bottom half (logical y: 30...50) -> entire output should be blue
        doc.cropRect = CGRect(x: 0, y: 30, width: 50, height: 20)
        let cropped = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 2))
        let croppedCenter = try pixelRGBA(in: cropped, x: 50, y: 20)
        XCTAssertGreaterThan(croppedCenter.b, 230)
        XCTAssertLessThan(croppedCenter.r, 20)
    }

    func testRenderSpotlightDimsOutsideAndPreservesInside() throws {
        let base = try makeSolidImage(width: 200, height: 200, r: 255, g: 255, b: 255)
        let spot1 = AnnotationItem(kind: .spotlight(rect: CGRect(x: 30, y: 30, width: 40, height: 40), cornerRadius: 4), color: .white)
        // Second overlapping spotlight verifies union stays bright instead of even-odd inverting
        let spot2 = AnnotationItem(kind: .spotlight(rect: CGRect(x: 50, y: 30, width: 40, height: 40), cornerRadius: 4), color: .white)
        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 100, height: 100),
            items: [spot1, spot2],
            spotlightDimOpacity: 0.6
        )

        let rendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 2))

        // Inside spotlight 1 (logical 40, 50 -> pixel 80, 100)
        let inside = try pixelRGBA(in: rendered, x: 80, y: 100)
        XCTAssertEqual(inside.r, 255)
        XCTAssertEqual(inside.g, 255)
        XCTAssertEqual(inside.b, 255)

        // Inside overlap of spotlight 1 & 2 (logical 60, 50 -> pixel 120, 100)
        let overlap = try pixelRGBA(in: rendered, x: 120, y: 100)
        XCTAssertEqual(overlap.r, 255)
        XCTAssertEqual(overlap.g, 255)
        XCTAssertEqual(overlap.b, 255)

        // Outside spotlights (logical 10, 10 -> pixel 20, 20): ~40% of 255 ≈ 102
        let outside = try pixelRGBA(in: rendered, x: 20, y: 20)
        XCTAssertLessThan(outside.r, 120)
        XCTAssertGreaterThan(outside.r, 85)
    }

    func testRenderBlurPixelatesInsideAndLeavesOutsideUntouched() throws {
        // 1px checkerboard at 1x scale (100x100)
        let base = try makeCheckerboardImage(width: 100, height: 100)
        let blurRect = CGRect(x: 20, y: 20, width: 40, height: 40)
        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 100, height: 100),
            items: [AnnotationItem(kind: .blur(rect: blurRect, pixelScale: 10))]
        )

        let rendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 1))

        // Outside blur rect: checkerboard must remain crisp black/white alternating
        let outA = try pixelRGBA(in: rendered, x: 5, y: 5)
        let outB = try pixelRGBA(in: rendered, x: 6, y: 5)
        XCTAssertEqual(outA.r, 255)
        XCTAssertEqual(outB.r, 0)

        // Inside blur rect: neighboring pixels within a 10px block should be identical & non-transparent
        var differences = 0
        for y in 25..<55 {
            for x in 25..<55 {
                let p = try pixelRGBA(in: rendered, x: x, y: y)
                XCTAssertEqual(p.a, 255, "clamped edges must prevent transparent bleed")
                let orig = try pixelRGBA(in: base, x: x, y: y)
                if abs(Int(p.r) - Int(orig.r)) > 10 {
                    differences += 1
                }
            }
        }
        XCTAssertGreaterThan(differences, 100, "CIPixellate should visibly alter checkerboard pixels inside blur rect")
    }

    func testRenderAllAnnotationKindsProducesValidPNG() throws {
        let base = try makeSolidImage(width: 800, height: 600, r: 245, g: 246, b: 250)
        let items: [AnnotationItem] = [
            AnnotationItem(kind: .blur(rect: CGRect(x: 10, y: 10, width: 60, height: 40), pixelScale: 8)),
            AnnotationItem(kind: .spotlight(rect: CGRect(x: 80, y: 20, width: 220, height: 180), cornerRadius: 10), color: .skyBlue),
            AnnotationItem(kind: .highlighter(points: [CGPoint(x: 90, y: 60), CGPoint(x: 200, y: 60), CGPoint(x: 240, y: 70)]), color: .highlighterYellow, strokeWidth: 4),
            AnnotationItem(kind: .rectangle(rect: CGRect(x: 95, y: 80, width: 80, height: 50), cornerRadius: 6), color: .coralRed, strokeWidth: 3),
            AnnotationItem(kind: .ellipse(rect: CGRect(x: 190, y: 80, width: 70, height: 50)), color: .emerald, strokeWidth: 3),
            AnnotationItem(kind: .freehand(points: [CGPoint(x: 95, y: 150), CGPoint(x: 130, y: 170), CGPoint(x: 170, y: 155)]), color: .violet, strokeWidth: 3),
            AnnotationItem(kind: .arrow(start: CGPoint(x: 200, y: 175), end: CGPoint(x: 270, y: 145)), color: .amber, strokeWidth: 4),
            AnnotationItem(kind: .text(origin: CGPoint(x: 20, y: 210), text: "Multi-line crisp annotation card that wraps cleanly", maxWidth: 160), color: .coralRed, fontSize: 15),
            AnnotationItem(kind: .text(origin: CGPoint(x: 200, y: 210), text: "", maxWidth: 120), color: .ink, fontSize: 14),
            AnnotationItem(kind: .callout(anchor: CGPoint(x: 135, y: 105), labelOrigin: CGPoint(x: 260, y: 215), text: "Click-to-speak callout with wrapped note", number: 1), color: .skyBlue, strokeWidth: 3, fontSize: 14),
            AnnotationItem(kind: .callout(anchor: CGPoint(x: 340, y: 40), labelOrigin: CGPoint(x: 300, y: 70), text: "", number: nil), color: .white, strokeWidth: 2, fontSize: 13)
        ]

        let doc = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300), items: items)
        let pngData = try XCTUnwrap(ScreenshotRenderer.renderPNG(baseImage: base, document: doc, scale: 2))

        // Verify PNG magic signature: 89 50 4E 47 0D 0A 1A 0A
        XCTAssertGreaterThan(pngData.count, 100)
        XCTAssertEqual(Array(pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Decode PNG back and verify dimensions
        let source = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 800)
        XCTAssertEqual(decoded.height, 600)
    }

    // MARK: - Synthetic CGImage Helpers

    private func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = a
        }
        return try imageFromRGBA(bytes: bytes, width: width, height: height)
    }

    private func makeSplitImage(width: Int, height: Int) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let isTop = y < height / 2
            for x in 0..<width {
                let offset = (y * width + x) * 4
                bytes[offset] = isTop ? 255 : 0
                bytes[offset + 1] = 0
                bytes[offset + 2] = isTop ? 0 : 255
                bytes[offset + 3] = 255
            }
        }
        return try imageFromRGBA(bytes: bytes, width: width, height: height)
    }

    private func makeCheckerboardImage(width: Int, height: Int) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = ((x + y) % 2 == 0) ? 255 : 0
                let offset = (y * width + x) * 4
                bytes[offset] = v
                bytes[offset + 1] = v
                bytes[offset + 2] = v
                bytes[offset + 3] = 255
            }
        }
        return try imageFromRGBA(bytes: bytes, width: width, height: height)
    }

    private func imageFromRGBA(bytes: [UInt8], width: Int, height: Int) throws -> CGImage {
        let data = Data(bytes)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func pixelRGBA(in image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: space,
            bitmapInfo: info
        ))
        // Draw full image offset so pixel (x, y) from top-left lands at (0, 0) of our 1x1 context
        let invertedY = image.height - 1 - y
        ctx.draw(image, in: CGRect(x: -x, y: -invertedY, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }
}
