import AppKit
import CoreGraphics
import CorvanibCore
import Foundation

// MARK: - Talon Helper Domain Types

enum ScreenshotCaptureMode: String, CaseIterable, Sendable {
    case region
    case window
    case scrolling
    case fullScreen

    init(_ dto: TalonCaptureModeDTO) {
        switch dto {
        case .region: self = .region
        case .window: self = .window
        case .scrolling: self = .scrolling
        case .fullScreen: self = .fullScreen
        }
    }

    var dto: TalonCaptureModeDTO {
        switch self {
        case .region: .region
        case .window: .window
        case .scrolling: .scrolling
        case .fullScreen: .fullScreen
        }
    }
}

struct CapturedScreenshot: Sendable {
    let image: CGImage
    let displayScale: CGFloat
    let logicalSize: CGSize
    let sourceScreenFrame: CGRect
    let notice: String?
    let captureID: UUID
    let capturedAt: Date
    let captureMode: ScreenshotCaptureMode
    let sourceAppName: String?
    let sourceBundleID: String?
    let sourceWindowTitle: String?
}

// MARK: - Geometry Helpers

enum ScreenshotGeometry {
    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }

    @MainActor
    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { self.displayID(for: $0) == displayID }
    }

    @MainActor
    static func screen(containing point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
            ?? NSScreen.screens.first { $0.frame.contains(point) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    @MainActor
    static func screen(mostIntersecting appKitRect: CGRect) -> NSScreen? {
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for candidate in NSScreen.screens {
            let overlap = candidate.frame.intersection(appKitRect)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = candidate
            }
        }
        if let bestScreen { return bestScreen }
        let center = NSPoint(x: appKitRect.midX, y: appKitRect.midY)
        return screen(containing: center)
    }
}

// MARK: - Lossless Temp Image Loader

enum TalonImageIO {
    /// Loads a raw bitmap written by `RawBitmapTransfer` via zero-copy `mmap` (or falls back
    /// to `CGImageSource` for standard image formats), optionally unlinking the file right away.
    static func loadImage(atPath path: String, unlinkAfterMap: Bool = false) -> CGImage? {
        RawBitmapTransfer.read(atPath: path, unlinkAfterMap: unlinkAfterMap)
    }

    static func removeFileSilently(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}

// MARK: - IPC-Synced Typography Defaults

/// Stores Talon's typography preferences in memory inside `Talon.app` (which has a separate
/// bundle ID from `Corvanib.app`) and notifies `Corvanib.app` over IPC on every change.
enum TalonTypographyDefaults {
    static let didChangeNotification = Notification.Name("CorvanibTalonTypographyDefaultsDidChange")

    private static var currentFont: AnnotationFont = .system
    private static var currentFontSize: CGFloat = AnnotationFont.defaultFontSize
    static var onDidChange: ((AnnotationFont, CGFloat) -> Void)?

    static func loadFont() -> AnnotationFont {
        currentFont
    }

    static func loadFontSize() -> CGFloat {
        currentFontSize
    }

    @MainActor
    static func applyFromHost(fontRaw: String, fontSize: Double) {
        let nextFont = AnnotationFont(rawValue: fontRaw) ?? .system
        let nextSize = AnnotationFont.clampedFontSize(CGFloat(fontSize))
        let changed = (currentFont != nextFont) || (abs(currentFontSize - nextSize) > 0.01)
        currentFont = nextFont
        currentFontSize = nextSize
        if changed {
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    @MainActor
    static func save(font: AnnotationFont) {
        currentFont = font
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        onDidChange?(currentFont, currentFontSize)
    }

    @MainActor
    static func save(fontSize: CGFloat) {
        let clamped = AnnotationFont.clampedFontSize(fontSize)
        currentFontSize = clamped
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        onDidChange?(currentFont, currentFontSize)
    }
}
