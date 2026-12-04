import AppKit
import SwiftUI

/// Brand images are compiled into Assets.xcassets; menu-bar marks use template rendering.
@MainActor
enum BrandAssets {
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

    static func applyDockIcon() {
        if let icon = appIcon() { NSApp.applicationIconImage = icon }
    }
}

struct AppIconView: View {
    var body: some View {
        Image("CorvanibBrandMark").resizable().interpolation(.high)
            .accessibilityLabel("Corvanib app icon")
    }
}
