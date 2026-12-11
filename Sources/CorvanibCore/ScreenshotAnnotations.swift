import CoreGraphics
import CoreText
import Foundation

/// Interactive annotation tool modes shared by the canvas editor and renderer.
public enum AnnotationTool: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case select
    case arrow
    case rectangle
    case ellipse
    case freehand
    case highlighter
    case text
    case voiceCallout
    case blur
    case spotlight
    case crop

    public var id: String { rawValue }
}

/// RGBA color value (components in `0...1`) with sRGB `CGColor` conversion and curated presets.
public struct AnnotationColor: Codable, Equatable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public func withAlpha(_ alpha: Double) -> AnnotationColor {
        AnnotationColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// Relative perceptual luminance in `0...1`, used to choose contrasting foreground ink.
    public var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    public var contrastingForeground: AnnotationColor {
        luminance > 0.62 ? .ink : .white
    }

    public static let coralRed = AnnotationColor(red: 0.96, green: 0.27, blue: 0.31)
    public static let amber = AnnotationColor(red: 0.96, green: 0.62, blue: 0.04)
    public static let emerald = AnnotationColor(red: 0.06, green: 0.73, blue: 0.51)
    public static let skyBlue = AnnotationColor(red: 0.05, green: 0.65, blue: 0.91)
    public static let violet = AnnotationColor(red: 0.55, green: 0.36, blue: 0.96)
    public static let ink = AnnotationColor(red: 0.11, green: 0.12, blue: 0.15)
    public static let white = AnnotationColor(red: 1.0, green: 1.0, blue: 1.0)
    public static let highlighterYellow = AnnotationColor(red: 1.0, green: 0.90, blue: 0.18)

    public static let presets: [AnnotationColor] = [
        .coralRed, .amber, .emerald, .skyBlue, .violet, .ink, .white, .highlighterYellow
    ]
}

/// A single vector, text, redaction, or spotlight annotation stored in image point space.
///
/// All coordinates use **image point space**: top-left origin `(0, 0)` to
/// `(canvasSize.width, canvasSize.height)` where `canvasSize = pixelSize / scale`.
public struct AnnotationItem: Identifiable, Equatable, Sendable {
    public enum AnnotationKind: Equatable, Sendable {
        case arrow(start: CGPoint, end: CGPoint)
        case rectangle(rect: CGRect, cornerRadius: CGFloat)
        case ellipse(rect: CGRect)
        case freehand(points: [CGPoint])
        case highlighter(points: [CGPoint])
        case text(origin: CGPoint, text: String, maxWidth: CGFloat)
        case callout(anchor: CGPoint, labelOrigin: CGPoint, text: String, number: Int?)
        case blur(rect: CGRect, pixelScale: CGFloat)
        case spotlight(rect: CGRect, cornerRadius: CGFloat)
    }

    public let id: UUID
    public var kind: AnnotationKind
    public var color: AnnotationColor
    public var strokeWidth: CGFloat
    public var fontSize: CGFloat

    public init(
        id: UUID = UUID(),
        kind: AnnotationKind,
        color: AnnotationColor = .coralRed,
        strokeWidth: CGFloat = 3,
        fontSize: CGFloat = 15
    ) {
        self.id = id
        self.kind = kind
        self.color = color
        self.strokeWidth = strokeWidth
        self.fontSize = fontSize
    }
}

public typealias AnnotationKind = AnnotationItem.AnnotationKind

/// Complete annotation state for one screenshot in **image point space**
/// (origin top-left `(0, 0)` to `canvasSize`, where logical points = pixel size / scale).
public struct AnnotationDocument: Equatable, Sendable {
    public var canvasSize: CGSize
    public var items: [AnnotationItem]
    public var cropRect: CGRect? {
        didSet {
            let normalized = Self.normalizeCropRect(cropRect, canvasSize: canvasSize)
            if cropRect != normalized {
                cropRect = normalized
            }
        }
    }
    public var spotlightDimOpacity: CGFloat

