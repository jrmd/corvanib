import CorvanibCore
import SwiftUI
import UIKit

// MARK: - Adaptive Color Helpers

extension Color {
    init(quillLight light: UIColor, dark: UIColor) {
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }
}

// MARK: - Quill Design Tokens (Obsidian Ink · Warm Bone · Emerald)

enum QuillTheme {
    // UIKit colors for UITextView and native bars
    static func uiAdaptive(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }

    static let uiCanvasBackground = uiAdaptive(
        light: UIColor(red: 0.976, green: 0.969, blue: 0.957, alpha: 1),
        dark: UIColor(red: 0.063, green: 0.067, blue: 0.075, alpha: 1)
    )
    static let uiSidebarBackground = uiAdaptive(
        light: UIColor(red: 0.949, green: 0.937, blue: 0.922, alpha: 1),
        dark: UIColor(red: 0.082, green: 0.086, blue: 0.098, alpha: 1)
    )
    static let uiElevatedSurface = uiAdaptive(
        light: UIColor(red: 1.0, green: 0.996, blue: 0.990, alpha: 1),
        dark: UIColor(red: 0.110, green: 0.114, blue: 0.130, alpha: 1)
    )
    static let uiBodyText = uiAdaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 1),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    static let uiSecondaryText = uiAdaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.62),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.62)
    )
    static let uiTertiaryText = uiAdaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.40),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.42)
    )
    static let uiEmerald = uiAdaptive(
        light: UIColor(red: 0.067, green: 0.502, blue: 0.329, alpha: 1),
        dark: UIColor(red: 0.349, green: 0.855, blue: 0.639, alpha: 1)
    )
    static let uiAmber = uiAdaptive(
        light: UIColor(red: 0.640, green: 0.431, blue: 0.110, alpha: 1),
        dark: UIColor(red: 0.922, green: 0.773, blue: 0.502, alpha: 1)
    )
    static let uiCrimson = uiAdaptive(
        light: UIColor(red: 0.780, green: 0.180, blue: 0.220, alpha: 1),
        dark: UIColor(red: 0.940, green: 0.360, blue: 0.400, alpha: 1)
    )
    static let uiHairline = uiAdaptive(
        light: UIColor.black.withAlphaComponent(0.09),
        dark: UIColor.white.withAlphaComponent(0.11)
    )

    // SwiftUI colors
    static let canvasBackground = Color(uiColor: uiCanvasBackground)
    static let sidebarBackground = Color(uiColor: uiSidebarBackground)
    static let elevatedSurface = Color(uiColor: uiElevatedSurface)
    static let text = Color(uiColor: uiBodyText)
    static let secondaryText = Color(uiColor: uiSecondaryText)
    static let tertiaryText = Color(uiColor: uiTertiaryText)
    static let emerald = Color(uiColor: uiEmerald)
    static let emeraldFill = emerald.opacity(0.15)
    static let emeraldStroke = emerald.opacity(0.32)
    static let amber = Color(uiColor: uiAmber)
    static let amberFill = amber.opacity(0.14)
    static let crimson = Color(uiColor: uiCrimson)
    static let crimsonFill = crimson.opacity(0.15)
    static let cardFill = Color(
        quillLight: UIColor.white.withAlphaComponent(0.75),
        dark: UIColor.white.withAlphaComponent(0.05)
    )
    static let cardStroke = Color(uiColor: uiHairline)
    static let pillFill = Color(
        quillLight: UIColor.black.withAlphaComponent(0.055),
        dark: UIColor.white.withAlphaComponent(0.08)
    )
    static let selectedRowFill = Color(
        quillLight: UIColor(red: 0.067, green: 0.502, blue: 0.329, alpha: 0.12),
        dark: UIColor(red: 0.349, green: 0.855, blue: 0.639, alpha: 0.16)
    )

    // MARK: - Formatting Helpers

    static func groupTitle(for group: NoteTimeGroup) -> String {
        switch group {
        case .pinned: "Pinned"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .thisWeek: "This Week"
        case .earlier: "Earlier"
        }
    }

    static func formatUpdatedTimestamp(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "Today at \(date.formatted(date: .omitted, time: .shortened))"
        }
        if cal.isDateInYesterday(date) {
            return "Yesterday at \(date.formatted(date: .omitted, time: .shortened))"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func formatCompactDate(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if cal.isDateInYesterday(date) {
            return "Yesterday"
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func iosAvailabilityReason(for availability: NoteMarkdownTidierAvailability) -> String {
        switch availability {
        case .available:
            return "Apple Intelligence is ready to tidy notes into Markdown."
        case .appleIntelligenceNotEnabled:
            return "Turn on Apple Intelligence in Settings › Apple Intelligence & Siri to tidy notes into Markdown."
        case .modelNotReady:
            return "Apple Intelligence is still preparing its on-device model. Try again in a moment."
        case .deviceNotEligible:
            return "Apple Intelligence isn’t available on this device."
        case .unsupportedOS:
            return "Markdown tidying with Apple Intelligence requires iOS 26 or later."
        }
    }
}

// MARK: - Crisp Pixel Art Quill Brand Icon

struct QuillBrandIcon: View {
    var size: CGFloat = 24

    var body: some View {
        Image("QuillIcon")
            .interpolation(.none)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

// MARK: - Live Audio Wave Visualizer

struct QuillAudioWaveView: View {
    let level: Float
    let barCount: Int = 7

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<barCount, id: \.self) { index in
                let weight = barWeight(for: index)
                let normalized = CGFloat(min(1, max(0.08, level * weight * 3.8)))
                Capsule()
                    .fill(QuillTheme.emerald)
                    .frame(width: 2.5, height: 4 + normalized * 14)
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.08), value: level)
    }

    private func barWeight(for index: Int) -> Float {
        let center = Float(barCount - 1) / 2.0
        let dist = abs(Float(index) - center) / max(1, center)
        return 1.15 - dist * 0.55
    }
}
