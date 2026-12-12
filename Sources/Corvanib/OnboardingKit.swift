import AppKit
import SwiftUI

// MARK: - Tokens (corvanib-onboarding/DESIGN-SPEC.md)

extension Color {
    /// Stark bone-parchment highlight for dark surfaces (notch island, dark-mode accents).
    static let corvanibBone = Color(red: 0.949, green: 0.933, blue: 0.914)      // #F2EEE9
    static let corvanibAsh = Color(red: 0.722, green: 0.706, blue: 0.690)       // #B8B4B0
    /// Primary brand accent: obsidian ink in Light mode, stark bone parchment in Dark mode.
    static let corvanibAccent = Color(light: Color(red: 0.110, green: 0.106, blue: 0.129), dark: .corvanibBone)
    static let corvanibAccentDeep = Color(light: Color(red: 0.055, green: 0.055, blue: 0.070), dark: .corvanibAsh)
    static let corvanibGreen = Color(red: 0.247, green: 0.761, blue: 0.545)     // #3FC28B
    static let corvanibAmber = Color(red: 0.855, green: 0.686, blue: 0.412)     // #DAAF69

    init(light: Color, dark: Color) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
    }
}

enum OB {
    static let text = Color(light: Color(red: 0.086, green: 0.086, blue: 0.102), dark: Color(red: 0.949, green: 0.933, blue: 0.914))
    static let secondary = text.opacity(0.64)
    static let tertiary = text.opacity(0.42)
    static let track = Color(light: Color.black.opacity(0.09), dark: .white.opacity(0.10))
    static let cardFill = Color(light: .white.opacity(0.38), dark: .white.opacity(0.04))
    static let cardStroke = Color(light: Color.black.opacity(0.09), dark: .white.opacity(0.11))
    static let greenText = Color(light: Color(red: 0.118, green: 0.560, blue: 0.373), dark: Color(red: 0.420, green: 0.863, blue: 0.663))
    static let amberText = Color(light: Color(red: 0.640, green: 0.431, blue: 0.110), dark: Color(red: 0.922, green: 0.773, blue: 0.502))
    static let accentText = Color(light: Color(red: 0.110, green: 0.106, blue: 0.129), dark: .corvanibBone)
    /// High-contrast text/glyph color for elements placed on top of a filled `.corvanibAccent` surface.
    static let primaryForeground = Color(light: Color(red: 0.957, green: 0.945, blue: 0.929), dark: Color(red: 0.047, green: 0.047, blue: 0.059))

    static let primaryGradient = LinearGradient(
        colors: [.corvanibAccent, .corvanibAccentDeep],
        startPoint: .top, endPoint: .bottom)
    static let progressGradient = LinearGradient(colors: [.corvanibAccent, .corvanibAccentDeep], startPoint: .leading, endPoint: .trailing)
}