    public init(
        canvasSize: CGSize,
        items: [AnnotationItem] = [],
        cropRect: CGRect? = nil,
        spotlightDimOpacity: CGFloat = 0.58
    ) {
        let safeSize = CGSize(width: max(0, canvasSize.width), height: max(0, canvasSize.height))
        self.canvasSize = safeSize
        self.items = items
        self.cropRect = Self.normalizeCropRect(cropRect, canvasSize: safeSize)
        self.spotlightDimOpacity = min(max(spotlightDimOpacity, 0), 1)
    }

    public var effectiveRect: CGRect {
        cropRect ?? CGRect(origin: .zero, size: canvasSize)
    }

    public func nextCalloutNumber() -> Int {
        var highest = 0
        for item in items {
            if case .callout(_, _, _, let number) = item.kind, let number, number > highest {
                highest = number
            }
        }
        return highest + 1
    }

    public func boundingBox(of item: AnnotationItem) -> CGRect {
        switch item.kind {
        case .arrow(let start, let end):
            return CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
        case .rectangle(let rect, _), .ellipse(let rect), .blur(let rect, _), .spotlight(let rect, _):
            return rect.standardized
        case .freehand(let points), .highlighter(let points):
            return Self.pointsBounds(points)
        case .text(let origin, let text, let maxWidth):
            return AnnotationTextMetrics.textCardRect(
                origin: origin,
                text: text,
                maxWidth: maxWidth,
                fontSize: item.fontSize
            )
        case .callout(let anchor, let labelOrigin, let text, let number):
            let anchorRect = Self.calloutAnchorRect(anchor: anchor, number: number)
            let bubbleRect = AnnotationTextMetrics.calloutBubbleRect(
                labelOrigin: labelOrigin,
                text: text,
                fontSize: item.fontSize
            )
            return anchorRect.union(bubbleRect)
        }
    }

    public func calloutBubbleRect(for item: AnnotationItem) -> CGRect? {
        guard case .callout(_, let labelOrigin, let text, _) = item.kind else { return nil }
        return AnnotationTextMetrics.calloutBubbleRect(
            labelOrigin: labelOrigin,
            text: text,
            fontSize: item.fontSize
        )
    }

    public func calloutAnchorRect(for item: AnnotationItem) -> CGRect? {
        guard case .callout(let anchor, _, _, let number) = item.kind else { return nil }
        return Self.calloutAnchorRect(anchor: anchor, number: number)
    }

    public func hitTest(point: CGPoint, tolerance: CGFloat = 10) -> UUID? {
        let tol = max(0, tolerance)
        for item in items.reversed() {
            if Self.hitTest(item: item, point: point, tolerance: tol) {
                return item.id
            }
        }
        return nil
    }

    public func translated(itemID: UUID, by delta: CGSize) -> AnnotationDocument {
        updating(itemID: itemID) { item in
            switch item.kind {
            case .arrow(let start, let end):
                item.kind = .arrow(
                    start: Self.offset(start, by: delta),
                    end: Self.offset(end, by: delta)
                )
            case .rectangle(let rect, let cornerRadius):
                item.kind = .rectangle(rect: rect.offsetBy(dx: delta.width, dy: delta.height), cornerRadius: cornerRadius)
            case .ellipse(let rect):
                item.kind = .ellipse(rect: rect.offsetBy(dx: delta.width, dy: delta.height))
            case .freehand(let points):
                item.kind = .freehand(points: points.map { Self.offset($0, by: delta) })
            case .highlighter(let points):
                item.kind = .highlighter(points: points.map { Self.offset($0, by: delta) })
            case .text(let origin, let text, let maxWidth):
                item.kind = .text(origin: Self.offset(origin, by: delta), text: text, maxWidth: maxWidth)
            case .callout(let anchor, let labelOrigin, let text, let number):
                item.kind = .callout(
                    anchor: Self.offset(anchor, by: delta),
                    labelOrigin: Self.offset(labelOrigin, by: delta),
                    text: text,
                    number: number
                )
            case .blur(let rect, let pixelScale):
                item.kind = .blur(rect: rect.offsetBy(dx: delta.width, dy: delta.height), pixelScale: pixelScale)
            case .spotlight(let rect, let cornerRadius):
                item.kind = .spotlight(rect: rect.offsetBy(dx: delta.width, dy: delta.height), cornerRadius: cornerRadius)
            }
        }
    }

