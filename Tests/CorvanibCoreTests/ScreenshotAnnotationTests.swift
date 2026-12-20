import CoreGraphics
import CoreText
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
        XCTAssertEqual(doc.items[0].kind, .rectangle(rect: CGRect(x: 25, y: 15, width: 50, height: 40), cornerRadius: 4))
        // Default strokeWidth is 3 -> boundingBox expands by half-stroke (1.5) on each side.
        XCTAssertEqual(doc.boundingBox(of: doc.items[0]), CGRect(x: 23.5, y: 13.5, width: 53, height: 43))

        doc = doc.resized(itemID: rect.id, to: CGRect(x: 30, y: 20, width: 90, height: 70))
        XCTAssertEqual(doc.items[0].kind, .rectangle(rect: CGRect(x: 30, y: 20, width: 90, height: 70), cornerRadius: 4))
        XCTAssertEqual(doc.boundingBox(of: doc.items[0]), CGRect(x: 28.5, y: 18.5, width: 93, height: 73))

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
            AnnotationItem(kind: .callout(anchor: CGPoint(x: 135, y: 105), labelOrigin: CGPoint(x: 130, y: 215), text: "Click-to-speak callout with wrapped note", number: 1), color: .skyBlue, strokeWidth: 3, fontSize: 14),
            AnnotationItem(kind: .callout(anchor: CGPoint(x: 340, y: 40), labelOrigin: CGPoint(x: 300, y: 70), text: "", number: nil), color: .white, strokeWidth: 2, fontSize: 13)
        ]

        let doc = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300), items: items)
        XCTAssertFalse(doc.isExpanded, "all items fit inside base screenshot so canvas should remain exact size")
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

    // MARK: - Highlighter Visibility (Dark & Light Mode)

    func testRenderHighlighterVisibleOnDarkAndLightBackgrounds() throws {
        let stroke = AnnotationItem(
            kind: .highlighter(points: [CGPoint(x: 20, y: 50), CGPoint(x: 100, y: 50), CGPoint(x: 180, y: 50)]),
            color: .highlighterYellow,
            strokeWidth: 4
        )

        // 1. Dark-mode background: rgb(24, 24, 28)
        let darkBase = try makeSolidImage(width: 200, height: 100, r: 24, g: 24, b: 28)
        let darkDoc = AnnotationDocument(canvasSize: CGSize(width: 200, height: 100), items: [stroke])
        let darkRendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: darkBase, document: darkDoc, scale: 1))

        let darkOutside = try pixelRGBA(in: darkRendered, x: 100, y: 10)
        XCTAssertEqual(darkOutside.r, 24)
        XCTAssertEqual(darkOutside.g, 24)
        XCTAssertEqual(darkOutside.b, 28)

        let darkOnStroke = try pixelRGBA(in: darkRendered, x: 60, y: 50)
        let darkAtJoint = try pixelRGBA(in: darkRendered, x: 100, y: 50)
        // Normal-blended yellow at ~0.40 alpha over rgb(24,24,28) lifts R & G dramatically (~116, ~106, ~35).
        XCTAssertGreaterThan(darkOnStroke.r, 100, "highlighter must visibly brighten dark-mode pixels")
        XCTAssertGreaterThan(darkOnStroke.g, 90, "highlighter must preserve yellow-green warmth on dark mode")
        XCTAssertGreaterThan(Int(darkOnStroke.r) - Int(darkOnStroke.b), 50, "highlight should stay distinctly yellow on dark mode")
        // Multi-segment stroke rendered as a single path must not double-composite at interior joints.
        XCTAssertLessThanOrEqual(abs(Int(darkOnStroke.r) - Int(darkAtJoint.r)), 2)
        XCTAssertLessThanOrEqual(abs(Int(darkOnStroke.g) - Int(darkAtJoint.g)), 2)

        // 2. Light-mode background: rgb(250, 250, 250)
        let lightBase = try makeSolidImage(width: 200, height: 100, r: 250, g: 250, b: 250)
        let lightDoc = AnnotationDocument(canvasSize: CGSize(width: 200, height: 100), items: [stroke])
        let lightRendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: lightBase, document: lightDoc, scale: 1))

        let lightOutside = try pixelRGBA(in: lightRendered, x: 100, y: 10)
        XCTAssertEqual(lightOutside.r, 250)
        XCTAssertEqual(lightOutside.g, 250)
        XCTAssertEqual(lightOutside.b, 250)

        let lightOnStroke = try pixelRGBA(in: lightRendered, x: 100, y: 50)
        // Normal-blended yellow at ~0.40 alpha over rgb(250,250,250) tints cleanly (~252, ~242, ~168).
        XCTAssertGreaterThan(lightOnStroke.r, 240)
        XCTAssertGreaterThan(lightOnStroke.g, 225)
        XCTAssertLessThan(lightOnStroke.b, 190, "highlighter must visibly tint light-mode background yellow")
        XCTAssertGreaterThan(Int(lightOnStroke.r) - Int(lightOnStroke.b), 60)

        // 3. Respect lower explicit alpha while capping opaque colors at highlighterMaxOpacity
        let subtleStroke = AnnotationItem(
            kind: .highlighter(points: [CGPoint(x: 100, y: 50)]),
            color: AnnotationColor.highlighterYellow.withAlpha(0.18),
            strokeWidth: 4
        )
        let subtleDoc = AnnotationDocument(canvasSize: CGSize(width: 200, height: 100), items: [subtleStroke])
        let subtleRendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: darkBase, document: subtleDoc, scale: 1))
        let subtlePixel = try pixelRGBA(in: subtleRendered, x: 100, y: 50)
        XCTAssertGreaterThan(subtlePixel.r, 50)
        XCTAssertLessThan(subtlePixel.r, darkOnStroke.r, "lower color alpha should be respected")
    }

    // MARK: - Auto-Expanding Canvas Bounds & Rendering

    func testContentBoundsStaysFlushInsideAndExpandsOnlyCrossedEdges() {
        let baseSize = CGSize(width: 400, height: 300)
        let baseRect = CGRect(origin: .zero, size: baseSize)

        // Empty doc stays exact canvasSize
        let emptyDoc = AnnotationDocument(canvasSize: baseSize)
        XCTAssertEqual(emptyDoc.contentBounds, baseRect)
        XCTAssertEqual(emptyDoc.effectiveRect, baseRect)
        XCTAssertFalse(emptyDoc.isExpanded)

        // All-inside items stay exact canvasSize with zero added margin
        let insideItems: [AnnotationItem] = [
            AnnotationItem(kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 100, height: 60), cornerRadius: 4), strokeWidth: 4),
            AnnotationItem(kind: .arrow(start: CGPoint(x: 150, y: 50), end: CGPoint(x: 260, y: 80)), strokeWidth: 3),
            AnnotationItem(kind: .text(origin: CGPoint(x: 30, y: 120), text: "Inside", maxWidth: 120), fontSize: 14),
            AnnotationItem(kind: .callout(anchor: CGPoint(x: 200, y: 180), labelOrigin: CGPoint(x: 230, y: 200), text: "Note", number: 1), fontSize: 14)
        ]
        var doc = AnnotationDocument(canvasSize: baseSize, items: insideItems, autoExpandMargin: 24)
        XCTAssertEqual(doc.contentBounds, baseRect)
        XCTAssertEqual(doc.effectiveRect, baseRect)
        XCTAssertFalse(doc.isExpanded)

        // Move rectangle strictly past the LEFT edge via translated (no clamping!)
        let rectID = insideItems[0].id
        doc = doc.translated(itemID: rectID, by: CGSize(width: -80, height: 0))
        let movedRectBox = doc.boundingBox(of: doc.items[0])
        XCTAssertEqual(movedRectBox.minX, -62, accuracy: 0.01) // x=-60 minus half strokeWidth 2
        XCTAssertEqual(doc.contentBounds.minX, -86, accuracy: 0.01) // -62 - 24
        XCTAssertEqual(doc.contentBounds.minY, 0, accuracy: 0.01, "uncrossed top edge must stay flush")
        XCTAssertEqual(doc.contentBounds.maxX, 400, accuracy: 0.01, "uncrossed right edge must stay flush")
        XCTAssertEqual(doc.contentBounds.maxY, 300, accuracy: 0.01, "uncrossed bottom edge must stay flush")
        XCTAssertTrue(doc.isExpanded)
        XCTAssertEqual(doc.effectiveRect, doc.contentBounds)

        // Move arrow endpoint past the RIGHT edge via updatedEndpoint (no clamping!)
        let arrowID = insideItems[1].id
        doc = doc.updatedEndpoint(itemID: arrowID, end: CGPoint(x: 450, y: 80))
        XCTAssertEqual(doc.contentBounds.minX, -86, accuracy: 0.01)
        XCTAssertEqual(doc.contentBounds.minY, 0, accuracy: 0.01)
        XCTAssertEqual(doc.contentBounds.maxX, 474, accuracy: 0.01) // 450 + 24
        XCTAssertEqual(doc.contentBounds.maxY, 300, accuracy: 0.01)

        // Move text card above the TOP edge
        let textID = insideItems[2].id
        doc = doc.translated(itemID: textID, by: CGSize(width: 0, height: -155)) // origin.y = -35
        XCTAssertEqual(doc.contentBounds.minY, -59, accuracy: 0.01) // -35 - 24
        XCTAssertEqual(doc.contentBounds.maxY, 300, accuracy: 0.01)

        // Move callout bubble past the BOTTOM edge via updatedCallout (no clamping!)
        let calloutID = insideItems[3].id
        doc = doc.updatedCallout(itemID: calloutID, labelOrigin: CGPoint(x: 230, y: 315))
        let calloutBox = doc.boundingBox(of: doc.items[3])
        XCTAssertGreaterThan(calloutBox.maxY, 300)
        XCTAssertEqual(doc.contentBounds.maxY, calloutBox.maxY + 24, accuracy: 0.01)

        // Crop rect normalizes against expanded contentBounds, allowing crops in negative / expanded coordinates
        doc.cropRect = CGRect(x: -120, y: -10, width: 200, height: 150)
        XCTAssertEqual(doc.cropRect, CGRect(x: -86, y: -10, width: 166, height: 150))
        XCTAssertEqual(doc.effectiveRect, CGRect(x: -86, y: -10, width: 166, height: 150))
    }

    func testRenderExpandedCanvasDimensionsBackdropOffsetAndOutOfBoundsAnnotation() throws {
        // Logical 100x50 screenshot @ 2x = 200x100 bright blue image
        let base = try makeSolidImage(width: 200, height: 100, r: 30, g: 120, b: 230)
        let outRect = AnnotationItem(
            kind: .rectangle(rect: CGRect(x: -50, y: 10, width: 30, height: 30), cornerRadius: 0),
            color: .coralRed,
            strokeWidth: 4
        )
        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 100, height: 50),
            items: [outRect],
            autoExpandMargin: 20
        )

        // outRect box.minX = -50 - 2 = -52 -> expanded minX = -52 - 20 = -72; other edges stay flush
        XCTAssertEqual(doc.contentBounds, CGRect(x: -72, y: 0, width: 172, height: 50))
        XCTAssertEqual(doc.effectiveRect, doc.contentBounds)

        let pngData = try XCTUnwrap(ScreenshotRenderer.renderPNG(baseImage: base, document: doc, scale: 2))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let rendered = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        // Output PNG dimensions = effectiveRect.size * scale = 172*2 x 50*2 = 344 x 100
        XCTAssertEqual(rendered.width, 344)
        XCTAssertEqual(rendered.height, 100)

        // Margin pixel far from screenshot shadow & rect: logical (-66, 5) -> pixel (12, 10)
        // Default canvasBackdrop = (0.11, 0.11, 0.125) ≈ rgb(28, 28, 32)
        let marginPixel = try pixelRGBA(in: rendered, x: 12, y: 10)
        XCTAssertEqual(Int(marginPixel.r), 28, accuracy: 3)
        XCTAssertEqual(Int(marginPixel.g), 28, accuracy: 3)
        XCTAssertEqual(Int(marginPixel.b), 32, accuracy: 3)
        XCTAssertEqual(marginPixel.a, 255)

        // Base screenshot placed at exact offset: logical (0, 0) lands at pixel x = 72*2 = 144
        let baseCenter = try pixelRGBA(in: rendered, x: 144 + 100, y: 50)
        XCTAssertEqual(baseCenter.r, 30)
        XCTAssertEqual(baseCenter.g, 120)
        XCTAssertEqual(baseCenter.b, 230)

        let baseLeftEdge = try pixelRGBA(in: rendered, x: 144 + 2, y: 50)
        XCTAssertEqual(baseLeftEdge.r, 30)
        XCTAssertEqual(baseLeftEdge.g, 120)
        XCTAssertEqual(baseLeftEdge.b, 230)

        // Out-of-bounds coralRed rectangle stroke drawn cleanly in negative margin without clipping:
        // Left vertical edge at logical (-50, 25) -> pixel ((-50 - (-72)) * 2, 25 * 2) = (44, 50)
        let strokePixel = try pixelRGBA(in: rendered, x: 44, y: 50)
        XCTAssertGreaterThan(strokePixel.r, 220, "out-of-bounds coralRed stroke must render in expanded margin")
        XCTAssertLessThan(strokePixel.g, 90)
        XCTAssertLessThan(strokePixel.b, 95)
    }

    func testRenderPartialAndOutOfBoundsBlurAndSpotlightOnExpandedCanvas() throws {
        let base = try makeCheckerboardImage(width: 100, height: 100)
        let partialBlur = AnnotationItem(
            kind: .blur(rect: CGRect(x: -30, y: 20, width: 60, height: 40), pixelScale: 8)
        )
        let fullyOutsideBlur = AnnotationItem(
            kind: .blur(rect: CGRect(x: 130, y: 20, width: 30, height: 30), pixelScale: 8)
        )
        let nanBlur = AnnotationItem(
            kind: .blur(rect: CGRect(x: CGFloat.nan, y: 0, width: 20, height: 20), pixelScale: 8)
        )
        let crossingSpotlight = AnnotationItem(
            kind: .spotlight(rect: CGRect(x: 30, y: 70, width: 40, height: 60), cornerRadius: 6),
            color: .skyBlue,
            strokeWidth: 2
        )

        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 100, height: 100),
            items: [partialBlur, fullyOutsideBlur, nanBlur, crossingSpotlight],
            spotlightDimOpacity: 0.6,
            autoExpandMargin: 20,
            expandedBackgroundColor: AnnotationColor(red: 0.4, green: 0.4, blue: 0.5, alpha: 1.0)
        )

        let rendered = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: doc, scale: 1))
        let eff = doc.effectiveRect
        XCTAssertEqual(rendered.width, Int(eff.width.rounded()))
        XCTAssertEqual(rendered.height, Int(eff.height.rounded()))
        XCTAssertLessThan(eff.minX, 0)
        XCTAssertGreaterThan(eff.maxX, 100)
        XCTAssertGreaterThan(eff.maxY, 100)

        // Expanded margin OUTSIDE spotlight should be dimmed by spotlight scrim (~40% of 0.4*255 ≈ 41)
        let outsideMarginX = Int((-42 - eff.minX).rounded())
        let outsideMarginY = Int((10 - eff.minY).rounded())
        let dimmedMargin = try pixelRGBA(in: rendered, x: outsideMarginX, y: outsideMarginY)
        XCTAssertLessThan(dimmedMargin.r, 55, "spotlight dim scrim must extend smoothly over expanded margins")
        XCTAssertGreaterThan(dimmedMargin.r, 25)

        // Expanded margin INSIDE crossing spotlight (logical 50, 120) stays bright undimmed backdrop (~102, 102, 128)
        let insideSpotMarginX = Int((50 - eff.minX).rounded())
        let insideSpotMarginY = Int((120 - eff.minY).rounded())
        let brightMargin = try pixelRGBA(in: rendered, x: insideSpotMarginX, y: insideSpotMarginY)
        XCTAssertGreaterThan(brightMargin.b, 110, "spotlight cutout must keep expanded margin undimmed inside spotlight")
        XCTAssertGreaterThan(brightMargin.r, dimmedMargin.r + 35)

        // Outside half of partial blur (logical -15, 40) must NOT leak checkerboard pixels onto the margin
        let blurOutsideX = Int((-15 - eff.minX).rounded())
        let blurOutsideY = Int((40 - eff.minY).rounded())
        let outsideBlurPixel = try pixelRGBA(in: rendered, x: blurOutsideX, y: blurOutsideY)
        XCTAssertLessThan(outsideBlurPixel.r, 60, "partial blur must be clipped to base screenshot bounds")
    }

    // MARK: - AnnotationFont & Typography Styling

    func testAnnotationFontCasesConstantsAndCoreTextResolution() throws {
        XCTAssertEqual(AnnotationFont.allCases, [.system, .rounded, .serif, .mono, .handwritten])
        XCTAssertEqual(AnnotationFont.allCases.map(\.displayName), ["System", "Rounded", "Serif", "Mono", "Handwritten"])
        XCTAssertEqual(AnnotationFont.fontSizePresets, [12, 14, 16, 20, 24, 32])
        XCTAssertEqual(AnnotationFont.defaultFontSize, 15)
        XCTAssertEqual(AnnotationFont.minFontSize, 10)
        XCTAssertEqual(AnnotationFont.maxFontSize, 64)
        XCTAssertEqual(AnnotationFont.clampedFontSize(4), 10)
        XCTAssertEqual(AnnotationFont.clampedFontSize(120), 64)
        XCTAssertEqual(AnnotationFont.clampedFontSize(.nan), 15)

        var resolvedPostScriptNames: Set<String> = []
        for font in AnnotationFont.allCases {
            XCTAssertEqual(font.id, font.rawValue)

            // Codable round-trip
            let data = try JSONEncoder().encode(font)
            let decoded = try JSONDecoder().decode(AnnotationFont.self, from: data)
            XCTAssertEqual(decoded, font)

            // Regular and bold CTFont resolution
            let regular = AnnotationFont.makeCTFont(font: font, size: 18, bold: false)
            let bold = AnnotationFont.makeCTFont(font: font, size: 18, bold: true)
            XCTAssertEqual(CTFontGetSize(regular), 18, accuracy: 0.01)
            XCTAssertEqual(CTFontGetSize(bold), 18, accuracy: 0.01)

            let regularName = CTFontCopyPostScriptName(regular) as String
            let boldName = CTFontCopyPostScriptName(bold) as String
            XCTAssertFalse(regularName.isEmpty)
            XCTAssertFalse(boldName.isEmpty)
            resolvedPostScriptNames.insert(regularName)

            XCTAssertTrue(
                CTFontGetSymbolicTraits(bold).contains(.boldTrait),
                "bold variant of \(font) (\(boldName)) must carry bold symbolic trait"
            )
            if font == .mono {
                XCTAssertTrue(
                    CTFontGetSymbolicTraits(regular).contains(.monoSpaceTrait),
                    "mono font (\(regularName)) must carry monospace trait"
                )
            }
        }
        XCTAssertEqual(resolvedPostScriptNames.count, AnnotationFont.allCases.count, "each AnnotationFont should resolve to a distinct typeface")
    }

    func testUpdatedStyleClampsFontSizeAndUpdatesBounds() throws {
        let textItem = AnnotationItem(
            kind: .text(origin: CGPoint(x: 20, y: 20), text: "Quick annotation", maxWidth: 400),
            color: .coralRed,
            fontSize: 12,
            font: .system
        )
        let calloutItem = AnnotationItem(
            kind: .callout(anchor: CGPoint(x: 40, y: 120), labelOrigin: CGPoint(x: 90, y: 140), text: "Callout note", number: 1),
            color: .skyBlue,
            fontSize: 12,
            font: .system
        )
        var doc = AnnotationDocument(canvasSize: CGSize(width: 600, height: 400), items: [textItem, calloutItem])

        let smallTextBox = doc.boundingBox(of: doc.items[0])
        let smallCalloutBubble = try XCTUnwrap(doc.calloutBubbleRect(for: doc.items[1]))

        // Update to 32pt + serif font
        doc = doc.updatedStyle(itemID: textItem.id, font: .serif, fontSize: 32)
        doc = doc.updatedStyle(itemID: calloutItem.id, font: .mono, fontSize: 32)
        XCTAssertEqual(doc.items[0].font, .serif)
        XCTAssertEqual(doc.items[0].fontSize, 32)
        XCTAssertEqual(doc.items[1].font, .mono)
        XCTAssertEqual(doc.items[1].fontSize, 32)

        let largeTextBox = doc.boundingBox(of: doc.items[0])
        let largeCalloutBubble = try XCTUnwrap(doc.calloutBubbleRect(for: doc.items[1]))
        XCTAssertGreaterThan(largeTextBox.height, smallTextBox.height * 1.8)
        XCTAssertGreaterThan(largeTextBox.width, smallTextBox.width * 1.5)
        XCTAssertGreaterThan(largeCalloutBubble.height, smallCalloutBubble.height * 1.8)

        // Clamping bounds (10...64) and partial updates (nil preserves existing field)
        let tooSmall = doc.updatedStyle(itemID: textItem.id, font: nil, fontSize: 3)
        XCTAssertEqual(tooSmall.items[0].font, .serif)
        XCTAssertEqual(tooSmall.items[0].fontSize, AnnotationFont.minFontSize)

        let tooLarge = doc.updatedStyle(itemID: textItem.id, font: .handwritten, fontSize: 200)
        XCTAssertEqual(tooLarge.items[0].font, .handwritten)
        XCTAssertEqual(tooLarge.items[0].fontSize, AnnotationFont.maxFontSize)

        let fontOnly = tooLarge.updatedStyle(itemID: textItem.id, font: .rounded)
        XCTAssertEqual(fontOnly.items[0].font, .rounded)
        XCTAssertEqual(fontOnly.items[0].fontSize, AnnotationFont.maxFontSize)
    }

    // MARK: - Multi-Line Text Measurement & Rendering

    func testMultiLineTextMeasurementIncludingTrailingAndBlankLines() throws {
        let origin = CGPoint(x: 20, y: 20)
        let single = AnnotationItem(kind: .text(origin: origin, text: "Line 1", maxWidth: 260), fontSize: 15)
        let trailing = AnnotationItem(kind: .text(origin: origin, text: "Line 1\n", maxWidth: 260), fontSize: 15)
        let doubleTrailing = AnnotationItem(kind: .text(origin: origin, text: "Line 1\n\n", maxWidth: 260), fontSize: 15)
        let threeLines = AnnotationItem(kind: .text(origin: origin, text: "Line 1\nLine 2\nLine 3", maxWidth: 260), fontSize: 15)
        let blankMiddle = AnnotationItem(kind: .text(origin: origin, text: "A\n\nB", maxWidth: 260), fontSize: 15)
        let twoLines = AnnotationItem(kind: .text(origin: origin, text: "A\nB", maxWidth: 260), fontSize: 15)

        let doc = AnnotationDocument(
            canvasSize: CGSize(width: 400, height: 300),
            items: [single, trailing, doubleTrailing, threeLines, blankMiddle, twoLines]
        )

        let singleBox = doc.boundingBox(of: single)
        let trailingBox = doc.boundingBox(of: trailing)
        let doubleTrailingBox = doc.boundingBox(of: doubleTrailing)
        let threeLinesBox = doc.boundingBox(of: threeLines)
        let blankMiddleBox = doc.boundingBox(of: blankMiddle)
        let twoLinesBox = doc.boundingBox(of: twoLines)

        XCTAssertGreaterThan(trailingBox.height, singleBox.height + 10, "trailing newline must reserve height for a second line")
        XCTAssertEqual(trailingBox.width, singleBox.width, accuracy: 0.01, "trailing newline must not inflate width")
        XCTAssertGreaterThan(doubleTrailingBox.height, trailingBox.height + 10)
        XCTAssertGreaterThan(threeLinesBox.height, singleBox.height * 2, "3-line text must be strictly taller than single-line text")
        XCTAssertGreaterThan(blankMiddleBox.height, twoLinesBox.height + 10, "blank middle line must add full line height")

        // Callout multi-line bubble should also grow cleanly
        let singleCallout = AnnotationItem(kind: .callout(anchor: CGPoint(x: 10, y: 10), labelOrigin: CGPoint(x: 40, y: 20), text: "Line 1", number: 1), fontSize: 15)
        let multiCallout = AnnotationItem(kind: .callout(anchor: CGPoint(x: 10, y: 10), labelOrigin: CGPoint(x: 40, y: 20), text: "Line 1\nLine 2\nLine 3", number: 2), fontSize: 15)
        let singleBubble = try XCTUnwrap(doc.calloutBubbleRect(for: singleCallout))
        let multiBubble = try XCTUnwrap(doc.calloutBubbleRect(for: multiCallout))
        XCTAssertGreaterThan(multiBubble.height, singleBubble.height * 2)

        // Verify zero CoreText clipping across every font, size, and multi-line edge case
        let edgeTexts = ["Line 1\nLine 2\nLine 3", "A\n\nB", "Hello\n"]
        for font in AnnotationFont.allCases {
            for fontSize in [CGFloat(12), CGFloat(15), CGFloat(32)] {
                for sample in edgeTexts {
                    let card = AnnotationTextMetrics.textCardRect(
                        origin: .zero,
                        text: sample,
                        maxWidth: 220,
                        font: font,
                        fontSize: fontSize
                    )
                    let pad = AnnotationTextMetrics.textPadding(fontSize: fontSize)
                    let textRect = card.insetBy(dx: pad.horizontal, dy: pad.vertical)
                    let attr = AnnotationTextMetrics.attributedString(
                        AnnotationTextMetrics.normalizedForMeasurement(sample),
                        font: font,
                        fontSize: fontSize,
                        color: AnnotationColor.white.cgColor
                    )
                    let framesetter = CTFramesetterCreateWithAttributedString(attr)
                    let frame = CTFramesetterCreateFrame(
                        framesetter,
                        CFRange(location: 0, length: 0),
                        CGPath(rect: CGRect(origin: .zero, size: textRect.size), transform: nil),
                        nil
                    )
                    let visible = CTFrameGetVisibleStringRange(frame)
                    XCTAssertEqual(
                        visible.length,
                        attr.length,
                        "font \(font) @ \(fontSize)pt clipped \(sample.debugDescription)"
                    )
                }
            }
        }
    }

    func testRenderMultiLineTextAndAllFontsProducesValidPNG() throws {
        // White text on dark ink card makes glyph ink pixels trivial to verify against card background.
        let base = try makeSolidImage(width: 400, height: 300, r: 240, g: 240, b: 245)
        let blankMiddleItem = AnnotationItem(
            kind: .text(origin: CGPoint(x: 20, y: 20), text: "MMMM\n\nMMMM", maxWidth: 220),
            color: .ink,
            fontSize: 20,
            font: .mono
        )
        let blankDoc = AnnotationDocument(canvasSize: CGSize(width: 400, height: 300), items: [blankMiddleItem])
        let renderedBlank = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: blankDoc, scale: 1))
        let cardBox = blankDoc.boundingBox(of: blankMiddleItem)
        let pad = AnnotationTextMetrics.textPadding(fontSize: blankMiddleItem.fontSize)
        let inner = cardBox.insetBy(dx: pad.horizontal, dy: pad.vertical)

        // Split inner text area into 3 horizontal bands: top ("MMMM"), middle (blank), bottom ("MMMM").
        func countBrightInkPixels(in rect: CGRect) throws -> Int {
            let minX = max(0, Int(rect.minX.rounded(.up)))
            let maxX = min(renderedBlank.width, Int(rect.maxX.rounded(.down)))
            let minY = max(0, Int(rect.minY.rounded(.up)))
            let maxY = min(renderedBlank.height, Int(rect.maxY.rounded(.down)))
            var count = 0
            for y in minY..<maxY {
                for x in minX..<maxX {
                    let p = try pixelRGBA(in: renderedBlank, x: x, y: y)
                    if p.r > 180 && p.g > 180 && p.b > 180 {
                        count += 1
                    }
                }
            }
            return count
        }

        let bandH = inner.height / 3.0
        let topBand = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: bandH)
        let midBand = CGRect(x: inner.minX, y: inner.minY + bandH + 2, width: inner.width, height: max(2, bandH - 4))
        let botBand = CGRect(x: inner.minX, y: inner.minY + bandH * 2, width: inner.width, height: bandH)

        XCTAssertGreaterThan(try countBrightInkPixels(in: topBand), 20, "top line must render visible bright glyphs")
        XCTAssertEqual(try countBrightInkPixels(in: midBand), 0, "blank middle line must remain empty card background")
        XCTAssertGreaterThan(try countBrightInkPixels(in: botBand), 20, "bottom line must render visible bright glyphs without clipping")

        // Render every AnnotationFont.allCases with multi-line text cards and callouts to valid PNG bytes
        var items: [AnnotationItem] = []
        for (index, font) in AnnotationFont.allCases.enumerated() {
            let y = CGFloat(15 + index * 95)
            items.append(
                AnnotationItem(
                    kind: .text(origin: CGPoint(x: 20, y: y), text: "\(font.displayName)\nLine 2\nLine 3", maxWidth: 200),
                    color: .coralRed,
                    fontSize: index.isMultiple(of: 2) ? 14 : 20,
                    font: font
                )
            )
            items.append(
                AnnotationItem(
                    kind: .callout(
                        anchor: CGPoint(x: 260, y: y + 18),
                        labelOrigin: CGPoint(x: 300, y: y),
                        text: "\(font.displayName)\n\nCallout",
                        number: index + 1
                    ),
                    color: .skyBlue,
                    fontSize: index == 0 ? 12 : 18,
                    font: font
                )
            )
        }

        let allFontsBase = try makeSolidImage(width: 1200, height: 1080, r: 245, g: 246, b: 250)
        let allFontsDoc = AnnotationDocument(canvasSize: CGSize(width: 600, height: 540), items: items)
        let pngData = try XCTUnwrap(ScreenshotRenderer.renderPNG(baseImage: allFontsBase, document: allFontsDoc, scale: 2))

        XCTAssertGreaterThan(pngData.count, 500)
        XCTAssertEqual(Array(pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertGreaterThanOrEqual(decoded.width, 1200)
        XCTAssertGreaterThanOrEqual(decoded.height, 1080)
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

    // MARK: - Frozen Display Snapshot Cropping

    func testDisplaySnapshotPixelCropRectPrimaryRetinaAndSecondaryDisplay() {
        // Primary display: 1440x900 @ 2x (2880x1800 px)
        let primaryFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // Top-left 100x100 in AppKit coords (y = 800..900) maps to top-left (0, 0, 200, 200) pixels
        let topLeft = ScreenshotRenderer.displaySnapshotPixelCropRect(
            appKitSelectionRect: CGRect(x: 0, y: 800, width: 100, height: 100),
            displayFrame: primaryFrame,
            primaryScreenHeight: 900,
            imageWidth: 2880,
            imageHeight: 1800
        )
        XCTAssertEqual(topLeft, CGRect(x: 0, y: 0, width: 200, height: 200))

        // Bottom-right 100x100 in AppKit coords (y = 0..100) maps to bottom-right (2680, 1600, 200, 200) pixels
        let bottomRight = ScreenshotRenderer.displaySnapshotPixelCropRect(
            appKitSelectionRect: CGRect(x: 1340, y: 0, width: 100, height: 100),
            displayFrame: primaryFrame,
            primaryScreenHeight: 900,
            imageWidth: 2880,
            imageHeight: 1800
        )
        XCTAssertEqual(bottomRight, CGRect(x: 2680, y: 1600, width: 200, height: 200))

        // Secondary 1x display positioned to the left and slightly above the primary display:
        // CG global frame (-1920, -180, 1920, 1080) <-> AppKit frame (-1920, 0, 1920, 1080)
        let secondaryFrame = CGRect(x: -1920, y: -180, width: 1920, height: 1080)
        let secondaryTopLeft = ScreenshotRenderer.displaySnapshotPixelCropRect(
            appKitSelectionRect: CGRect(x: -1920, y: 930, width: 200, height: 150),
            displayFrame: secondaryFrame,
            primaryScreenHeight: 900,
            imageWidth: 1920,
            imageHeight: 1080
        )
        XCTAssertEqual(secondaryTopLeft, CGRect(x: 0, y: 0, width: 200, height: 150))

        // Selection completely outside the display returns nil
        let disjoint = ScreenshotRenderer.displaySnapshotPixelCropRect(
            appKitSelectionRect: CGRect(x: 500, y: 200, width: 100, height: 100),
            displayFrame: secondaryFrame,
            primaryScreenHeight: 900,
            imageWidth: 1920,
            imageHeight: 1080
        )
        XCTAssertNil(disjoint)
    }

    func testCropDisplaySnapshotPreservesExactQuadrantPixels() throws {
        // 40x20 pixel image representing a 20x10 logical display @ 2x:
        // Top-left quadrant = red, top-right = green, bottom-left = blue, bottom-right = yellow.
        let width = 40
        let height = 20
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let isRight = x >= width / 2
                let isBottom = y >= height / 2
                switch (isBottom, isRight) {
                case (false, false): // top-left: red
                    bytes[offset] = 255; bytes[offset + 1] = 0; bytes[offset + 2] = 0; bytes[offset + 3] = 255
                case (false, true):  // top-right: green
                    bytes[offset] = 0; bytes[offset + 1] = 255; bytes[offset + 2] = 0; bytes[offset + 3] = 255
                case (true, false):  // bottom-left: blue
                    bytes[offset] = 0; bytes[offset + 1] = 0; bytes[offset + 2] = 255; bytes[offset + 3] = 255
                case (true, true):   // bottom-right: yellow
                    bytes[offset] = 255; bytes[offset + 1] = 255; bytes[offset + 2] = 0; bytes[offset + 3] = 255
                }
            }
        }
        let snapshot = try imageFromRGBA(bytes: bytes, width: width, height: height)
        let displayFrame = CGRect(x: 0, y: 0, width: 20, height: 10)

        // Select top-right quadrant in AppKit coordinates (x: 10..20, y: 5..10)
        let croppedTopRight = try XCTUnwrap(
            ScreenshotRenderer.cropDisplaySnapshot(
                snapshot,
                appKitSelectionRect: CGRect(x: 10, y: 5, width: 10, height: 5),
                displayFrame: displayFrame,
                primaryScreenHeight: 10
            )
        )
        XCTAssertEqual(croppedTopRight.width, 20)
        XCTAssertEqual(croppedTopRight.height, 10)
        let topRightPixel = try pixelRGBA(in: croppedTopRight, x: 5, y: 5)
        XCTAssertEqual(topRightPixel.r, 0)
        XCTAssertEqual(topRightPixel.g, 255)
        XCTAssertEqual(topRightPixel.b, 0)

        // Select bottom-left quadrant in AppKit coordinates (x: 0..10, y: 0..5)
        let croppedBottomLeft = try XCTUnwrap(
            ScreenshotRenderer.cropDisplaySnapshot(
                snapshot,
                appKitSelectionRect: CGRect(x: 0, y: 0, width: 10, height: 5),
                displayFrame: displayFrame,
                primaryScreenHeight: 10
            )
        )
        XCTAssertEqual(croppedBottomLeft.width, 20)
        XCTAssertEqual(croppedBottomLeft.height, 10)
        let bottomLeftPixel = try pixelRGBA(in: croppedBottomLeft, x: 5, y: 5)
        XCTAssertEqual(bottomLeftPixel.r, 0)
        XCTAssertEqual(bottomLeftPixel.g, 0)
        XCTAssertEqual(bottomLeftPixel.b, 255)
    }

    // MARK: - Retina DPI Metadata & Crisp Pixel Preservation

    func testEncodePNGEmbedsRetinaDPIMetadataAndPHYsChunk() throws {
        let base = try makeSolidImage(width: 200, height: 100, r: 20, g: 24, b: 30)

        for (scale, expectedDPI, expectedPPM) in [(CGFloat(1), 72.0, 2835), (CGFloat(2), 144.0, 5669), (CGFloat(3), 216.0, 8504)] {
            let png = try XCTUnwrap(ScreenshotRenderer.encodePNG(base, scale: scale))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let dpiW = try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double)
            let dpiH = try XCTUnwrap(props[kCGImagePropertyDPIHeight] as? Double)
            XCTAssertEqual(dpiW, expectedDPI, accuracy: 0.5, "scale \(scale)x should embed \(expectedDPI) DPI width")
            XCTAssertEqual(dpiH, expectedDPI, accuracy: 0.5, "scale \(scale)x should embed \(expectedDPI) DPI height")

            let pngProps = try XCTUnwrap(props[kCGImagePropertyPNGDictionary] as? [CFString: Any])
            let ppmX = try XCTUnwrap(pngProps[kCGImagePropertyPNGXPixelsPerMeter] as? Int)
            let ppmY = try XCTUnwrap(pngProps[kCGImagePropertyPNGYPixelsPerMeter] as? Int)
            XCTAssertEqual(ppmX, expectedPPM)
            XCTAssertEqual(ppmY, expectedPPM)
        }

        // renderPNG must propagate scale into PNG DPI metadata as well
        let doc = AnnotationDocument(canvasSize: CGSize(width: 100, height: 50))
        let renderedPNG = try XCTUnwrap(ScreenshotRenderer.renderPNG(baseImage: base, document: doc, scale: 2))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(renderedPNG as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double), 144.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(props[kCGImagePropertyDPIHeight] as? Double), 144.0, accuracy: 0.5)
    }

    func testRenderPreservesCrispPixelsOnFractionalCropAndExpandedCanvas() throws {
        // 1px alternating black/white checkerboard at 2x (100x100 px = 50x50 pt):
        // any fractional-pixel resampling blurs 0/255 into mid-grays.
        let base = try makeCheckerboardImage(width: 100, height: 100)

        // 1. Fractional crop origin (5.3, 7.7 pt -> 10.6, 15.4 px before snapping)
        var croppedDoc = AnnotationDocument(canvasSize: CGSize(width: 50, height: 50))
        croppedDoc.cropRect = CGRect(x: 5.3, y: 7.7, width: 20, height: 20)
        let cropped = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: croppedDoc, scale: 2))
        for y in 4..<36 {
            for x in 4..<36 {
                let p = try pixelRGBA(in: cropped, x: x, y: y)
                XCTAssertTrue(
                    p.r == 0 || p.r == 255,
                    "fractional crop must not resample checkerboard pixel (\(x),\(y)) to gray \(p.r)"
                )
            }
        }

        // 2. Expanded canvas whose origin lands on a fractional pixel
        let outRect = AnnotationItem(
            kind: .rectangle(rect: CGRect(x: -12.3, y: 5, width: 8, height: 8), cornerRadius: 0),
            color: .coralRed,
            strokeWidth: 2
        )
        let expandedDoc = AnnotationDocument(
            canvasSize: CGSize(width: 50, height: 50),
            items: [outRect],
            autoExpandMargin: 10
        )
        let expanded = try XCTUnwrap(ScreenshotRenderer.render(baseImage: base, document: expandedDoc, scale: 2))
        let baseStartX = Int((-expandedDoc.effectiveRect.minX * 2).rounded())
        for y in 10..<90 {
            for x in (baseStartX + 10)..<(baseStartX + 90) {
                let p = try pixelRGBA(in: expanded, x: x, y: y)
                XCTAssertTrue(
                    p.r == 0 || p.r == 255,
                    "expanded canvas must keep base screenshot pixel (\(x),\(y)) razor-sharp, got \(p.r)"
                )
            }
        }
    }
}
