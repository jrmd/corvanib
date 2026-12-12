import AppKit
import SwiftUI

/// Brand images are compiled into Assets.xcassets; menu-bar marks use template rendering.
/// Feature-specific Dock & ⌘-Tab icons are composited onto a macOS squircle plate matching `DockIcon`.
@MainActor
enum BrandAssets {
    enum DockIconKind: Hashable {
        case corvanib
        case conspiracy
        case talon
        case quill
    }

    private struct DockCacheKey: Hashable {
        let kind: DockIconKind
        let isDark: Bool
    }

    private static var dockIconCache: [DockCacheKey: NSImage] = [:]

    static func menuBarImage(recording: Bool) -> NSImage {
        let name = recording ? "MenuBarIcon-Recording" : "MenuBarIcon"
        let image = NSImage(named: NSImage.Name(name)) ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Corvanib")!
        image.isTemplate = true
        return image
    }

    /// Padded macOS app icon (824×824 squircle on 1024×1024 canvas) for the Dock and ⌘-Tab switcher.
    /// Kept separate from `CorvanibBrandMark` (full-bleed) so in-app UI icons aren't shrunk.
    static func appIcon() -> NSImage? {
        NSImage(named: NSImage.Name("DockIcon"))
    }

    /// Returns the macOS Dock & ⌘-Tab icon for the active Corvanib section.
    /// `.corvanib` returns the bundled `DockIcon`; feature kinds render a cached, pixel-sharp
    /// squircle icon compositing `MurderModeIcon`, `TalonIcon`, or `QuillIcon`.
    static func dockIcon(for kind: DockIconKind) -> NSImage? {
        guard kind != .corvanib else { return appIcon() }
        let isDark = isDarkAppearance()
        let key = DockCacheKey(kind: kind, isDark: isDark)
        if let cached = dockIconCache[key] {
            return cached
        }
        guard let rendered = renderFeatureDockIcon(for: kind, isDark: isDark) else {
            return appIcon()
        }
        dockIconCache[key] = rendered
        return rendered
    }

    /// Refreshes `NSApp.applicationIconImage` to match whichever window/section is currently active.
    static func applyDockIcon() {
        DockPresence.refreshDockIcon()
    }

    /// Applies the specific Dock & ⌘-Tab icon directly to `NSApp.applicationIconImage`.
    static func applyDockIcon(for kind: DockIconKind) {
        guard let app = NSApp, let icon = dockIcon(for: kind) ?? appIcon() else { return }
        app.applicationIconImage = icon
    }

    // MARK: - Feature Squircle Dock Icon Compositor

    private struct FeatureDockStyle {
        let spriteName: String
        let topColor: NSColor
        let bottomColor: NSColor
        let auraColor: NSColor
        let rimColor: NSColor
        let spritePoints: CGFloat
    }