    public func resized(itemID: UUID, to rect: CGRect) -> AnnotationDocument {
        let standardized = rect.standardized
        return updating(itemID: itemID) { item in
            switch item.kind {
            case .rectangle(_, let cornerRadius):
                item.kind = .rectangle(rect: standardized, cornerRadius: cornerRadius)
            case .ellipse:
                item.kind = .ellipse(rect: standardized)
            case .blur(_, let pixelScale):
                item.kind = .blur(rect: standardized, pixelScale: pixelScale)
            case .spotlight(_, let cornerRadius):
                item.kind = .spotlight(rect: standardized, cornerRadius: cornerRadius)
            case .arrow, .freehand, .highlighter, .text, .callout:
                break
            }
        }
    }

    public func updatedEndpoint(itemID: UUID, start: CGPoint? = nil, end: CGPoint? = nil) -> AnnotationDocument {
        updating(itemID: itemID) { item in
            guard case .arrow(let currentStart, let currentEnd) = item.kind else { return }
            item.kind = .arrow(start: start ?? currentStart, end: end ?? currentEnd)
        }
    }

    public func updatedText(itemID: UUID, text: String) -> AnnotationDocument {
        updating(itemID: itemID) { item in
            switch item.kind {
            case .text(let origin, _, let maxWidth):
                item.kind = .text(origin: origin, text: text, maxWidth: maxWidth)
            case .callout(let anchor, let labelOrigin, _, let number):
                item.kind = .callout(anchor: anchor, labelOrigin: labelOrigin, text: text, number: number)
            case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .blur, .spotlight:
                break
            }
        }
    }

    public func updatedCallout(
        itemID: UUID,
        anchor: CGPoint? = nil,
        labelOrigin: CGPoint? = nil,
        text: String? = nil
    ) -> AnnotationDocument {
        updating(itemID: itemID) { item in
            guard case .callout(let currentAnchor, let currentOrigin, let currentText, let number) = item.kind else {
                return
            }
            item.kind = .callout(
                anchor: anchor ?? currentAnchor,
                labelOrigin: labelOrigin ?? currentOrigin,
                text: text ?? currentText,
                number: number
            )
        }
    }

    public func removing(itemID: UUID) -> AnnotationDocument {
        var copy = self
        copy.items.removeAll { $0.id == itemID }
        return copy
    }

    // MARK: - Private helpers

