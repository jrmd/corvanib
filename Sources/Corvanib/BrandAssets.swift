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
        let base = NSImage(named: NSImage.Name(name)) ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Corvanib")!
        #if DEBUG
        let tinted = NSImage(size: base.size, flipped: false) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let tintColor = isDark
                ? NSColor(srgbRed: 0.96, green: 0.72, blue: 0.28, alpha: 1.0)
                : NSColor(srgbRed: 0.78, green: 0.45, blue: 0.04, alpha: 1.0)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            tintColor.setFill()
            rect.fill(using: .sourceIn)
            cg.endTransparencyLayer()
            return true
        }
        tinted.isTemplate = false
        tinted.accessibilityDescription = "Corvanib (dev)"
        return tinted
        #else
        base.isTemplate = true
        return base
        #endif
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
        /// Four-stop pixel-art palette ordered darkest -> brightest for the 4×4 Bayer ordered dither backdrop.
        let palette: [NSColor]
        let rimColor: NSColor
        let spritePoints: CGFloat
    }

    private static let bayer4: [[CGFloat]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { row in row.map { ($0 + 0.5) / 16.0 } }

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
                palette: [
                    NSColor(calibratedRed: 0.067, green: 0.039, blue: 0.063, alpha: 1),
                    NSColor(calibratedRed: 0.165, green: 0.067, blue: 0.102, alpha: 1),
                    NSColor(calibratedRed: 0.361, green: 0.094, blue: 0.149, alpha: 1),
                    NSColor(calibratedRed: 0.561, green: 0.141, blue: 0.212, alpha: 1),
                ],
                rimColor: NSColor(calibratedRed: 0.92, green: 0.34, blue: 0.40, alpha: isDark ? 0.56 : 0.46),
                // Exact 9× integer upscale of 71×71px MurderModeIcon -> 639×639px (319.5pt @ 2×)
                spritePoints: 319.5
            )
        case .talon:
            return FeatureDockStyle(
                spriteName: "TalonIcon",
                palette: [
                    NSColor(calibratedRed: 0.039, green: 0.059, blue: 0.110, alpha: 1),
                    NSColor(calibratedRed: 0.082, green: 0.125, blue: 0.227, alpha: 1),
                    NSColor(calibratedRed: 0.149, green: 0.231, blue: 0.400, alpha: 1),
                    NSColor(calibratedRed: 0.239, green: 0.357, blue: 0.580, alpha: 1),
                ],
                rimColor: NSColor(calibratedRed: 0.96, green: 0.75, blue: 0.31, alpha: isDark ? 0.56 : 0.46),
                // Exact 8× integer upscale of 72×72px TalonIcon -> 576×576px (288pt @ 2×)
                spritePoints: 288
            )
        case .quill:
            return FeatureDockStyle(
                spriteName: "QuillIcon",
                palette: [
                    NSColor(calibratedRed: 0.071, green: 0.063, blue: 0.086, alpha: 1),
                    NSColor(calibratedRed: 0.153, green: 0.129, blue: 0.149, alpha: 1),
                    NSColor(calibratedRed: 0.322, green: 0.259, blue: 0.188, alpha: 1),
                    NSColor(calibratedRed: 0.529, green: 0.427, blue: 0.271, alpha: 1),
                ],
                rimColor: NSColor(calibratedRed: 0.89, green: 0.78, blue: 0.53, alpha: isDark ? 0.54 : 0.44),
                // Exact 8× integer upscale of 72×72px QuillIcon -> 576×576px (288pt @ 2×)
                spritePoints: 288
            )
        }
    }

    private static func drawBayerDitheredBackdrop(in cg: CGContext, tileRect: CGRect, palette: [NSColor], cellPt: CGFloat = 8.0) {
        guard !palette.isEmpty else { return }
        let steps = max(1, palette.count - 1)
        let cols = Int(ceil(tileRect.width / cellPt))
        let rows = Int(ceil(tileRect.height / cellPt))
        let paths = (0..<palette.count).map { _ in CGMutablePath() }

        for r in 0..<rows {
            let y = tileRect.minY + CGFloat(r) * cellPt
            let v = (CGFloat(r) + 0.5) / CGFloat(rows)
            for c in 0..<cols {
                let x = tileRect.minX + CGFloat(c) * cellPt
                let u = (CGFloat(c) + 0.5) / CGFloat(cols)

                let dx = (u - 0.5) * 1.12
                let dy = (v - 0.58) * 1.18
                let dist = sqrt(dx * dx + dy * dy)
                let radial = max(0, min(1, 1.0 - dist * 1.18))
                let field = max(0, min(1, radial * 0.78 + v * 0.24 - 0.04))

                let scaled = field * CGFloat(steps)
                let base = min(steps - 1, max(0, Int(floor(scaled))))
                let frac = scaled - CGFloat(base)
                let threshold = bayer4[r & 3][c & 3]
                let colorIdx = min(palette.count - 1, base + (frac > threshold ? 1 : 0))

                paths[colorIdx].addRect(CGRect(x: x, y: y, width: cellPt, height: cellPt))
            }
        }

        cg.saveGState()
        cg.setAllowsAntialiasing(false)
        cg.setShouldAntialias(false)
        for (idx, path) in paths.enumerated() where !path.isEmpty {
            cg.addPath(path)
            cg.setFillColor(palette[idx].cgColor)
            cg.fillPath()
        }
        cg.restoreGState()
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
        let squirclePath = makeSuperellipsePath(in: tileRect, exponent: 5.0)
        let shadowBase = style.palette.first ?? NSColor.black

        // 1. Apple-style outer drop shadow beneath the squircle tile.
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -6),
            blur: 10,
            color: NSColor.black.withAlphaComponent(isDark ? 0.42 : 0.32).cgColor
        )
        cg.addPath(squirclePath)
        cg.setFillColor(shadowBase.cgColor)
        cg.fillPath()
        cg.restoreGState()

        // 2. Clipped squircle interior: crisp 4×4 Bayer ordered-dithered pixel-art backdrop.
        cg.saveGState()
        cg.addPath(squirclePath)
        cg.clip()

        drawBayerDitheredBackdrop(in: cg, tileRect: tileRect, palette: style.palette, cellPt: 8.0)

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
            color: NSColor.black.withAlphaComponent(0.55).cgColor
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