    private static func isDarkAppearance() -> Bool {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private static func style(for kind: DockIconKind, isDark: Bool) -> FeatureDockStyle? {
        switch kind {
        case .corvanib:
            return nil
        case .conspiracy:
            return FeatureDockStyle(
                spriteName: "MurderModeIcon",
                topColor: isDark
                    ? NSColor(calibratedRed: 0.125, green: 0.082, blue: 0.105, alpha: 1)
                    : NSColor(calibratedRed: 0.155, green: 0.102, blue: 0.128, alpha: 1),
                bottomColor: NSColor(calibratedRed: 0.055, green: 0.050, blue: 0.072, alpha: 1),
                auraColor: NSColor(calibratedRed: 0.88, green: 0.22, blue: 0.28, alpha: isDark ? 0.30 : 0.26),
                rimColor: NSColor(calibratedRed: 0.96, green: 0.36, blue: 0.40, alpha: isDark ? 0.46 : 0.38),
                // Exact 8× integer upscale of 71×71px MurderModeIcon -> 568×568px (284pt @ 2×)
                spritePoints: 284
            )
        case .talon:
            return FeatureDockStyle(
                spriteName: "TalonIcon",
                topColor: isDark
                    ? NSColor(calibratedRed: 0.095, green: 0.112, blue: 0.168, alpha: 1)
                    : NSColor(calibratedRed: 0.122, green: 0.145, blue: 0.215, alpha: 1),
                bottomColor: NSColor(calibratedRed: 0.048, green: 0.055, blue: 0.088, alpha: 1),
                auraColor: NSColor(calibratedRed: 0.96, green: 0.66, blue: 0.16, alpha: isDark ? 0.26 : 0.22),
                rimColor: NSColor(calibratedRed: 0.98, green: 0.74, blue: 0.28, alpha: isDark ? 0.48 : 0.40),
                // Exact 8× integer upscale of 72×72px TalonIcon -> 576×576px (288pt @ 2×)
                spritePoints: 288
            )
        case .quill:
            return FeatureDockStyle(
                spriteName: "QuillIcon",
                topColor: isDark
                    ? NSColor(calibratedRed: 0.072, green: 0.124, blue: 0.112, alpha: 1)
                    : NSColor(calibratedRed: 0.095, green: 0.158, blue: 0.142, alpha: 1),
                bottomColor: NSColor(calibratedRed: 0.045, green: 0.062, blue: 0.072, alpha: 1),
                auraColor: NSColor(calibratedRed: 0.25, green: 0.76, blue: 0.55, alpha: isDark ? 0.28 : 0.24),
                rimColor: NSColor(calibratedRed: 0.34, green: 0.84, blue: 0.62, alpha: isDark ? 0.46 : 0.38),
                // Exact 8× integer upscale of 72×72px QuillIcon -> 576×576px (288pt @ 2×)
                spritePoints: 288
            )
        }
    }

    private static func renderFeatureDockIcon(for kind: DockIconKind, isDark: Bool) -> NSImage? {
        guard let style = style(for: kind, isDark: isDark),
              let sprite = NSImage(named: NSImage.Name(style.spriteName)) else {
            return nil
        }

        // Match DockIcon geometry: 824×824 squircle centered on 1024×1024 canvas (512pt @ 2×).
        let canvasPt: CGFloat = 512
        let pixelDim = 1024
        let tilePt: CGFloat = 412
        let insetPt: CGFloat = (canvasPt - tilePt) / 2
        let tileRect = CGRect(x: insetPt, y: insetPt, width: tilePt, height: tilePt)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelDim,
            pixelsHigh: pixelDim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: canvasPt, height: canvasPt)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        guard let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.current = nsContext
        let cg = nsContext.cgContext
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let squirclePath = makeSuperellipsePath(in: tileRect, exponent: 5.0)

        // 1. Apple-style outer drop shadow beneath the squircle tile.
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -6),
            blur: 10,
            color: NSColor.black.withAlphaComponent(isDark ? 0.42 : 0.32).cgColor
        )
        cg.addPath(squirclePath)
        cg.setFillColor(style.bottomColor.cgColor)
        cg.fillPath()
        cg.restoreGState()

        // 2. Clipped squircle interior: vertical obsidian gradient + accent radial aura + subtle dot texture + top gloss.
        cg.saveGState()
        cg.addPath(squirclePath)
        cg.clip()

        if let bgGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [style.topColor.cgColor, style.bottomColor.cgColor] as CFArray,
            locations: [0, 1]
        ) {
            cg.drawLinearGradient(
                bgGradient,
                start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
                end: CGPoint(x: tileRect.midX, y: tileRect.minY),
                options: []
            )
        }

        if let auraGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [style.auraColor.cgColor, style.auraColor.withAlphaComponent(0).cgColor] as CFArray,
            locations: [0, 1]
        ) {
            let center = CGPoint(x: tileRect.midX, y: tileRect.midY)
            cg.drawRadialGradient(
                auraGradient,
                startCenter: center,
                startRadius: 16,
                endCenter: center,
                endRadius: tilePt * 0.58,
                options: []
            )
        }

        // Subtle halftone dot matrix echoing Corvanib's DockIcon backdrop texture.
        let dotPitch: CGFloat = 14
        let dotSize: CGFloat = 2.0
        let dotPath = CGMutablePath()
        var y = tileRect.minY + 8
        while y < tileRect.maxY - 6 {
            var x = tileRect.minX + 8
            while x < tileRect.maxX - 6 {
                dotPath.addRect(CGRect(x: x, y: y, width: dotSize, height: dotSize))
                x += dotPitch
            }
            y += dotPitch
        }
        cg.addPath(dotPath)
        cg.setFillColor(NSColor.white.withAlphaComponent(0.045).cgColor)
        cg.fillPath()

        // Gentle top glass specular sheen.
        if let glossGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                NSColor.white.withAlphaComponent(0.11).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor
            ] as CFArray,
            locations: [0, 1]
        ) {
            cg.drawLinearGradient(
                glossGradient,
                start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
                end: CGPoint(x: tileRect.midX, y: tileRect.midY),
                options: []
            )
        }

        // 3. Pixel-art feature sprite centered at exact integer pixel scale with nearest-neighbor sampling.
        let spriteDim = style.spritePoints
        let spriteRect = NSRect(
            x: round(tileRect.midX - spriteDim / 2),
            y: round(tileRect.midY - spriteDim / 2),
            width: spriteDim,
            height: spriteDim
        )

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -5),
            blur: 14,
            color: NSColor.black.withAlphaComponent(0.50).cgColor
        )
        nsContext.imageInterpolation = .none
        cg.interpolationQuality = .none
        cg.setAllowsAntialiasing(false)
        cg.setShouldAntialias(false)
        sprite.draw(in: spriteRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        cg.restoreGState()

        // 4. Signature accent inner rim stroke + subtle outer highlight edge.
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        let innerRect = tileRect.insetBy(dx: 2.5, dy: 2.5)
        let innerPath = makeSuperellipsePath(in: innerRect, exponent: 5.0)
        cg.addPath(innerPath)
        cg.setStrokeColor(style.rimColor.cgColor)
        cg.setLineWidth(4.0)
        cg.strokePath()

        let outerEdgePath = makeSuperellipsePath(in: tileRect.insetBy(dx: 0.75, dy: 0.75), exponent: 5.0)
        cg.addPath(outerEdgePath)
        cg.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        cg.setLineWidth(1.5)
        cg.strokePath()

        cg.restoreGState()

        let image = NSImage(size: NSSize(width: canvasPt, height: canvasPt))
        image.addRepresentation(rep)
        return image
    }

    /// Generates an exact macOS superellipse squircle path (`|x/a|^n + |y/b|^n = 1`, `n = 5.0`),
    /// matching `corvanib-icons/src/build_masters.py`.
    private static func makeSuperellipsePath(in rect: CGRect, exponent n: CGFloat, steps: Int = 256) -> CGPath {
        let path = CGMutablePath()
        let a = rect.width / 2
        let b = rect.height / 2
        let cx = rect.midX
        let cy = rect.midY
        let power = 2.0 / n

        for i in 0..<steps {
            let theta = (CGFloat(i) / CGFloat(steps)) * (.pi * 2)
            let cosT = cos(theta)
            let sinT = sin(theta)
            let x = cx + a * (cosT >= 0 ? 1 : -1) * pow(abs(cosT), power)
            let y = cy + b * (sinT >= 0 ? 1 : -1) * pow(abs(sinT), power)
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        path.closeSubpath()
        return path
    }
}

struct AppIconView: View {
    var body: some View {
        Image("CorvanibBrandMark").resizable().interpolation(.high)
            .accessibilityLabel("Corvanib app icon")
    }
}