    private func updating(itemID: UUID, _ mutate: (inout AnnotationItem) -> Void) -> AnnotationDocument {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return self }
        var copy = self
        mutate(&copy.items[index])
        return copy
    }

    private static func offset(_ point: CGPoint, by delta: CGSize) -> CGPoint {
        CGPoint(x: point.x + delta.width, y: point.y + delta.height)
    }

    private static func normalizeCropRect(_ rect: CGRect?, canvasSize: CGSize) -> CGRect? {
        guard let rect else { return nil }
        let standardized = rect.standardized
        let bounds = CGRect(origin: .zero, size: canvasSize)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let clamped = standardized.intersection(bounds)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        return clamped
    }

    private static func pointsBounds(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    internal static func calloutPinRadius(number: Int?) -> CGFloat {
        number == nil ? 7 : 12
    }

    internal static func calloutAnchorRect(anchor: CGPoint, number: Int?) -> CGRect {
        let r = calloutPinRadius(number: number)
        return CGRect(x: anchor.x - r, y: anchor.y - r, width: r * 2, height: r * 2)
    }

    internal static func highlighterStrokeWidth(for strokeWidth: CGFloat) -> CGFloat {
        max(strokeWidth * 4, 16)
    }

    private static func hitTest(item: AnnotationItem, point: CGPoint, tolerance: CGFloat) -> Bool {
        switch item.kind {
        case .arrow(let start, let end):
            let threshold = max(tolerance, item.strokeWidth * 0.5 + 4)
            return distanceToSegment(point: point, a: start, b: end) <= threshold

        case .freehand(let points):
            let threshold = max(tolerance, item.strokeWidth * 0.5 + 4)
            return hitTestPolyline(points: points, point: point, threshold: threshold)

        case .highlighter(let points):
            let width = highlighterStrokeWidth(for: item.strokeWidth)
            let threshold = max(tolerance, width * 0.5)
            return hitTestPolyline(points: points, point: point, threshold: threshold)

        case .rectangle(let rect, _):
            let pad = max(tolerance, item.strokeWidth * 0.5)
            return rect.standardized.insetBy(dx: -pad, dy: -pad).contains(point)

        case .ellipse(let rect):
            let r = rect.standardized
            let pad = max(tolerance, item.strokeWidth * 0.5)
            let rx = r.width * 0.5 + pad
            let ry = r.height * 0.5 + pad
            guard rx > 0, ry > 0 else { return false }
            let dx = (point.x - r.midX) / rx
            let dy = (point.y - r.midY) / ry
            return (dx * dx + dy * dy) <= 1.0

        case .blur(let rect, _), .spotlight(let rect, _):
            return rect.standardized.insetBy(dx: -tolerance, dy: -tolerance).contains(point)

        case .text(let origin, let text, let maxWidth):
            let card = AnnotationTextMetrics.textCardRect(
                origin: origin,
                text: text,
                maxWidth: maxWidth,
                fontSize: item.fontSize
            )
            return card.insetBy(dx: -tolerance, dy: -tolerance).contains(point)

        case .callout(let anchor, let labelOrigin, let text, let number):
            let pinRadius = calloutPinRadius(number: number)
            if hypot(point.x - anchor.x, point.y - anchor.y) <= pinRadius + tolerance {
                return true
            }
            let bubble = AnnotationTextMetrics.calloutBubbleRect(
                labelOrigin: labelOrigin,
                text: text,
                fontSize: item.fontSize
            )
            if bubble.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                return true
            }
            let target = AnnotationTextMetrics.connectorTarget(from: anchor, to: bubble)
            return distanceToSegment(point: point, a: anchor, b: target) <= tolerance
        }
    }

    private static func hitTestPolyline(points: [CGPoint], point: CGPoint, threshold: CGFloat) -> Bool {
        guard let first = points.first else { return false }
        if points.count == 1 {
            return hypot(point.x - first.x, point.y - first.y) <= threshold
        }
        for i in 0..<(points.count - 1) {
            if distanceToSegment(point: point, a: points[i], b: points[i + 1]) <= threshold {
                return true
            }
        }
        return false
    }

    private static func distanceToSegment(point p: CGPoint, a: CGPoint, b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        return hypot(p.x - projX, p.y - projY)
    }
}

/// Bounded value-type Undo/Redo stack over `AnnotationDocument`.
public struct AnnotationHistory: Equatable, Sendable {
    public private(set) var current: AnnotationDocument
    public let maxSteps: Int
    private var undoStack: [AnnotationDocument] = []
    private var redoStack: [AnnotationDocument] = []

    public init(initial: AnnotationDocument, maxSteps: Int = 100) {
        self.current = initial
        self.maxSteps = max(1, maxSteps)
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public mutating func push(_ newDoc: AnnotationDocument) {
        guard newDoc != current else { return }
        appendUndo(current)
        current = newDoc
        redoStack.removeAll()
    }

    /// Updates the live document without recording an undo step (for continuous dragging/typing).
    public mutating func replaceCurrent(_ newDoc: AnnotationDocument) {
        current = newDoc
    }

    /// Records a completed drag/edit as one undo step from `before` to `after`.
    public mutating func commitDrag(before: AnnotationDocument, after: AnnotationDocument) {
        current = after
        guard before != after else { return }
        appendUndo(before)
        redoStack.removeAll()
    }

    public mutating func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(current)
        current = previous
    }