/// Subtle 4x4 Bayer ordered-dither nocturnal mist backdrop for onboarding and Talon.
/// Rasterizes once per quantized size and appearance into a cached bitmap so unrelated SwiftUI updates and resizes cost 0% CPU.
struct DitheredBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    private struct CacheKey: Hashable {
        let width: Int
        let height: Int
    }

    @MainActor
    private static var maskCache: [CacheKey: NSImage] = [:]

    @MainActor
    private static func maskImage(for size: CGSize) -> NSImage? {
        // Quantize to 64pt buckets so live window resize reuses cached masks cleanly without churning bitmaps.
        let qw = max(64, ((Int(ceil(size.width)) + 63) / 64) * 64)
        let qh = max(64, ((Int(ceil(size.height)) + 63) / 64) * 64)
        let key = CacheKey(width: qw, height: qh)
        if let cached = maskCache[key] { return cached }

        guard let ctx = CGContext(
            data: nil,
            width: qw,
            height: qh,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        let step: CGFloat = 4
        let cols = qw / 4
        let rows = qh / 4
        let invW = 1.0 / Double(qw)
        let invH = 1.0 / Double(qh)
        let dotSize = step * 0.55

        for r in 0..<rows {
            let y = CGFloat(r) * step
            let ny = Double(y) * invH
            let dy1 = ny - 0.08
            let dy2 = ny - 0.92
            let dy1Sq = dy1 * dy1
            let dy2Sq = dy2 * dy2
            let bRow = bayer4[r & 3]
            let cgY = CGFloat(qh) - y - dotSize
            for c in 0..<cols {
                let x = CGFloat(c) * step
                let nx = Double(x) * invW
                let dx1 = nx - 0.12
                let dx2 = nx - 0.92
                let mist = 0.045 + exp(-(dx1 * dx1 + dy1Sq) * 4.6) * 0.66 + exp(-(dx2 * dx2 + dy2Sq) * 4.2) * 0.47
                if mist > bRow[c & 3] {
                    ctx.fill(CGRect(x: x, y: cgY, width: dotSize, height: dotSize))
                }
            }
        }

        guard let cg = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: qw, height: qh))
        image.isTemplate = true
        if maskCache.count >= 6 { maskCache.removeAll(keepingCapacity: true) }
        maskCache[key] = image
        return image
    }

    var body: some View {
        let dotColor = colorScheme == .dark
            ? Color(red: 0.92, green: 0.90, blue: 0.88).opacity(0.075)
            : Color(red: 0.10, green: 0.10, blue: 0.13).opacity(0.065)
        GeometryReader { geo in
            if geo.size.width > 0, geo.size.height > 0, let mask = Self.maskImage(for: geo.size) {
                Image(nsImage: mask)
                    .renderingMode(.template)
                    .resizable()
                    .foregroundStyle(dotColor)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Buttons

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(OB.primaryForeground)
            .padding(.horizontal, 20)
            .frame(height: 36)
            .background {
                Capsule().fill(OB.primaryGradient)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75).mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center)))
            }
            .shadow(color: .black.opacity(enabled ? 0.35 : 0), radius: 9, y: 4)
            .opacity(enabled ? 1 : 0.38)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct GlassCapsuleStyle: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 12.5 : 14, weight: .semibold))
            .foregroundStyle(OB.text)
            .padding(.horizontal, small ? 14 : 20)
            .frame(height: small ? 28 : 36)
            .glassEffect(.regular.interactive(), in: .capsule)
            .background(OB.text.opacity(0.07), in: .capsule)
            .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct PrimaryButton: View {
    let title: LocalizedStringKey
    var symbol: String?
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).accessibilityHidden(true) }
                Text(title)
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(!enabled)
    }
}

// MARK: - Status pill

enum PillKind {
    case needed, waiting, granted, downloading, notDownloaded, ready, denied

    /// Already localized, so it can also be read out in an accessibility label.
    var label: String {
        switch self {
        case .needed: String(localized: "Needed", comment: "Status pill: the user still has to grant this permission or download this model.")
        case .waiting: String(localized: "Waiting for System Settings", comment: "Status pill: the user was sent to System Settings and Corvanib is waiting for the switch.")
        case .granted: String(localized: "Granted", comment: "Status pill: the permission was granted.")
        case .downloading: String(localized: "Downloading", comment: "Status pill: the model is downloading.")
        case .notDownloaded: String(localized: "Not downloaded", comment: "Status pill: the model has not been downloaded yet.")
        case .ready: String(localized: "Ready", comment: "Status pill: the model is downloaded and ready to use.")
        case .denied: String(localized: "Denied", comment: "Status pill: the permission was refused.")
        }
    }
}

struct Spinner: View {
    var color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false
    var body: some View {
        Circle().trim(from: 0, to: 0.78)
            .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: 11, height: 11)
            .rotationEffect(.degrees(spinning && !reduceMotion ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spinning = true }
            }
    }
}

