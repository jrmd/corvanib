import AppKit
import SwiftUI

/// Crisp 16-bit pixel-art raven quill & parchment icon backed by the `QuillIcon` asset catalog
/// sprite, crafted to match Corvanib's feature sprites (`MurderModeIcon`, `TalonIcon`).
///
/// Renders with nearest-neighbor interpolation (`.interpolation(.none)`) so pixel edges stay
/// razor-sharp at 16pt, 20pt, 24pt, 34pt, and beyond in both Light and Dark mode.
struct PixelQuillIcon: View {
    var size: CGFloat = 20
    var monochrome: Bool = false
    var tint: Color = .corvanibAccent

    init(size: CGFloat = 20, monochrome: Bool = false, tint: Color = .corvanibAccent) {
        self.size = size
        self.monochrome = monochrome
        self.tint = tint
    }

    var body: some View {
        iconImage
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var iconImage: some View {
        let base = Image(Self.assetName)
            .renderingMode(monochrome ? .template : .original)
            .resizable()
            .interpolation(.none)
            .aspectRatio(contentMode: .fit)

        if monochrome {
            base.foregroundStyle(tint)
        } else {
            base
        }
    }

    // MARK: - AppKit NSImage Rendering

    /// Renders the pixel-art Quill icon into a crisp Retina-backed `NSImage` for AppKit menus,
    /// window chrome, or Dock badges.
    @MainActor
    static func nsImage(
        pointSize: CGFloat = 20,
        monochrome: Bool = false,
        scale: CGFloat = 2
    ) -> NSImage {
        nsImage(size: pointSize, monochrome: monochrome, darkMode: nil, scale: scale)
    }

    /// Renders the pixel-art Quill icon into a crisp Retina-backed `NSImage`, matching
    /// `PixelTalonIcon.nsImage(size:monochrome:darkMode:scale:)`.
    private struct ImageCacheKey: Hashable {
        let sizeTenths: Int
        let monochrome: Bool
        let scaleTenths: Int
    }

    @MainActor
    private static var imageCache: [ImageCacheKey: NSImage] = [:]

    @MainActor
    static func nsImage(
        size: CGFloat = 20,
        monochrome: Bool = false,
        darkMode: Bool? = nil,
        scale: CGFloat = 2
    ) -> NSImage {
        _ = darkMode
        let resolvedScale = max(1, scale)
        let key = ImageCacheKey(
            sizeTenths: Int((size * 10).rounded()),
            monochrome: monochrome,
            scaleTenths: Int((resolvedScale * 10).rounded())
        )
        if let cached = imageCache[key] { return cached }
        let targetSize = NSSize(width: size, height: size)
        let pixelDim = max(1, Int((size * resolvedScale).rounded()))

        guard let source = NSImage(named: NSImage.Name(assetName)),
              let rep = NSBitmapImageRep(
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
            let fallback = NSImage(size: targetSize)
            fallback.isTemplate = monochrome
            return fallback
        }
        rep.size = targetSize

        NSGraphicsContext.saveGraphicsState()
        if let nsContext = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = nsContext
            nsContext.imageInterpolation = .none
            let cg = nsContext.cgContext
            cg.interpolationQuality = .none
            cg.setAllowsAntialiasing(false)
            cg.setShouldAntialias(false)

            let destRect: NSRect
            if source.size.width > 0, source.size.height > 0 {
                let scaleFactor = min(size / source.size.width, size / source.size.height)
                let drawW = source.size.width * scaleFactor
                let drawH = source.size.height * scaleFactor
                destRect = NSRect(
                    x: (size - drawW) / 2,
                    y: (size - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
            } else {
                destRect = NSRect(origin: .zero, size: targetSize)
            }

            source.draw(
                in: destRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: targetSize)
        image.addRepresentation(rep)
        image.isTemplate = monochrome
        imageCache[key] = image
        return image
    }

    private static let assetName = "QuillIcon"
}