    public mutating func redo() {
        guard let next = redoStack.popLast() else { return }
        appendUndo(current)
        current = next
    }

    private mutating func appendUndo(_ doc: AnnotationDocument) {
        undoStack.append(doc)
        if undoStack.count > maxSteps {
            undoStack.removeFirst(undoStack.count - maxSteps)
        }
    }
}

/// Shared CoreText measurement helpers so hit-testing, selection boxes, and PNG rendering agree.
internal enum AnnotationTextMetrics {
    static let calloutMaxWidth: CGFloat = 260

    static func systemFont(size: CGFloat, bold: Bool = false) -> CTFont {
        let clampedSize = max(8, size)
        let base = CTFontCreateUIFontForLanguage(.system, clampedSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, clampedSize, nil)
        guard bold else { return base }
        return CTFontCreateCopyWithSymbolicTraits(base, clampedSize, nil, .boldTrait, .boldTrait) ?? base
    }

    static func attributedString(_ text: String, fontSize: CGFloat, color: CGColor, bold: Bool = false) -> NSAttributedString {
        let font = systemFont(size: fontSize, bold: bold)
        var lineBreak = CTLineBreakMode.byWordWrapping
        let paragraph = withUnsafePointer(to: &lineBreak) { ptr -> CTParagraphStyle in
            var setting = CTParagraphStyleSetting(
                spec: .lineBreakMode,
                valueSize: MemoryLayout<CTLineBreakMode>.size,
                value: ptr
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
        ]
        return NSAttributedString(string: text, attributes: attributes)
    }

    static func measureText(_ text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let display = text.isEmpty ? " " : text
        let attr = attributedString(display, fontSize: fontSize, color: AnnotationColor.white.cgColor)
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let constraintWidth = max(24, maxWidth)
        let constraints = CGSize(width: constraintWidth, height: 10_000)
        var fitRange = CFRange(location: 0, length: 0)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attr.length),
            nil,
            constraints,
            &fitRange
        )
        return CGSize(
            width: ceil(min(constraintWidth, max(suggested.width, fontSize * 0.6))) + 2,
            height: ceil(max(suggested.height, fontSize * 1.25)) + 2
        )
    }

    static func textPadding(fontSize: CGFloat) -> (horizontal: CGFloat, vertical: CGFloat) {
        (max(8, (fontSize * 0.55).rounded()), max(5, (fontSize * 0.35).rounded()))
    }

    static func textCardRect(origin: CGPoint, text: String, maxWidth: CGFloat, fontSize: CGFloat) -> CGRect {
        let pad = textPadding(fontSize: fontSize)
        let innerMax = max(24, maxWidth - pad.horizontal * 2)
        let textSize = measureText(text, fontSize: fontSize, maxWidth: innerMax)
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: max(32, textSize.width + pad.horizontal * 2),
            height: max(fontSize + pad.vertical * 2, textSize.height + pad.vertical * 2)
        )
    }

    static func calloutPadding(fontSize: CGFloat) -> (horizontal: CGFloat, vertical: CGFloat) {
        (max(11, (fontSize * 0.72).rounded()), max(7, (fontSize * 0.48).rounded()))
    }

    static func calloutBubbleRect(labelOrigin: CGPoint, text: String, fontSize: CGFloat) -> CGRect {
        let pad = calloutPadding(fontSize: fontSize)
        let innerMax = calloutMaxWidth - pad.horizontal * 2
        let textSize = measureText(text, fontSize: fontSize, maxWidth: innerMax)
        return CGRect(
            x: labelOrigin.x,
            y: labelOrigin.y,
            width: max(56, textSize.width + pad.horizontal * 2),
            height: max(fontSize + pad.vertical * 2, textSize.height + pad.vertical * 2)
        )
    }

    /// Nearest point on the perimeter of `bubble` to `anchor` for crisp connector attachment.
    static func connectorTarget(from anchor: CGPoint, to bubble: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(anchor.x, bubble.minX), bubble.maxX),
            y: min(max(anchor.y, bubble.minY), bubble.maxY)
        )
    }
}