struct StatusPill: View {
    let kind: PillKind
    private var dotColor: Color {
        switch kind {
        case .granted, .ready: .corvanibGreen
        case .waiting: .corvanibAmber
        case .downloading: .corvanibAccent
        case .denied: .red
        case .needed, .notDownloaded: OB.tertiary
        }
    }
    private var textColor: Color {
        switch kind {
        case .granted, .ready: OB.greenText
        case .waiting: OB.amberText
        case .downloading: OB.accentText
        case .denied: .red
        case .needed, .notDownloaded: OB.secondary
        }
    }
    var body: some View {
        HStack(spacing: 5.5) {
            switch kind {
            case .granted, .ready, .denied:
                Circle().fill(dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
            case .waiting, .downloading:
                Spinner(color: textColor).accessibilityHidden(true)
            case .needed, .notDownloaded:
                Circle().strokeBorder(dotColor, lineWidth: 1.25).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            Text(kind.label).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(textColor)
        .animation(.easeOut(duration: 0.2), value: kind.label)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(kind.label)")
    }
}

// MARK: - Layout pieces

struct StepHeader: View {
    let symbol: String
    var customIcon: AnyView?
    let eyebrow: LocalizedStringKey
    let title: LocalizedStringKey
    var pill: PillKind?

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [.corvanibAccent.opacity(0.30), .corvanibAccentDeep.opacity(0.14)], startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.corvanibAccent.opacity(0.35), lineWidth: 1)
                if let customIcon { customIcon } else {
                    Image(systemName: symbol).font(.system(size: 24, weight: .regular)).foregroundStyle(Color.corvanibAccent)
                }
            }
            .frame(width: 56, height: 56)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(eyebrow).textCase(.uppercase).font(.system(size: 11.5, weight: .semibold)).tracking(0.6).foregroundStyle(OB.tertiary)
                Text(title).font(.system(size: 28, weight: .bold)).tracking(-0.6).foregroundStyle(OB.text)
            }
            Spacer(minLength: 12)
            if let pill { StatusPill(kind: pill) }
        }
    }
}

struct Lead: View {
    let text: Text
    init(_ text: Text) { self.text = text }
    init(_ key: LocalizedStringKey) { self.text = Text(key) }
    var body: some View {
        text.font(.system(size: 15)).foregroundStyle(OB.secondary).lineSpacing(3.5)
            .frame(maxWidth: 600, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    func obCard(radius: CGFloat = 18, tint: Color? = nil) -> some View {
        glassEffect(tint.map { .regular.tint($0) } ?? .regular, in: .rect(cornerRadius: radius))
            .background(OB.cardFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
    }
}

struct IconChip: View {
    let symbol: String
    var size: CGFloat = 34
    var radius: CGFloat = 10
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(Color.corvanibAccent)
            .frame(width: size, height: size)
            .background(Color.corvanibAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .accessibilityHidden(true)
    }
}

enum StepMark { case done, current, future }

struct NumberedStep: View {
    let number: Int
    let mark: StepMark
    let text: Text
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                switch mark {
                case .done:
                    Circle().fill(Color.corvanibGreen)
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                case .current:
                    Circle().fill(Color.corvanibAccent).overlay(Circle().stroke(Color.corvanibAccent.opacity(0.28), lineWidth: 3))
                    Text(verbatim: String(number)).font(.system(size: 11.5, weight: .bold)).foregroundStyle(OB.primaryForeground)
                case .future:
                    Circle().fill(OB.cardFill).overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 1))
                    Text(verbatim: String(number)).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(OB.secondary)
                }
            }
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
            text.font(.system(size: 14.5)).foregroundStyle(mark == .future ? OB.secondary : OB.text)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.top, 1.5)
        }
    }
}

struct Stepper: View {
    let current: Int
    let count: Int
    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index == current ? AnyShapeStyle(OB.primaryGradient) : index < current ? AnyShapeStyle(Color.corvanibAccent.opacity(0.62)) : AnyShapeStyle(OB.track))
                    .frame(width: index == current ? 24 : 7, height: 7)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

struct Keycap: View {
    let label: String
    var symbol: String?
    var active = false
    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .regular)).foregroundStyle(OB.secondary).accessibilityHidden(true) }
            Text(label).font(.system(size: 20, weight: .semibold)).foregroundStyle(OB.text)
        }
        .padding(.horizontal, 16)
        .frame(minWidth: 58, minHeight: 46)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(active ? Color.corvanibAccent : .clear, lineWidth: 1.5))
        .shadow(color: active ? Color.corvanibAccent.opacity(0.35) : .clear, radius: 8)
    }
}

