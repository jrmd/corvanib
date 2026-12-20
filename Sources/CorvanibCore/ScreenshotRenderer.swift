import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure CoreGraphics / CoreImage / CoreText renderer that flattens an `AnnotationDocument`
/// onto a base screenshot at native resolution.
public enum ScreenshotRenderer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Renders `document` over `baseImage` at `scale` pixels per logical point.
    ///
    /// Output pixel dimensions are `document.effectiveRect.size * scale`.
    public static func render(
        baseImage: CGImage,
        document: AnnotationDocument,
        scale: CGFloat
    ) -> CGImage? {
        let effectiveRect = document.effectiveRect
        guard effectiveRect.width > 0, effectiveRect.height > 0, scale > 0 else { return nil }

        let pixelWidth = max(1, Int((effectiveRect.width * scale).rounded()))
        let pixelHeight = max(1, Int((effectiveRect.height * scale).rounded()))

        let baseRect = document.baseRect
        let extendsOutsideBase =
            effectiveRect.minX < baseRect.minX ||
            effectiveRect.minY < baseRect.minY ||
            effectiveRect.maxX > baseRect.maxX ||
            effectiveRect.maxY > baseRect.maxY

        // Fast-path: unannotated, uncropped screenshot at matching pixel dimensions needs no full-res copy.
        if document.items.isEmpty,
           !extendsOutsideBase,
           document.cropRect == nil,
           baseImage.width == pixelWidth,
           baseImage.height == pixelHeight {
            return baseImage
        }

        guard let ctx = makeBitmapContext(
            width: pixelWidth,
            height: pixelHeight,
            preferredColorSpace: baseImage.colorSpace
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high

        // Snap origin to the output pixel grid so crops and expanded canvases never shift
        // the base screenshot onto fractional device pixels (which softens text via resampling).
        let alignedOriginX = (effectiveRect.origin.x * scale).rounded() / scale
        let alignedOriginY = (effectiveRect.origin.y * scale).rounded() / scale

        // Map top-left logical document space (cropped/expanded to `effectiveRect`) into CG's bottom-left bitmap.
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -alignedOriginX, y: -alignedOriginY)

        // 0. Expanded studio backdrop + subtle drop shadow & hairline border behind the screenshot
        if extendsOutsideBase {
            drawExpandedBackdrop(
                effectiveRect: effectiveRect,
                baseRect: baseRect,
                backgroundColor: document.expandedBackgroundColor,
                scale: scale,
                context: ctx
            )
        }

        // 1. Base screenshot
        drawUprightImage(baseImage, in: baseRect, scale: scale, context: ctx)

        // 2. Blur / pixelate redaction rects
        drawBlurs(baseImage: baseImage, document: document, context: ctx)

        // 3. Spotlight dim overlay + crisp highlight rings
        drawSpotlights(document: document, context: ctx)

        // 4. Translucent highlighters
        for item in document.items {
            if case .highlighter(let points) = item.kind {
                drawHighlighter(points: points, item: item, context: ctx)
            }
        }

        // 5. Shapes & freehand strokes
        for item in document.items {
            switch item.kind {
            case .rectangle(let rect, let cornerRadius):
                drawRectangle(rect: rect, cornerRadius: cornerRadius, item: item, context: ctx)
            case .ellipse(let rect):
                drawEllipse(rect: rect, item: item, context: ctx)
            case .freehand(let points):
                drawFreehand(points: points, item: item, context: ctx)
            case .arrow(let start, let end):
                drawArrow(start: start, end: end, item: item, context: ctx)
            case .highlighter, .text, .callout, .blur, .spotlight:
                break
            }
        }

        // 6. Text cards & voice callouts
        for item in document.items {
            switch item.kind {
            case .text(let origin, let text, let maxWidth):
                drawTextCard(origin: origin, text: text, maxWidth: maxWidth, item: item, scale: scale, context: ctx)
            case .callout(let anchor, let labelOrigin, let text, let number):
                drawCallout(anchor: anchor, labelOrigin: labelOrigin, text: text, number: number, item: item, scale: scale, context: ctx)
            case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .blur, .spotlight:
                break
            }
        }

        return ctx.makeImage()
    }

    /// Encodes `image` as PNG with DPI / `pHYs` metadata for `scale` (e.g. 144 DPI at 2x)
    /// so macOS apps display Retina screenshots at crisp 1x logical size instead of stretching 2x.
    public static func encodePNG(_ image: CGImage, scale: CGFloat = 1) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let effectiveScale = (scale.isFinite && scale > 0) ? scale : 1
        let dpi = 72.0 * effectiveScale
        let pixelsPerMeter = Int((dpi / 0.0254).rounded())
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGXPixelsPerMeter: pixelsPerMeter,
                kCGImagePropertyPNGYPixelsPerMeter: pixelsPerMeter,
            ]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    public static func renderPNG(
        baseImage: CGImage,
        document: AnnotationDocument,
        scale: CGFloat
    ) -> Data? {
        guard let rendered = render(baseImage: baseImage, document: document, scale: scale) else { return nil }
        return encodePNG(rendered, scale: scale)
    }

    // MARK: - Bitmap & coordinate helpers

    private static func makeBitmapContext(
        width: Int,
        height: Int,
        preferredColorSpace: CGColorSpace?
    ) -> CGContext? {
        // Native Apple Silicon / ScreenCaptureKit / Metal BGRA8888 layout avoids swizzle copies on draw and upload.
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let primarySpace: CGColorSpace = {
            if let preferredColorSpace, preferredColorSpace.model == .rgb {
                return preferredColorSpace
            }
            return srgb
        }()
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: primarySpace,
            bitmapInfo: bitmapInfo
        ) {
            return ctx
        }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: bitmapInfo
        )
    }

    /// Draws `image` right-side up inside our Y-flipped top-left coordinate system.
    /// `CGContext.draw` always places row 0 at `rect.maxY`, so we locally unflip around `rect`.
    private static func drawUprightImage(
        _ image: CGImage,
        in rect: CGRect,
        scale: CGFloat? = nil,
        context ctx: CGContext
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        var drawSize = rect.size
        if let scale,
           abs(rect.width * scale - CGFloat(image.width)) < 0.5,
           abs(rect.height * scale - CGFloat(image.height)) < 0.5 {
            drawSize = CGSize(
                width: CGFloat(image.width) / scale,
                height: CGFloat(image.height) / scale
            )
            ctx.interpolationQuality = .none
        }
        ctx.draw(image, in: CGRect(origin: .zero, size: drawSize))
        ctx.restoreGState()
    }

    private static func clampRadius(_ radius: CGFloat, for rect: CGRect) -> CGFloat {
        min(max(0, radius), min(rect.width, rect.height) * 0.5)
    }

    // MARK: - Layer 0: Expanded studio backdrop

    private static func drawExpandedBackdrop(
        effectiveRect: CGRect,
        baseRect: CGRect,
        backgroundColor: AnnotationColor,
        scale: CGFloat,
        context ctx: CGContext
    ) {
        // Fill full expanded canvas with the studio backdrop color.
        ctx.saveGState()
        ctx.setFillColor(backgroundColor.cgColor)
        ctx.fill(effectiveRect.insetBy(dx: -1, dy: -1))
        ctx.restoreGState()

        guard baseRect.width > 0, baseRect.height > 0 else { return }

        // Subtle drop shadow behind the base screenshot onto the expanded backdrop.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -3 * scale),
            blur: 12 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.38)
        )
        ctx.setFillColor(backgroundColor.withAlpha(1.0).cgColor)
        ctx.fill(baseRect)
        ctx.restoreGState()

        // Hairline 1pt border strictly outside baseRect so screenshot pixels remain untouched.
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
        ctx.setLineWidth(1.0)
        ctx.stroke(baseRect.insetBy(dx: -0.5, dy: -0.5))
        ctx.restoreGState()
    }

    // MARK: - Layer 2: Blur / pixelate

    private static func drawBlurs(baseImage: CGImage, document: AnnotationDocument, context ctx: CGContext) {
        let baseRect = document.baseRect
        guard baseRect.width > 0, baseRect.height > 0 else { return }
        let blurItems = document.items.compactMap { item -> (CGRect, CGFloat)? in
            guard case .blur(let rect, let pixelScale) = item.kind else { return nil }
            let standardized = rect.standardized
            guard standardized.origin.x.isFinite, standardized.origin.y.isFinite,
                  standardized.size.width.isFinite, standardized.size.height.isFinite,
                  standardized.width > 0, standardized.height > 0 else {
                return nil
            }
            return (standardized, pixelScale)
        }
        guard !blurItems.isEmpty else { return }

        let ciBase = CIImage(cgImage: baseImage)
        let imageBounds = CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
        let scaleX = CGFloat(baseImage.width) / baseRect.width
        let scaleY = CGFloat(baseImage.height) / baseRect.height
        let avgScale = (scaleX + scaleY) * 0.5

        for (rect, pixelScale) in blurItems {
            // Clip blur rect to baseRect so partial or out-of-bounds blurs never leak onto expanded margins.
            let clippedDocRect = rect.intersection(baseRect)
            guard !clippedDocRect.isNull, clippedDocRect.width > 0, clippedDocRect.height > 0 else { continue }

            let ciRect = CGRect(
                x: clippedDocRect.minX * scaleX,
                y: CGFloat(baseImage.height) - clippedDocRect.maxY * scaleY,
                width: clippedDocRect.width * scaleX,
                height: clippedDocRect.height * scaleY
            ).integral.intersection(imageBounds)
            guard !ciRect.isNull, ciRect.width > 0, ciRect.height > 0 else { continue }

            // Crop then clamp edges before pixelating so border cells never sample transparent or outside pixels.
            let clamped = ciBase.cropped(to: ciRect).clampedToExtent()
            guard let filter = CIFilter(name: "CIPixellate") else { continue }
            let safePixelScale = pixelScale.isFinite ? pixelScale : 8
            let blockPixels = max(2.0, safePixelScale * avgScale)
            filter.setValue(clamped, forKey: kCIInputImageKey)
            filter.setValue(blockPixels, forKey: kCIInputScaleKey)
            filter.setValue(CIVector(x: ciRect.midX, y: ciRect.midY), forKey: kCIInputCenterKey)

            guard let output = filter.outputImage?.cropped(to: ciRect),
                  let pixelated = ciContext.createCGImage(output, from: ciRect) else {
                continue
            }

            let drawDocRect = CGRect(
                x: ciRect.minX / scaleX,
                y: (CGFloat(baseImage.height) - ciRect.maxY) / scaleY,
                width: ciRect.width / scaleX,
                height: ciRect.height / scaleY
            )
            ctx.saveGState()
            ctx.clip(to: clippedDocRect)
            drawUprightImage(pixelated, in: drawDocRect, context: ctx)
            ctx.restoreGState()
        }
    }

    // MARK: - Layer 3: Spotlight

    private static func drawSpotlights(document: AnnotationDocument, context ctx: CGContext) {
        let spotlights = document.items.compactMap { item -> (CGRect, CGFloat, AnnotationItem)? in
            guard case .spotlight(let rect, let cornerRadius) = item.kind else { return nil }
            let standardized = rect.standardized
            guard standardized.origin.x.isFinite, standardized.origin.y.isFinite,
                  standardized.size.width.isFinite, standardized.size.height.isFinite,
                  standardized.width > 0, standardized.height > 0 else {
                return nil
            }
            return (standardized, cornerRadius, item)
        }
        guard !spotlights.isEmpty else { return }

        // Cover the entire effectiveRect (including expanded studio margins) so dimming has no hard edges.
        let coverRect = document.baseRect
            .union(document.effectiveRect)
            .insetBy(dx: -2, dy: -2)

        // Punch cutouts in an isolated transparency layer so overlapping spotlights stay bright.
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: document.spotlightDimOpacity))
        ctx.fill(coverRect)
        ctx.setBlendMode(.clear)
        for (rect, cornerRadius, _) in spotlights {
            let r = clampRadius(cornerRadius, for: rect)
            let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Draw crisp highlight ring just outside each spotlight so interior pixels remain untouched.
        for (rect, cornerRadius, item) in spotlights {
            let ringWidth = max(1.5, min(item.strokeWidth, 3))
            let ringRect = rect.insetBy(dx: -ringWidth * 0.5, dy: -ringWidth * 0.5)
            let ringRadius = clampRadius(cornerRadius > 0 ? cornerRadius + ringWidth * 0.5 : 0, for: ringRect)
            let ringPath = CGPath(roundedRect: ringRect, cornerWidth: ringRadius, cornerHeight: ringRadius, transform: nil)
            ctx.saveGState()
            ctx.setStrokeColor(item.color.withAlpha(0.85).cgColor)
            ctx.setLineWidth(ringWidth)
            ctx.addPath(ringPath)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    // MARK: - Layer 4: Highlighter

    private static func drawHighlighter(points: [CGPoint], item: AnnotationItem, context ctx: CGContext) {
        guard let first = points.first else { return }
        let width = AnnotationDocument.highlighterStrokeWidth(for: item.strokeWidth)
        let alpha = AnnotationDocument.highlighterAlpha(for: item.color.alpha)
        let color = item.color.withAlpha(alpha).cgColor

        ctx.saveGState()
        // Use `.normal` blending instead of `.multiply` so highlights remain bright and legible
        // on dark-mode screenshots as well as light-mode screenshots.
        ctx.setBlendMode(.normal)
        if points.count == 1 {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: first.x - width * 0.5, y: first.y - width * 0.5, width: width, height: width))
        } else {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(smoothPath(for: points))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // MARK: - Layer 5: Shapes & freehand

    private static func drawRectangle(rect: CGRect, cornerRadius: CGFloat, item: AnnotationItem, context ctx: CGContext) {
        let r = rect.standardized
        guard r.width > 0 || r.height > 0 else { return }
        let radius = clampRadius(cornerRadius, for: r)
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.setStrokeColor(item.color.cgColor)
        ctx.setLineWidth(max(1, item.strokeWidth))
        ctx.setLineJoin(.round)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawEllipse(rect: CGRect, item: AnnotationItem, context ctx: CGContext) {
        let r = rect.standardized
        guard r.width > 0 || r.height > 0 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(item.color.cgColor)
        ctx.setLineWidth(max(1, item.strokeWidth))
        ctx.strokeEllipse(in: r)
        ctx.restoreGState()
    }

    private static func drawFreehand(points: [CGPoint], item: AnnotationItem, context ctx: CGContext) {
        guard let first = points.first else { return }
        let width = max(1, item.strokeWidth)
        ctx.saveGState()
        if points.count == 1 {
            ctx.setFillColor(item.color.cgColor)
            ctx.fillEllipse(in: CGRect(x: first.x - width * 0.5, y: first.y - width * 0.5, width: width, height: width))
        } else {
            ctx.setStrokeColor(item.color.cgColor)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(smoothPath(for: points))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawArrow(start: CGPoint, end: CGPoint, item: AnnotationItem, context ctx: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        let width = max(1, item.strokeWidth)

        ctx.saveGState()
        if length < 0.5 {
            ctx.setFillColor(item.color.cgColor)
            ctx.fillEllipse(in: CGRect(x: start.x - width * 0.5, y: start.y - width * 0.5, width: width, height: width))
            ctx.restoreGState()
            return
        }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(length * 0.65, max(12, width * 4.2))
        let headHalfWidth = headLength * 0.52
        let notchDepth = headLength * 0.72

        let notch = CGPoint(x: end.x - ux * notchDepth, y: end.y - uy * notchDepth)
        let leftWing = CGPoint(
            x: end.x - ux * headLength + px * headHalfWidth,
            y: end.y - uy * headLength + py * headHalfWidth
        )
        let rightWing = CGPoint(
            x: end.x - ux * headLength - px * headHalfWidth,
            y: end.y - uy * headLength - py * headHalfWidth
        )

        // Shaft stops at the arrowhead notch so the rounded cap never protrudes past the tip.
        ctx.setStrokeColor(item.color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: notch)
        ctx.strokePath()

        ctx.setFillColor(item.color.cgColor)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: leftWing)
        ctx.addLine(to: notch)
        ctx.addLine(to: rightWing)
        ctx.closePath()
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func smoothPath(for points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    // MARK: - Layer 6: Text & callout

    private static func drawTextCard(
        origin: CGPoint,
        text: String,
        maxWidth: CGFloat,
        item: AnnotationItem,
        scale: CGFloat,
        context ctx: CGContext
    ) {
        let cardRect = AnnotationTextMetrics.textCardRect(
            origin: origin,
            text: text,
            maxWidth: maxWidth,
            font: item.font,
            fontSize: item.fontSize
        )
        let radius = clampRadius(max(6, item.fontSize * 0.4), for: cardRect)
        let path = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        // CGContext shadow offsets are in device space (positive Y is up), so negative Y drops downward.
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2 * scale),
            blur: 6 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28)
        )
        ctx.setFillColor(item.color.withAlpha(max(item.color.alpha, 0.94)).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        guard !text.isEmpty else { return }
        let pad = AnnotationTextMetrics.textPadding(fontSize: item.fontSize)
        let textRect = cardRect.insetBy(dx: pad.horizontal, dy: pad.vertical)
        let attr = AnnotationTextMetrics.attributedString(
            text,
            font: item.font,
            fontSize: item.fontSize,
            color: item.color.contrastingForeground.cgColor
        )
        drawUprightText(attr, in: textRect, context: ctx)
    }

    private static func drawCallout(
        anchor: CGPoint,
        labelOrigin: CGPoint,
        text: String,
        number: Int?,
        item: AnnotationItem,
        scale: CGFloat,
        context ctx: CGContext
    ) {
        let bubbleRect = AnnotationTextMetrics.calloutBubbleRect(
            labelOrigin: labelOrigin,
            text: text,
            font: item.font,
            fontSize: item.fontSize
        )
        let pinRadius = AnnotationDocument.calloutPinRadius(number: number)
        let target = AnnotationTextMetrics.connectorTarget(from: anchor, to: bubbleRect)

        // 1. Connector stem (halo + accent stroke)
        if hypot(target.x - anchor.x, target.y - anchor.y) > pinRadius * 0.5 {
            let stemWidth = max(2, item.strokeWidth * 0.75)
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72))
            ctx.setLineWidth(stemWidth + 2)
            ctx.beginPath()
            ctx.move(to: anchor)
            ctx.addLine(to: target)
            ctx.strokePath()

            ctx.setStrokeColor(item.color.cgColor)
            ctx.setLineWidth(stemWidth)
            ctx.beginPath()
            ctx.move(to: anchor)
            ctx.addLine(to: target)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 2. Callout bubble card
        let bubbleRadius = clampRadius(10, for: bubbleRect)
        let bubblePath = CGPath(roundedRect: bubbleRect, cornerWidth: bubbleRadius, cornerHeight: bubbleRadius, transform: nil)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2.5 * scale),
            blur: 8 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.34)
        )
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 0.92))
        ctx.addPath(bubblePath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        let borderColor = item.color.luminance < 0.2
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45)
            : item.color.withAlpha(0.95).cgColor
        ctx.setStrokeColor(borderColor)
        ctx.setLineWidth(1.5)
        ctx.addPath(bubblePath)
        ctx.strokePath()
        ctx.restoreGState()

        if !text.isEmpty {
            let pad = AnnotationTextMetrics.calloutPadding(fontSize: item.fontSize)
            let textRect = bubbleRect.insetBy(dx: pad.horizontal, dy: pad.vertical)
            let attr = AnnotationTextMetrics.attributedString(
                text,
                font: item.font,
                fontSize: item.fontSize,
                color: AnnotationColor.white.cgColor
            )
            drawUprightText(attr, in: textRect, context: ctx)
        }

        // 3. Anchor pin badge
        let pinRect = CGRect(x: anchor.x - pinRadius, y: anchor.y - pinRadius, width: pinRadius * 2, height: pinRadius * 2)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5 * scale),
            blur: 4 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
        )
        ctx.setFillColor(item.color.cgColor)
        ctx.fillEllipse(in: pinRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(AnnotationColor.white.cgColor)
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: pinRect)
        ctx.restoreGState()

        if let number {
            let label = AnnotationTextMetrics.attributedString(
                "\(number)",
                font: .system,
                fontSize: max(11, pinRadius * 1.05),
                color: item.color.contrastingForeground.cgColor,
                bold: true
            )
            drawCenteredSingleLine(label, centeredAt: anchor, context: ctx)
        }
    }

    /// Draws wrapped CoreText upright inside top-left-origin `rect` by locally unflipping Y.
    private static func drawUprightText(
        _ attributedString: NSAttributedString,
        in rect: CGRect,
        context ctx: CGContext
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        let path = CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    private static func drawCenteredSingleLine(
        _ attributedString: NSAttributedString,
        centeredAt center: CGPoint,
        context ctx: CGContext
    ) {
        let line = CTLineCreateWithAttributedString(attributedString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: -width * 0.5, y: -(ascent - descent) * 0.5)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - Frozen Display Snapshot Cropping

    /// Computes the top-left pixel crop rect within a full-display snapshot image corresponding to
    /// an AppKit global selection rect (primary display bottom-left origin, +Y up).
    public static func displaySnapshotPixelCropRect(
        appKitSelectionRect: CGRect,
        displayFrame: CGRect,
        primaryScreenHeight: CGFloat,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        guard displayFrame.width > 0, displayFrame.height > 0,
              imageWidth > 0, imageHeight > 0 else {
            return nil
        }

        let cgGlobal = CGRect(
            x: appKitSelectionRect.origin.x,
            y: primaryScreenHeight - appKitSelectionRect.maxY,
            width: appKitSelectionRect.width,
            height: appKitSelectionRect.height
        )
        let clamped = cgGlobal.intersection(displayFrame)
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else {
            return nil
        }

        let localPoints = CGRect(
            x: clamped.origin.x - displayFrame.origin.x,
            y: clamped.origin.y - displayFrame.origin.y,
            width: clamped.width,
            height: clamped.height
        )

        let scaleX = CGFloat(imageWidth) / displayFrame.width
        let scaleY = CGFloat(imageHeight) / displayFrame.height

        let minX = max(0, min(imageWidth - 1, Int((localPoints.minX * scaleX).rounded())))
        let minY = max(0, min(imageHeight - 1, Int((localPoints.minY * scaleY).rounded())))
        let maxX = max(minX + 1, min(imageWidth, Int((localPoints.maxX * scaleX).rounded())))
        let maxY = max(minY + 1, min(imageHeight, Int((localPoints.maxY * scaleY).rounded())))

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Crops a full-display `CGImage` snapshot to an AppKit global selection rect.
    public static func cropDisplaySnapshot(
        _ image: CGImage,
        appKitSelectionRect: CGRect,
        displayFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGImage? {
        guard let pixelRect = displaySnapshotPixelCropRect(
            appKitSelectionRect: appKitSelectionRect,
            displayFrame: displayFrame,
            primaryScreenHeight: primaryScreenHeight,
            imageWidth: image.width,
            imageHeight: image.height
        ) else {
            return nil
        }
        guard let cropped = image.cropping(to: pixelRect) else { return nil }
        // Copy cropped pixels into a tight standalone bitmap so small region captures never pin
        // the full 5K/6K display IOSurface framebuffer for the entire Talon editor session.
        guard let ctx = makeBitmapContext(
            width: cropped.width,
            height: cropped.height,
            preferredColorSpace: cropped.colorSpace ?? image.colorSpace
        ) else {
            return cropped
        }
        ctx.interpolationQuality = .none
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        return ctx.makeImage() ?? cropped
    }
}
