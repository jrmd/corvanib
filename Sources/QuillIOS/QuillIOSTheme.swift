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

// MARK: - Quill Design Tokens (Obsidian Ink · Warm Bone Parchment)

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
    /// Primary brand accent: deep obsidian ink (#1C1B21) in Light mode, warm bone parchment (#F2EEE9) in Dark mode.
    static let uiAccent = uiAdaptive(
        light: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 1),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    /// High-contrast foreground placed on top of a filled `uiAccent` surface.
    static let uiAccentForeground = uiAdaptive(
        light: UIColor(red: 0.957, green: 0.945, blue: 0.929, alpha: 1),
        dark: UIColor(red: 0.047, green: 0.047, blue: 0.059, alpha: 1)
    )
    /// Monochrome toggle tint that keeps the white iOS switch knob legible in both Light and Dark modes.
    static let uiToggleTint = uiAdaptive(
        light: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 1),
        dark: UIColor(red: 0.560, green: 0.545, blue: 0.525, alpha: 1)
    )
    /// Neutral obsidian/slate tint for swipe actions (white icon/label remains crisp in both modes).
    static let uiSwipeActionTint = uiAdaptive(
        light: UIColor(red: 0.220, green: 0.216, blue: 0.255, alpha: 1),
        dark: UIColor(red: 0.290, green: 0.286, blue: 0.320, alpha: 1)
    )
    /// Semantic status green — strictly for tiny Synced / Connected / Downloaded status dots & checkmarks.
    static let uiStatusGreen = uiAdaptive(
        light: UIColor(red: 0.118, green: 0.560, blue: 0.373, alpha: 1),
        dark: UIColor(red: 0.247, green: 0.761, blue: 0.545, alpha: 1)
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
    static let accent = Color(uiColor: uiAccent)
    static let accentForeground = Color(uiColor: uiAccentForeground)
    static let accentFill = Color(
        quillLight: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 0.09),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.12)
    )
    static let accentStroke = Color(
        quillLight: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 0.22),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.24)
    )
    static let toggleTint = Color(uiColor: uiToggleTint)
    static let swipeActionTint = Color(uiColor: uiSwipeActionTint)
    /// Semantic status green — strictly for tiny Synced / Connected / Downloaded status dots & checkmarks.
    static let statusGreen = Color(uiColor: uiStatusGreen)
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
        quillLight: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 0.085),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.11)
    )

    // Corvanib signature companion/floater tokens (matching macOS FloatingPill)
    static let corvanibObsidian = Color(red: 0.055, green: 0.055, blue: 0.070)
    static let corvanibBone = Color(red: 0.949, green: 0.933, blue: 0.914)
    static let corvanibIslandRed = Color(red: 0.88, green: 0.34, blue: 0.36)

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

    private static let sharedByteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    static func formatBytes(_ bytes: Int64) -> String {
        sharedByteFormatter.string(fromByteCount: max(0, bytes))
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

// MARK: - Crisp Corvanib Brand Mark & Pixel Art Quill Icon

struct CorvanibBrandMarkIcon: View {
    var size: CGFloat = 24

    var body: some View {
        Image("CorvanibBrandMark")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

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

// MARK: - Bayer 4×4 Dithered Obsidian Surface Overlay (ported from macOS FloaterBayerSurface)

struct CorvanibBayerSurface: View {
    let isListening: Bool
    let audioLevel: Float
    var originX: Double = 0.5

    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    private struct CacheKey: Hashable {
        let width: Int
        let height: Int
        let originBucket: Int
    }

    @MainActor
    private static var maskCache: [CacheKey: UIImage] = [:]

    @MainActor
    private static func maskImage(size: CGSize, originX: Double) -> UIImage? {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let key = CacheKey(width: w, height: h, originBucket: Int((originX * 100).rounded()))
        if let cached = maskCache[key] { return cached }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            let step: CGFloat = 3
            let cols = Int(ceil(CGFloat(w) / step))
            let rows = Int(ceil(CGFloat(h) / step))
            let invW = 1.0 / Double(w)
            let invH = 1.0 / Double(h)
            let dotSize = step * 0.68
            let boost = 0.30
            for r in 0..<rows {
                let y = CGFloat(r) * step
                let dy = (Double(y) * invH - 0.5) * 0.95
                let dySq = dy * dy
                let bRow = bayer4[r & 3]
                for c in 0..<cols {
                    let x = CGFloat(c) * step
                    let dx = (Double(x) * invW - originX) * 1.35
                    let d = sqrt(dx * dx + dySq)
                    let density = max(0, 1.0 - d * 1.15) * boost
                    if density > bRow[c & 3] {
                        cg.fill(CGRect(x: x, y: y, width: dotSize, height: dotSize))
                    }
                }
            }
        }.withRenderingMode(.alwaysTemplate)
        if maskCache.count >= 8 { maskCache.removeAll(keepingCapacity: true) }
        maskCache[key] = image
        return image
    }

    var body: some View {
        let tint = QuillTheme.corvanibBone.opacity(isListening ? 0.085 : 0.075)
        GeometryReader { geo in
            if geo.size.width > 0, geo.size.height > 0,
               let mask = Self.maskImage(size: geo.size, originX: originX) {
                Image(uiImage: mask)
                    .renderingMode(.template)
                    .foregroundStyle(tint)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Bayer-Dithered Dot-Matrix Audio Visualizer (ported from macOS DitheredAudioWave)

struct CorvanibDitheredAudioWave: View {
    private let levelProvider: @MainActor () -> Float
    var dotPitch: CGFloat = 2.0
    @State private var state = CorvanibWaveDynamics()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        levelProvider: @escaping @MainActor () -> Float,
        dotPitch: CGFloat = 2.0
    ) {
        self.levelProvider = levelProvider
        self.dotPitch = dotPitch
    }

    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            let rawLevel = levelProvider()
            let frame = state.step(rawLevel: rawLevel, time: now, reduceMotion: reduceMotion)

            Canvas(opaque: false, rendersAsynchronously: false) { canvas, size in
                drawMatrix(in: &canvas, size: size, frame: frame)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drawMatrix(in canvas: inout GraphicsContext, size: CGSize, frame: CorvanibWaveDynamics.Frame) {
        let pitch = dotPitch
        let cols = max(1, Int(floor(size.width / pitch)))
        let rows = max(1, Int(floor(size.height / pitch)))
        guard cols > 1, rows > 1 else { return }

        let gridW = CGFloat(cols) * pitch
        let gridH = CGFloat(rows) * pitch
        let originX = (size.width - gridW) / 2
        let originY = (size.height - gridH) / 2

        let amp = frame.amplitude
        let phase = frame.phase
        let active = frame.speechActivity

        let t1 = 0.115 + 0.025 * amp
        let t2 = 0.105 + 0.020 * amp
        let t3 = 0.095 + 0.015 * amp

        let idleRipple = 0.05 * (1.0 - active)
        let ribbonAmp = idleRipple + amp * 0.96

        var bgPath = Path()
        var faintPath = Path()
        var midPath = Path()
        var brightPath = Path()
        var peakPath = Path()

        let rBg = pitch * 0.23
        let rFaint = pitch * 0.27
        let rMid = pitch * 0.32
        let rBright = pitch * 0.36
        let rPeak = pitch * 0.39

        for c in 0..<cols {
            let u = (Double(c) + 0.5) / Double(cols)
            let edgeSin = sin(Double.pi * u)
            let env = pow(edgeSin, 0.90)
            let braidMod = 0.88 + 0.12 * sin(u * .pi * 3.0 + phase * 0.35)

            let w1 =  env * ribbonAmp * braidMod * 0.94 * sin(u * .pi * 2.0 * 1.85 - phase * 1.15)
            let w2 = -env * ribbonAmp * (0.22 + 0.78 * active) * 0.90 * sin(u * .pi * 2.0 * 1.55 + phase * 0.96 + 0.55)
            let w3 =  env * ribbonAmp * (0.12 + 0.88 * active) * 0.68 * sin(u * .pi * 2.0 * 2.75 - phase * 1.65 + 2.05)

            let cx = originX + (CGFloat(c) + 0.5) * pitch

            for r in 0..<rows {
                let v = ((Double(r) + 0.5) / Double(rows)) * 2.0 - 1.0
                let cy = originY + (CGFloat(r) + 0.5) * pitch

                let d1 = (v - w1) / t1
                let d2 = (v - w2) / t2
                let d3 = (v - w3) / t3

                let e1 = exp(-(d1 * d1))
                let e2 = exp(-(d2 * d2)) * (0.35 + 0.60 * active)
                let e3 = exp(-(d3 * d3)) * (0.15 + 0.58 * active)

                let energy = min(1.6, e1 + e2 + e3)
                let threshold = Self.bayer4[r & 3][c & 3]

                if energy >= 1.12 {
                    peakPath.addEllipse(in: CGRect(x: cx - rPeak, y: cy - rPeak, width: rPeak * 2, height: rPeak * 2))
                } else if energy >= 0.62 {
                    brightPath.addEllipse(in: CGRect(x: cx - rBright, y: cy - rBright, width: rBright * 2, height: rBright * 2))
                } else if energy >= 0.14 {
                    let norm = (energy - 0.14) / 0.48
                    if norm > threshold {
                        if norm > 0.65 {
                            brightPath.addEllipse(in: CGRect(x: cx - rBright * 0.92, y: cy - rBright * 0.92, width: rBright * 1.84, height: rBright * 1.84))
                        } else {
                            midPath.addEllipse(in: CGRect(x: cx - rMid, y: cy - rMid, width: rMid * 2, height: rMid * 2))
                        }
                    } else if norm > threshold * 0.58 {
                        faintPath.addEllipse(in: CGRect(x: cx - rFaint, y: cy - rFaint, width: rFaint * 2, height: rFaint * 2))
                    } else if edgeSin > 0.12 {
                        bgPath.addEllipse(in: CGRect(x: cx - rBg, y: cy - rBg, width: rBg * 2, height: rBg * 2))
                    }
                } else if edgeSin > 0.12 {
                    if edgeSin > 0.35 || threshold < edgeSin * 2.2 {
                        bgPath.addEllipse(in: CGRect(x: cx - rBg, y: cy - rBg, width: rBg * 2, height: rBg * 2))
                    }
                }
            }
        }

        let bone = QuillTheme.corvanibBone
        canvas.fill(bgPath, with: .color(bone.opacity(0.09)))
        canvas.fill(faintPath, with: .color(bone.opacity(0.24)))
        canvas.fill(midPath, with: .color(bone.opacity(0.55)))
        canvas.fill(brightPath, with: .color(bone.opacity(0.86)))
        canvas.fill(peakPath, with: .color(.white))
    }
}

private final class CorvanibWaveDynamics {
    struct Frame {
        let amplitude: Double
        let speechActivity: Double
        let phase: Double
    }

    private var lastTime: TimeInterval?
    private var fastAmp: Double = 0
    private var slowAmp: Double = 0
    private var rollingPeak: Double = 0.16
    private var phase: Double = 0

    func step(rawLevel: Float, time: TimeInterval, reduceMotion: Bool) -> Frame {
        let dt: Double
        if let lastTime {
            dt = min(0.05, max(0.001, time - lastTime))
        } else {
            dt = 1.0 / 60.0
        }
        lastTime = time

        let gated = max(0.0, Double(rawLevel) - 0.008)

        if gated > rollingPeak {
            rollingPeak += (gated - rollingPeak) * (1.0 - exp(-dt * 10.0))
        } else {
            rollingPeak = max(0.14, rollingPeak + (0.14 - rollingPeak) * (1.0 - exp(-dt * 0.35)))
        }

        let normalized = min(1.0, gated / max(0.14, rollingPeak))
        let target = pow(normalized, 0.56)

        let attackRate = 1.0 - exp(-dt * 48.0)
        let releaseRate = 1.0 - exp(-dt * 11.0)
        let rate = target > fastAmp ? attackRate : releaseRate
        fastAmp += (target - fastAmp) * rate

        let slowRate = 1.0 - exp(-dt * 5.0)
        slowAmp += (fastAmp - slowAmp) * slowRate

        let speed = reduceMotion ? 0.65 : (1.8 + slowAmp * 7.2)
        phase += dt * speed

        let activity = min(1.0, max(0.0, (fastAmp - 0.02) / 0.22))
        return Frame(amplitude: fastAmp, speechActivity: activity, phase: phase)
    }
}

// MARK: - Live Audio Wave Visualizer (Legacy)

struct QuillAudioWaveView: View {
    let level: Float
    let barCount: Int = 7

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<barCount, id: \.self) { index in
                let weight = barWeight(for: index)
                let normalized = CGFloat(min(1, max(0.08, level * weight * 3.8)))
                Capsule()
                    .fill(QuillTheme.accent)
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