/// Stylised mini System Settings window used on the permission screens.
struct SettingsIllustration: View {
    let pane: LocalizedStringKey
    var caption: LocalizedStringKey = "Allow the apps below to control your computer."
    let corvanibOn: Bool
    var highlight = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(OB.text.opacity(0.18)).frame(width: 7, height: 7) }
                Text("Privacy & Security").font(.system(size: 12)).foregroundStyle(OB.secondary).lineLimit(1).fixedSize().padding(.leading, 2)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(OB.tertiary)
                Text(pane).font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.text).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 36)
            Divider().opacity(0.4)
            VStack(alignment: .leading, spacing: 8) {
                Text(caption).font(.system(size: 11.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    row(name: "Terminal", on: false, icon: AnyView(RoundedRectangle(cornerRadius: 5).fill(OB.text.opacity(0.85).opacity(0.18))))
                    row(name: "Corvanib", on: corvanibOn, bold: true, tag: !corvanibOn && highlight, focused: highlight, icon: AnyView(Image("CorvanibBrandMark").resizable()))
                    row(name: "Script Editor", on: true, icon: AnyView(RoundedRectangle(cornerRadius: 5).fill(OB.text.opacity(0.22))))
                }
                .background(OB.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
            }
            .padding(12)
        }
        .frame(width: 296)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .accessibilityHidden(true)
    }

    private func row(name: String, on: Bool, bold: Bool = false, tag: Bool = false, focused: Bool = false, icon: AnyView) -> some View {
        HStack(spacing: 10) {
            icon.frame(width: 20, height: 20)
            Text(name).font(.system(size: 13, weight: bold ? .semibold : .regular)).foregroundStyle(bold ? OB.text : OB.secondary)
            Spacer()
            if tag {
                Text("Turn on").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(OB.accentText)
            }
            MiniToggle(on: on)
        }
        .padding(.horizontal, 10).frame(height: 35)
        .background {
            if focused { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.corvanibAccent.opacity(0.10)) }
        }
        .overlay {
            if focused { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.corvanibAccent.opacity(0.7), lineWidth: 1.2) }
        }
    }
}

struct MiniToggle: View {
    let on: Bool
    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? Color.corvanibGreen : OB.text.opacity(0.16)).frame(width: 36, height: 21)
            Circle().fill(.white).frame(width: 17, height: 17).padding(2).shadow(color: .black.opacity(0.2), radius: 1.5, y: 1)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: on)
    }
}

/// Dark glass listening capsule; the real dictation HUD can reuse this.
struct ListeningHUD: View {
    let level: Float
    let label: LocalizedStringKey
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.corvanibBone).frame(width: 9, height: 9).shadow(color: .corvanibBone.opacity(0.65), radius: 4).accessibilityHidden(true)
            LevelBars(level: level, color: .corvanibBone)
            Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 16).frame(height: 40)
        .background(.black.opacity(0.78), in: .capsule)
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.42), radius: 12, y: 6)
    }
}

struct LevelBars: View {
    let level: Float
    var count = 11
    var color: Color = .corvanibAccent
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<count, id: \.self) { index in
                let shape = CGFloat(0.35 + 0.65 * abs(sin(Double(index) * 0.9 + 0.6)))
                Capsule().fill(color)
                    .frame(width: 2.5, height: max(3, 20 * CGFloat(min(1, level * 1.4)) * shape))
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

/// Equal-width segmented choice in the onboarding style; the system segmented control sizes itself to its labels.
struct ChoiceControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: KeyPath<Option, String>
    var width: CGFloat = 372
    var enabled = true

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(option[keyPath: label])
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(selected ? OB.primaryForeground : OB.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity).frame(height: 28)
                        .background(selected ? Color.corvanibAccent : .clear, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3).frame(width: width)
        .background(OB.text.opacity(0.07), in: .capsule)
        .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 1))
        .animation(.easeOut(duration: 0.18), value: selection)
        .opacity(enabled ? 1 : 0.5).allowsHitTesting(enabled)
    }
}
