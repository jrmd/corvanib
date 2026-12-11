import AppKit
import SwiftUI

/// Crisp 20×20 pixel-art corvid talon icon crafted to match Corvanib's 16-bit companion sprites.
///
/// Renders on an integer pixel grid snapped to physical display pixels so edges stay sharp with
/// zero blur or subpixel seams at 16pt, 20pt, 28pt, 34pt, and 40pt in both Light and Dark mode.
struct PixelTalonIcon: View {
    var size: CGFloat = 20
    var monochrome: Bool = false
    var tint: Color = .corvanibAccent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    init(size: CGFloat = 20, monochrome: Bool = false, tint: Color = .corvanibAccent) {
        self.size = size
        self.monochrome = monochrome
        self.tint = tint
    }

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, canvasSize in
            let scale = max(1, displayScale)
            let isDark = colorScheme == .dark
            let cellWidth = canvasSize.width / CGFloat(Self.gridSize)
            let cellHeight = canvasSize.height / CGFloat(Self.gridSize)

            var pathsByToken: [Token: Path] = [:]
            for pixel in Self.pixels {
                let x0 = (CGFloat(pixel.col) * cellWidth * scale).rounded() / scale
                let x1 = (CGFloat(pixel.col + 1) * cellWidth * scale).rounded() / scale
                let y0 = (CGFloat(pixel.row) * cellHeight * scale).rounded() / scale
                let y1 = (CGFloat(pixel.row + 1) * cellHeight * scale).rounded() / scale
                pathsByToken[pixel.token, default: Path()].addRect(
                    CGRect(x: x0, y: y0, width: max(1 / scale, x1 - x0), height: max(1 / scale, y1 - y0))
                )
            }

            for token in Token.allCases {
                guard let path = pathsByToken[token] else { continue }
                let color = monochrome
                    ? tint.opacity(token.monochromeAlpha)
                    : token.swiftUIColor(isDark: isDark)
                context.fill(path, with: .color(color))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: - AppKit NSImage Rendering

    /// Renders the pixel-art Talon icon into a crisp Retina-backed `NSImage` for AppKit window
    /// chrome, menus, or HUD surfaces. When `monochrome` is true, returns a template image.
    @MainActor
    static func nsImage(
        size: CGFloat = 20,
        monochrome: Bool = false,
        darkMode: Bool? = nil,
        scale: CGFloat = 2
    ) -> NSImage {
        let resolvedScale = max(1, scale)
        let pixelDim = max(gridSize, Int((size * resolvedScale).rounded()))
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
            return NSImage(size: NSSize(width: size, height: size))
        }
        rep.size = NSSize(width: size, height: size)

        let isDark = darkMode ?? (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)

        NSGraphicsContext.saveGraphicsState()
        if let nsContext = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = nsContext
            let cg = nsContext.cgContext
            cg.setAllowsAntialiasing(false)
            cg.setShouldAntialias(false)

            let step = size / CGFloat(gridSize)
            for pixel in pixels {
                let x0 = (CGFloat(pixel.col) * step * resolvedScale).rounded() / resolvedScale
                let x1 = (CGFloat(pixel.col + 1) * step * resolvedScale).rounded() / resolvedScale
                let yTop = (CGFloat(pixel.row) * step * resolvedScale).rounded() / resolvedScale
                let yBottom = (CGFloat(pixel.row + 1) * step * resolvedScale).rounded() / resolvedScale
                // CoreGraphics origin is bottom-left; flip vertically for top-down pixel rows.
                let rect = CGRect(
                    x: x0,
                    y: size - yBottom,
                    width: max(1 / resolvedScale, x1 - x0),
                    height: max(1 / resolvedScale, yBottom - yTop)
                )

                let nsColor: NSColor = monochrome
                    ? NSColor.black.withAlphaComponent(pixel.token.monochromeAlpha)
                    : pixel.token.nsColor(isDark: isDark)
                cg.setFillColor(nsColor.cgColor)
                cg.fill(rect)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        image.isTemplate = monochrome
        return image
    }

    // MARK: - Pixel Grid & Palette

    static let gridSize = 20

    private enum Token: Character, CaseIterable {
        case outline = "O"
        case shadow = "D"
        case midtone = "M"
        case highlight = "H"
        case bronze = "B"
        case amber = "A"
        case bone = "W"

        var monochromeAlpha: Double {
            switch self {
            case .bone, .amber, .bronze: 1.0
            case .highlight: 0.92
            case .midtone, .shadow: 0.78
            case .outline: 0.45
            }
        }

        private func rgba(isDark: Bool) -> (r: Double, g: Double, b: Double) {
            if isDark {
                switch self {
                case .outline:   (0.055, 0.055, 0.075) // Deep obsidian ink
                case .shadow:    (0.118, 0.130, 0.184) // Crow plumage shadow
                case .midtone:   (0.220, 0.255, 0.355) // Slate-indigo scale body
                case .highlight: (0.490, 0.560, 0.700) // Metallic blue-slate sheen
                case .bronze:    (0.675, 0.490, 0.220) // Deep burnished amber base
                case .amber:     (0.855, 0.686, 0.412) // .corvanibAmber (#DAAF69)
                case .bone:      (0.949, 0.933, 0.914) // .corvanibBone (#F2EEE9)
                }
            } else {
                switch self {
                case .outline:   (0.063, 0.059, 0.082) // Deep obsidian ink
                case .shadow:    (0.118, 0.129, 0.180) // Crow plumage shadow
                case .midtone:   (0.212, 0.243, 0.333) // Slate-indigo scale body
                case .highlight: (0.455, 0.518, 0.651) // Metallic blue-slate sheen
                case .bronze:    (0.620, 0.440, 0.180) // Rich bronze claw base
                case .amber:     (0.835, 0.645, 0.345) // Warm gold claw blade
                case .bone:      (0.960, 0.915, 0.820) // Warm bone-ivory gleam
                }
            }
        }

        func swiftUIColor(isDark: Bool) -> Color {
            let c = rgba(isDark: isDark)
            return Color(red: c.r, green: c.g, blue: c.b)
        }

        func nsColor(isDark: Bool) -> NSColor {
            let c = rgba(isDark: isDark)
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        }
    }

    private struct Pixel {
        let row: Int
        let col: Int
        let token: Token
    }

    /// 20×20 integer pixel grid: feathered corvid tarsus fanning into three curved,
    /// obsidian-slate toes tipped with golden-bone sickle talons.
    private static let rows: [String] = [
        "....................",
        ".........OO.OO......",
        "........OHHMDDO.....",
        ".......OHHHMMDDO....",
        "........OHHMDDDO....",
        "......OOHHHMDDMO....",
        ".....OHHHMD.MMDDO...",
        "....OHHMDO..OHMDMO..",
        "...OHMDO...OHMD.OMO.",
        "..OHMDO...OHMD...OMO",
        "..OBBO....OBBO...OBO",
        ".OBAWO...OBAWO...OAO",
        ".OAWO....OAWO...OAWO",
        ".OAO.....OAO....OAO.",
        "..OAW....OAO...OAWO.",
        "...OAW...OAW...OWO..",
        "....OO....OAW..OO...",
        "...........OAW......",
        "............OO......",
        "....................",
    ]

    private static let pixels: [Pixel] = {
        var result: [Pixel] = []
        result.reserveCapacity(160)
        for (rowIdx, row) in rows.enumerated() {
            for (colIdx, ch) in row.enumerated() {
                if let token = Token(rawValue: ch) {
                    result.append(Pixel(row: rowIdx, col: colIdx, token: token))
                }
            }
        }
        return result
    }()
}
