import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Dual-Channel Bayer Dot-Matrix Audio Wave

/// Compact 4×4 Bayer-dithered audio visualizer for Murder Mode's dual-channel telemetry strip.
/// Adapts crisply to both Light (obsidian/deep emerald) and Dark (bone/bright emerald) appearances.
struct DualChannelDitherWave: View {
    enum Tint {
        case primary
        case emerald
    }

    let level: Float
    var tint: Tint = .primary
    var isInactive: Bool = false
    var debugChannel: Int = 0
    var dotPitch: CGFloat = 2.0

    @State private var dynamics = ChannelWaveDynamics()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            let effectiveLevel: Float = isInactive ? 0 : (Self.debugLevel(at: now, channel: debugChannel) ?? level)
            let frame = dynamics.step(rawLevel: effectiveLevel, time: now, reduceMotion: reduceMotion)

            Canvas(opaque: false, rendersAsynchronously: false) { canvas, size in
                drawMatrix(in: &canvas, size: size, frame: frame)
            }
        }
        .accessibilityHidden(true)
    }

    private func drawMatrix(in canvas: inout GraphicsContext, size: CGSize, frame: ChannelWaveDynamics.Frame) {
        let pitch = dotPitch
        let cols = max(1, Int(floor(size.width / pitch)))
        let rows = max(1, Int(floor(size.height / pitch)))
        guard cols > 1, rows > 1 else { return }

        let gridW = CGFloat(cols) * pitch
        let gridH = CGFloat(rows) * pitch
        let originX = (size.width - gridW) / 2
        let originY = (size.height - gridH) / 2

        let amp = isInactive ? 0 : frame.amplitude
        let phase = frame.phase
        let active = isInactive ? 0 : frame.speechActivity

        let t1 = 0.145 + 0.03 * amp
        let t2 = 0.130 + 0.02 * amp
        let idleRipple = isInactive ? 0.0 : 0.055 * (1.0 - active)
        let ribbonAmp = idleRipple + amp * 0.90

        var bgPath = Path()
        var faintPath = Path()
        var midPath = Path()
        var brightPath = Path()
        var peakPath = Path()

        let rBg = pitch * 0.22
        let rFaint = pitch * 0.27
        let rMid = pitch * 0.32
        let rBright = pitch * 0.36
        let rPeak = pitch * 0.40

        let phaseOffset = debugChannel == 0 ? 0.0 : 1.7

        for c in 0..<cols {
            let u = (Double(c) + 0.5) / Double(cols)
            let edgeSin = sin(Double.pi * u)
            let env = pow(edgeSin, 0.88)
            let braidMod = 0.88 + 0.12 * sin(u * .pi * 3.0 + phase * 0.4 + phaseOffset)

            let w1 =  env * ribbonAmp * braidMod * 0.92 * sin(u * .pi * 2.0 * 1.9 - phase * 1.15 + phaseOffset)
            let w2 = -env * ribbonAmp * (0.20 + 0.80 * active) * 0.84 * sin(u * .pi * 2.0 * 1.55 + phase * 0.98 + 0.65)

            let cx = originX + (CGFloat(c) + 0.5) * pitch

            for r in 0..<rows {
                let v = ((Double(r) + 0.5) / Double(rows)) * 2.0 - 1.0
                let cy = originY + (CGFloat(r) + 0.5) * pitch

                let d1 = (v - w1) / t1
                let d2 = (v - w2) / t2

                let e1 = exp(-(d1 * d1))
                let e2 = exp(-(d2 * d2)) * (0.30 + 0.65 * active)
                let energy = min(1.5, e1 + e2)
                let threshold = Self.bayer4[r & 3][c & 3]

                if energy >= 1.08 {
                    peakPath.addEllipse(in: CGRect(x: cx - rPeak, y: cy - rPeak, width: rPeak * 2, height: rPeak * 2))
                } else if energy >= 0.60 {
                    brightPath.addEllipse(in: CGRect(x: cx - rBright, y: cy - rBright, width: rBright * 2, height: rBright * 2))
                } else if energy >= 0.15 {
                    let norm = (energy - 0.15) / 0.45
                    if norm > threshold {
                        if norm > 0.65 {
                            brightPath.addEllipse(in: CGRect(x: cx - rBright * 0.9, y: cy - rBright * 0.9, width: rBright * 1.8, height: rBright * 1.8))
                        } else {
                            midPath.addEllipse(in: CGRect(x: cx - rMid, y: cy - rMid, width: rMid * 2, height: rMid * 2))
                        }
                    } else if norm > threshold * 0.55 {
                        faintPath.addEllipse(in: CGRect(x: cx - rFaint, y: cy - rFaint, width: rFaint * 2, height: rFaint * 2))
                    } else if edgeSin > 0.16 {
                        bgPath.addEllipse(in: CGRect(x: cx - rBg, y: cy - rBg, width: rBg * 2, height: rBg * 2))
                    }
                } else if edgeSin > 0.16 && (edgeSin > 0.42 || threshold < edgeSin * 2.0) {
                    bgPath.addEllipse(in: CGRect(x: cx - rBg, y: cy - rBg, width: rBg * 2, height: rBg * 2))
                }
            }
        }

        let baseColor: Color
        let peakColor: Color
        let dimFactor: Double = isInactive ? 0.45 : 1.0
        switch (tint, colorScheme) {
        case (.primary, .dark):
            baseColor = Color.corvanibBone
            peakColor = .white
        case (.primary, _):
            baseColor = Color(red: 0.110, green: 0.106, blue: 0.129)
            peakColor = Color(red: 0.04, green: 0.04, blue: 0.06)
        case (.emerald, .dark):
            baseColor = Color.corvanibGreen
            peakColor = Color(red: 0.78, green: 0.98, blue: 0.89)
        case (.emerald, _):
            baseColor = Color(red: 0.06, green: 0.47, blue: 0.31)
            peakColor = Color(red: 0.03, green: 0.34, blue: 0.21)
        }

        canvas.fill(bgPath, with: .color(baseColor.opacity(0.08 * dimFactor)))
        canvas.fill(faintPath, with: .color(baseColor.opacity(0.24 * dimFactor)))
        canvas.fill(midPath, with: .color(baseColor.opacity(0.54 * dimFactor)))
        canvas.fill(brightPath, with: .color(baseColor.opacity(0.86 * dimFactor)))
        canvas.fill(peakPath, with: .color(peakColor.opacity(dimFactor)))
    }

    private static func debugLevel(at time: TimeInterval, channel: Int) -> Float? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-obMurderModeLive") else { return nil }
        if channel == 0 {
            let gate = sin(time * 0.9 + 0.5) > -0.45 ? 1.0 : 0.42
            let syllable = max(0.32, sin(time * 5.8) * 0.36 + sin(time * 2.9 + 0.7) * 0.28 + 0.52)
            return Float(min(0.88, gate * syllable * 0.80))
        } else {
            let gate = sin(time * 0.85 + 2.2) > -0.55 ? 1.0 : 0.52
            let syllable = max(0.38, sin(time * 6.4 + 1.1) * 0.38 + sin(time * 3.3 + 0.4) * 0.30 + 0.56)
            return Float(min(0.94, gate * syllable * 0.86))
        }
        #else
        return nil
        #endif
    }
}

private final class ChannelWaveDynamics {
    struct Frame {
        let amplitude: Double
        let speechActivity: Double
        let phase: Double
    }

    private var lastTime: TimeInterval?
    private var fastAmp: Double = 0
    private var slowAmp: Double = 0
    private var rollingPeak: Double = 0.18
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
            rollingPeak = max(0.16, rollingPeak + (0.16 - rollingPeak) * (1.0 - exp(-dt * 0.35)))
        }

        let normalized = min(1.0, gated / max(0.16, rollingPeak))
        let target = pow(normalized, 0.58)

        let rate = target > fastAmp ? (1.0 - exp(-dt * 42.0)) : (1.0 - exp(-dt * 10.0))
        fastAmp += (target - fastAmp) * rate
        slowAmp += (fastAmp - slowAmp) * (1.0 - exp(-dt * 5.0))

        let speed = reduceMotion ? 0.45 : (1.6 + slowAmp * 6.4)
        phase += dt * speed

        let activity = min(1.0, max(0.0, (fastAmp - 0.02) / 0.22))
        return Frame(amplitude: fastAmp, speechActivity: activity, phase: phase)
    }
}

// MARK: - Inline Speaker Rename Popover

struct SpeakerRenamePopover: View {
    let speaker: MeetingSpeakerID
    let currentName: String
    let onCommit: (String) -> Void
    let onDismiss: () -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(
        speaker: MeetingSpeakerID,
        currentName: String,
        onCommit: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.speaker = speaker
        self.currentName = currentName
        self.onCommit = onCommit
        self.onDismiss = onDismiss
        _draft = State(initialValue: currentName)
    }

    var body: some View {
        let style = MurderUI.speakerStyle(for: speaker)
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Circle()
                    .fill(style.dot)
                    .frame(width: 8, height: 8)
                Text("Rename Speaker")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(OB.text)
                Spacer()
                Text(verbatim: speaker.defaultDisplayName)
                    .font(.system(size: 11))
                    .foregroundStyle(OB.tertiary)
            }

            TextField("Speaker name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13))
                .focused($isFocused)
                .onSubmit { commit() }

            HStack(spacing: 8) {
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) != speaker.defaultDisplayName {
                    Button("Reset") {
                        onCommit(speaker.defaultDisplayName)
                        onDismiss()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OB.secondary)
                }

                Spacer()

                Button("Cancel") { onDismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OB.secondary)
                    .keyboardShortcut(.cancelAction)

                Button("Save") { commit() }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 256)
        .onAppear { isFocused = true }
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        onCommit(trimmed.isEmpty ? speaker.defaultDisplayName : trimmed)
        onDismiss()
    }
}

// MARK: - Editorial Two-Column Turn Row

struct EditorialTurnRow: View {
    let turn: MeetingTurn
    let speakerName: String
    var highlightQuery: String = ""
    let onRenameSpeaker: (String) -> Void
    let onCopyQuote: () -> Void
    let onAddToDictionary: () -> Void

    @State private var hovering = false
    @State private var hoveringSpeaker = false
    @State private var showRenamePopover = false
    @State private var copiedQuote = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tentativePulse = false

    var body: some View {
        let style = MurderUI.speakerStyle(for: turn.speaker)

        HStack(alignment: .top, spacing: 18) {
            // Left rail (118 pt): clickable colored speaker label + monospaced timestamp beneath.
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    showRenamePopover = true
                } label: {
                    Text(verbatim: speakerName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(style.foreground)
                        .underline(hoveringSpeaker, color: style.foreground.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveringSpeaker = $0 }
                .help("Click to rename \(speakerName)")
                .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                    SpeakerRenamePopover(
                        speaker: turn.speaker,
                        currentName: speakerName,
                        onCommit: onRenameSpeaker,
                        onDismiss: { showRenamePopover = false }
                    )
                }

                Text(verbatim: MeetingDocument.formatTimestamp(turn.startSeconds))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(OB.tertiary)
            }
            .frame(width: 118, alignment: .leading)
            .padding(.top, 1.5)

            // Right column: clean selectable editorial text + fixed-slot hover actions (zero text reflow on hover).
            let showActions = (hovering || copiedQuote) && !turn.isTentative
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    highlightedText
                        .font(.system(size: 14.5))
                        .foregroundStyle(OB.text)
                        .lineSpacing(5.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if turn.isTentative {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(style.dot.opacity(tentativePulse ? 0.35 : 0.9))
                                .frame(width: 5.5, height: 5.5)
                            Text("Listening · refining speaker…")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(OB.tertiary)
                        }
                        .onAppear {
                            guard !reduceMotion else { return }
                            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                                tentativePulse = true
                            }
                        }
                    }
                }
                .opacity(turn.isTentative ? 0.68 : 1.0)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 2) {
                    Button {
                        onCopyQuote()
                        copiedQuote = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copiedQuote = false
                        }
                    } label: {
                        Image(systemName: copiedQuote ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(copiedQuote ? OB.greenText : OB.secondary)
                            .frame(width: 24, height: 22)
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Copy timestamped quote")

                    Button(action: onAddToDictionary) {
                        Image(systemName: "text.book.closed")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(OB.secondary)
                            .frame(width: 24, height: 22)
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Add a word from this turn to Dictionary…")
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(OB.cardFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
                .opacity(showActions ? 1 : 0)
                .allowsHitTesting(showActions)
                .accessibilityHidden(!showActions)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(hovering ? MurderUI.rowHover : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
    }

    private var highlightedText: Text {
        let query = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return Text(verbatim: turn.text) }

        var attributed = AttributedString(turn.text)
        var searchRange = attributed.startIndex..<attributed.endIndex
        while let found = attributed[searchRange].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed[found].backgroundColor = Color.corvanibAmber.opacity(0.32)
            attributed[found].foregroundColor = OB.text
            searchRange = found.upperBound..<attributed.endIndex
        }
        return Text(attributed)
    }
}

// MARK: - Inline Editable Title

private struct InlineEditableTitle: View {
    let title: String
    let fontSize: CGFloat
    let tracking: CGFloat
    let onCommit: (String) -> Void

    @State private var isEditing = false
    @State private var draft = ""
    @State private var hovering = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField("Meeting title", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: fontSize, weight: .bold))
                    .tracking(tracking)
                    .foregroundStyle(OB.text)
                    .focused($fieldFocused)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(MurderUI.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.corvanibAccent.opacity(0.45), lineWidth: 1)
                    )
                    .onSubmit { finishEditing(save: true) }
                    .onExitCommand { finishEditing(save: false) }
                    .onChange(of: fieldFocused) { _, focused in
                        if !focused && isEditing { finishEditing(save: true) }
                    }
            } else {
                Button {
                    draft = title
                    isEditing = true
                    fieldFocused = true
                } label: {
                    HStack(spacing: 7) {
                        Text(verbatim: title)
                            .font(.system(size: fontSize, weight: .bold))
                            .tracking(tracking)
                            .foregroundStyle(OB.text)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(OB.tertiary)
                            .opacity(hovering ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help("Click to rename meeting")
            }
        }
        .animation(.easeOut(duration: 0.14), value: hovering)
    }

    private func finishEditing(save: Bool) {
        defer { isEditing = false }
        guard save else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != title {
            onCommit(trimmed)
        }
    }
}

// MARK: - Conspiracy Workspace Header Chrome

private struct ConspiracySectionBadge: View {
    let section: String
    var isLive: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image("MurderModeIcon")
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .frame(width: 15, height: 15)

            Text("Conspiracy")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(OB.text.opacity(0.84))

            Text(verbatim: "·")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(OB.tertiary)

            HStack(spacing: 4.5) {
                if isLive {
                    Circle()
                        .fill(MurderUI.crimson)
                        .frame(width: 5.5, height: 5.5)
                }
                Text(verbatim: section)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isLive ? MurderUI.crimson : OB.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ConspiracyPrimaryCapsuleStyle: ButtonStyle {
    var height: CGFloat = 30
    var horizontalPadding: CGFloat = 14
    var tintOverride: Color? = nil

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tintOverride != nil ? .white : OB.primaryForeground)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background {
                Capsule()
                    .fill(
                        tintOverride.map { AnyShapeStyle($0) } ?? AnyShapeStyle(OB.primaryGradient)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                            .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    )
            }
            .shadow(color: .black.opacity(isEnabled ? 0.24 : 0), radius: 7, y: 2.5)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .brightness(configuration.isPressed ? -0.05 : 0)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ConspiracyGlassActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(OB.text)
            .padding(.horizontal, 13)
            .frame(height: 30)
            .glassEffect(.regular.interactive(), in: .capsule)
            .background(isHovered && !isDisabled ? MurderUI.surfaceHover : OB.cardFill, in: .capsule)
            .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct ConspiracyCircleButton: View {
    let systemImage: String
    let isActive: Bool
    let tooltip: LocalizedStringKey
    let accessibilityLabel: LocalizedStringKey
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? OB.primaryForeground : OB.text)
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(
                    isActive
                        ? AnyShapeStyle(Color.corvanibAccent)
                        : AnyShapeStyle(isHovered ? MurderUI.surfaceHover : OB.cardFill),
                    in: Circle()
                )
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct ConspiracyOverflowMenu<MenuContent: View>: View {
    let tooltip: LocalizedStringKey
    var isDisabled: Bool = false
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovered = false

    var body: some View {
        Menu {
            menuContent()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(OB.text)
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(isHovered && !isDisabled ? MurderUI.surfaceHover : OB.cardFill, in: Circle())
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 30, height: 30)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
    }
}

// MARK: - Live Recording Studio View

struct MurderModeLiveStudioView: View {
    @ObservedObject var controller: MurderModeController

    @State private var pinnedToBottom = true
    @State private var confirmDiscard = false
    @State private var recPulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var snapshot: MeetingLiveSnapshot? { controller.liveSnapshot }
    private var turns: [MeetingTurn] { snapshot?.turns ?? [] }
    private var title: String {
        snapshot?.title ?? String(localized: "Live Meeting", comment: "Fallback title shown while a meeting is starting up.")
    }
    private var speakerCount: Int {
        max(1, snapshot?.participants.count ?? 1)
    }
    private var isPaused: Bool { controller.recordingState == .paused }
    private var isFinalizing: Bool { controller.recordingState == .finalizing }
    private var isPreparing: Bool { controller.recordingState == .preparing }

    var body: some View {
        VStack(spacing: 0) {
            studioHeader
                .padding(.horizontal, 28)
                .padding(.top, 14)
                .padding(.bottom, 14)

            telemetryStrip
                .padding(.horizontal, 28)
                .padding(.bottom, 12)

            if controller.systemAudioSilentWarning {
                silentTapBanner
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            liveTranscriptCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.easeOut(duration: 0.22), value: controller.systemAudioSilentWarning)
        .confirmationDialog(
            "Discard this recording?",
            isPresented: $confirmDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Recording", role: .destructive) {
                controller.cancelAndDiscard()
            }
            Button("Keep Recording", role: .cancel) {}
        } message: {
            Text("The live transcript and temporary audio will be permanently deleted.")
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                recPulse = true
            }
        }
    }

    private var studioHeader: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                ConspiracySectionBadge(
                    section: String(localized: "Live Session", comment: "Section badge shown in the Conspiracy live recording studio header."),
                    isLive: !isPaused && !isFinalizing && !isPreparing
                )

                InlineEditableTitle(
                    title: title,
                    fontSize: 22,
                    tracking: -0.4,
                    onCommit: { controller.updateActiveTitle($0) }
                )

                HStack(spacing: 8) {
                    statusReadout

                    Text(verbatim: "·")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(OB.tertiary)

                    HStack(spacing: 5) {
                        Image(systemName: "person.2")
                            .font(.system(size: 11, weight: .medium))
                        Text("\(speakerCount) speakers")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(OB.secondary)
                }
            }

            Spacer(minLength: 16)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ConspiracyGlassActionButton(
                        title: isPaused ? "Resume" : "Pause",
                        systemImage: isPaused ? "play.fill" : "pause.fill",
                        isDisabled: isPreparing || isFinalizing
                    ) {
                        controller.pauseOrResume()
                    }

                    Button {
                        controller.stopAndSave()
                    } label: {
                        HStack(spacing: 6) {
                            if isFinalizing {
                                Spinner(color: OB.primaryForeground)
                            } else {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 10.5, weight: .bold))
                            }
                            Text(isFinalizing ? "Saving…" : "Stop & Save")
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .buttonStyle(ConspiracyPrimaryCapsuleStyle(height: 30, horizontalPadding: 14))
                    .disabled(isPreparing || isFinalizing)

                    ConspiracyOverflowMenu(tooltip: "More recording options", isDisabled: isFinalizing) {
                        Button(role: .destructive) {
                            confirmDiscard = true
                        } label: {
                            Label("Discard Recording…", systemImage: "trash")
                        }
                    }
                }
            }
            .layoutPriority(1)
        }
    }

    private var statusReadout: some View {
        let dotColor: Color = isPaused ? .corvanibAmber : (isFinalizing || isPreparing ? .corvanibAccent : MurderUI.crimson)
        let label: String = {
            if isPreparing { return String(localized: "PREPARING", comment: "Live studio badge while audio capture is initializing.") }
            if isFinalizing { return String(localized: "SAVING", comment: "Live studio badge while finalizing and saving Markdown.") }
            if isPaused { return String(localized: "PAUSED", comment: "Live studio badge when recording is paused.") }
            return String(localized: "REC", comment: "Live studio recording indicator badge.")
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .opacity(!isPaused && !isFinalizing && !reduceMotion ? (recPulse ? 0.45 : 1.0) : 1.0)
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(dotColor)
            Text(verbatim: controller.formattedElapsed)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(OB.text)
        }
    }

    private var telemetryStrip: some View {
        HStack(spacing: 0) {
            // Left channel: You (Microphone)
            HStack(spacing: 12) {
                Button {
                    controller.toggleMicMute()
                } label: {
                    Image(systemName: controller.isMicMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(controller.isMicMuted ? MurderUI.crimson : OB.text)
                        .frame(width: 30, height: 30)
                        .background(
                            controller.isMicMuted ? MurderUI.crimsonFill : OB.text.opacity(0.08),
                            in: Circle()
                        )
                        .overlay(
                            Circle().strokeBorder(
                                controller.isMicMuted ? MurderUI.crimsonStroke : OB.cardStroke,
                                lineWidth: 1
                            )
                        )
                }
                .buttonStyle(.plain)
                .help(controller.isMicMuted ? "Unmute your microphone" : "Mute your microphone")

                VStack(alignment: .leading, spacing: 1) {
                    Text("You")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(OB.text)
                    Text(verbatim: controller.isMicMuted ? String(localized: "Muted", comment: "Subtitle under You channel when mic is muted.") : controller.activeMicrophoneName)
                        .font(.system(size: 11))
                        .foregroundStyle(controller.isMicMuted ? MurderUI.crimson : OB.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 96, maxWidth: 148, alignment: .leading)
                .layoutPriority(1)

                DualChannelDitherWave(
                    level: controller.micLevel,
                    tint: .primary,
                    isInactive: controller.isMicMuted || isPaused || isFinalizing,
                    debugChannel: 0
                )
                .frame(minWidth: 80, maxWidth: .infinity)
                .frame(height: 30)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(width: 1, height: 30)

            // Right channel: Remote (System Audio)
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.corvanibGreen.opacity(0.14))
                        .overlay(Circle().strokeBorder(Color.corvanibGreen.opacity(0.30), lineWidth: 1))
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OB.greenText)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Remote")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(OB.text)
                    Text("System Audio")
                        .font(.system(size: 11))
                        .foregroundStyle(OB.tertiary)
                        .lineLimit(1)
                }
                .frame(minWidth: 74, maxWidth: 112, alignment: .leading)

                DualChannelDitherWave(
                    level: controller.remoteLevel,
                    tint: .emerald,
                    isInactive: isPaused || isFinalizing || controller.systemAudioSilentWarning,
                    debugChannel: 1
                )
                .frame(maxWidth: .infinity)
                .frame(height: 30)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 56)
        .obCard(radius: 14)
    }

    private var silentTapBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(OB.amberText)

            VStack(alignment: .leading, spacing: 2) {
                Text("No system audio detected")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(OB.text)
                Text("macOS delivered digital silence from the process tap. Enable System Audio Recording Only for Corvanib in System Settings.")
                    .font(.system(size: 12))
                    .foregroundStyle(OB.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            Button("Open System Settings") {
                controller.openSystemAudioSettings()
            }
            .buttonStyle(GlassCapsuleStyle(small: true))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .obCard(radius: 14, tint: .corvanibAmber.opacity(0.18))
    }

    private var liveTranscriptCanvas: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                if turns.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: isPreparing ? "hourglass" : "waveform")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(OB.tertiary)
                        Text(isPreparing ? "Starting local engines…" : "Listening for conversation…")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(OB.secondary)
                        Text("Speak into your microphone or start your call. Words appear here live and remote speakers separate automatically.")
                            .font(.system(size: 13))
                            .foregroundStyle(OB.tertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(32)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(turns) { turn in
                                EditorialTurnRow(
                                    turn: turn,
                                    speakerName: displayName(for: turn.speaker),
                                    onRenameSpeaker: { controller.renameSpeaker(turn.speaker, to: $0) },
                                    onCopyQuote: { controller.copyTurnQuote(turn) },
                                    onAddToDictionary: { controller.openQuickDictionary(for: turn) }
                                )
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("live-bottom-anchor")
                        }
                        .frame(maxWidth: 740, alignment: .leading)
                        .padding(.horizontal, 28)
                        .padding(.top, 18)
                        .padding(.bottom, 42)
                        .frame(maxWidth: .infinity)
                    }
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        let maxOffset = max(0, geometry.contentSize.height - geometry.containerSize.height)
                        return geometry.contentOffset.y >= maxOffset - 36
                    } action: { _, nearBottom in
                        pinnedToBottom = nearBottom
                    }
                    .onChange(of: turns.count) { _, _ in
                        guard pinnedToBottom else { return }
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("live-bottom-anchor", anchor: .bottom)
                        }
                    }
                    .onChange(of: turns.last?.text) { _, _ in
                        guard pinnedToBottom else { return }
                        proxy.scrollTo("live-bottom-anchor", anchor: .bottom)
                    }
                }

                if !pinnedToBottom && !turns.isEmpty {
                    Button {
                        pinnedToBottom = true
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("live-bottom-anchor", anchor: .bottom)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Jump to live")
                            Image(systemName: "arrow.down")
                                .font(.system(size: 11, weight: .bold))
                        }
                    }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.18), value: pinnedToBottom)
        }
    }

    private func displayName(for speaker: MeetingSpeakerID) -> String {
        snapshot?.participants.first(where: { $0.id == speaker })?.name ?? speaker.defaultDisplayName
    }
}

// MARK: - Saved Transcript Reader & Agent Handoff View

struct MurderModeTranscriptReaderView: View {
    @ObservedObject var controller: MurderModeController
    let document: MeetingDocument
    @Binding var isSearchVisible: Bool
    let onDeleteRequest: () -> Void

    @State private var copiedMarkdown = false
    @State private var copiedPath = false
    @FocusState private var searchFieldFocused: Bool

    private var participants: [MeetingParticipant] {
        if !document.participants.isEmpty { return document.participants }
        var result: [MeetingParticipant] = []
        var seen = Set<MeetingSpeakerID>()
        for turn in document.turns where seen.insert(turn.speaker).inserted {
            result.append(MeetingParticipant(id: turn.speaker))
        }
        return result
    }

    private var filteredTurns: [MeetingTurn] {
        let query = controller.transcriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return document.turns.filter { turn in
            if let filter = controller.speakerFilter, turn.speaker != filter { return false }
            if !query.isEmpty {
                let speaker = document.displayName(for: turn.speaker).lowercased()
                return turn.text.lowercased().contains(query) || speaker.contains(query)
            }
            return true
        }
    }

    private var metadataLine: String {
        var parts: [String] = [
            document.date.formatted(date: .abbreviated, time: .shortened),
            MeetingDocument.formatTimestamp(document.durationSeconds),
            String(localized: "\(document.wordCount) words", comment: "Word count in the transcript reader metadata line.")
        ]
        if !document.speechModel.isEmpty { parts.append(document.speechModel) }
        if !document.diarizerModel.isEmpty { parts.append(document.diarizerModel) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 28)
                .padding(.top, 14)
                .padding(.bottom, 14)

            if !participants.isEmpty && !controller.showRawMarkdown {
                participantStrip
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
            }

            if isSearchVisible {
                transcriptFindBar
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if controller.showRawMarkdown {
                rawMarkdownCanvas
            } else {
                formattedTranscriptCanvas
            }
        }
        .animation(.easeOut(duration: 0.16), value: isSearchVisible)
        .animation(.easeOut(duration: 0.16), value: controller.showRawMarkdown)
        .onChange(of: isSearchVisible) { _, visible in
            if visible { searchFieldFocused = true }
            else { controller.transcriptSearchQuery = "" }
        }
    }

    // MARK: Header & Agent Handoff Toolbar

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                ConspiracySectionBadge(
                    section: String(localized: "Transcript", comment: "Section badge shown in the Conspiracy transcript reader header.")
                )

                InlineEditableTitle(
                    title: document.title,
                    fontSize: 23,
                    tracking: -0.45,
                    onCommit: { controller.updateActiveTitle($0) }
                )

                Text(verbatim: metadataLine)
                    .font(.system(size: 12))
                    .foregroundStyle(OB.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    // Primary Agent Handoff CTA: Copy Markdown
                    Button {
                        guard controller.copyMarkdown() else { return }
                        copiedMarkdown = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.6))
                            copiedMarkdown = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: copiedMarkdown ? "checkmark" : "doc.on.clipboard")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(copiedMarkdown ? "Copied" : "Copy Markdown")
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .buttonStyle(
                        ConspiracyPrimaryCapsuleStyle(
                            height: 30,
                            horizontalPadding: 14,
                            tintOverride: copiedMarkdown ? Color.corvanibGreen : nil
                        )
                    )
                    .help("Copy full YAML + Markdown transcript (⌘⇧C)")

                    if copiedPath {
                        HStack(spacing: 4.5) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                            Text("Path copied")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(OB.greenText)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.corvanibGreen.opacity(0.14), in: .capsule)
                        .overlay(Capsule().strokeBorder(Color.corvanibGreen.opacity(0.30), lineWidth: 0.85))
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }

                    Spacer(minLength: 12)

                    viewModeToggle

                    ConspiracyCircleButton(
                        systemImage: "magnifyingglass",
                        isActive: isSearchVisible,
                        tooltip: "Find in transcript (⌘F)",
                        accessibilityLabel: "Find in transcript"
                    ) {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isSearchVisible.toggle()
                        }
                    }

                    ConspiracyOverflowMenu(tooltip: "More meeting actions") {
                        Button {
                            guard controller.copyFilePath() else { return }
                            withAnimation(.easeOut(duration: 0.16)) { copiedPath = true }
                            Task {
                                try? await Task.sleep(for: .seconds(1.6))
                                withAnimation(.easeOut(duration: 0.18)) { copiedPath = false }
                            }
                        } label: {
                            Label("Copy File Path", systemImage: "link")
                        }

                        Button {
                            controller.revealInFinder()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }

                        Button {
                            controller.openInDefaultEditor()
                        } label: {
                            Label("Open in Default App", systemImage: "arrow.up.forward.app")
                        }

                        Divider()

                        Button(role: .destructive, action: onDeleteRequest) {
                            Label("Move to Trash", systemImage: "trash")
                        }
                    }
                }
            }
            .animation(.easeOut(duration: 0.16), value: copiedPath)
        }
    }

    private var viewModeToggle: some View {
        HStack(spacing: 2) {
            segmentButton(title: "Formatted", selected: !controller.showRawMarkdown) {
                controller.showRawMarkdown = false
            }
            segmentButton(title: "Markdown", selected: controller.showRawMarkdown) {
                controller.showRawMarkdown = true
            }
        }
        .padding(3)
        .frame(height: 30)
        .glassEffect(.regular, in: .capsule)
        .background(OB.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
        .clipShape(Capsule())
    }

    private func segmentButton(title: LocalizedStringKey, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(selected ? OB.primaryForeground : OB.secondary)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(selected ? Color.corvanibAccent : .clear, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    // MARK: Participant Filter & Rename Strip

    private var participantStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Button {
                    controller.speakerFilter = nil
                } label: {
                    Text("All")
                        .font(.system(size: 12.5, weight: controller.speakerFilter == nil ? .semibold : .medium))
                        .foregroundStyle(controller.speakerFilter == nil ? OB.text : OB.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 25)
                        .background(
                            controller.speakerFilter == nil ? MurderUI.rowSelected : .clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)

                ForEach(participants) { participant in
                    ParticipantFilterItem(
                        participant: participant,
                        isSelected: controller.speakerFilter == participant.id,
                        isDimmed: controller.speakerFilter != nil && controller.speakerFilter != participant.id,
                        onToggleFilter: {
                            if controller.speakerFilter == participant.id {
                                controller.speakerFilter = nil
                            } else {
                                controller.speakerFilter = participant.id
                            }
                        },
                        onRename: { newName in
                            controller.renameSpeaker(participant.id, to: newName)
                        }
                    )
                }
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: In-Transcript Find Bar

    private var transcriptFindBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(OB.tertiary)

            TextField("Find in transcript…", text: $controller.transcriptSearchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(OB.text)
                .focused($searchFieldFocused)
                .onExitCommand { isSearchVisible = false }

            if !controller.transcriptSearchQuery.isEmpty && !controller.showRawMarkdown {
                Text("\(filteredTurns.count) turns")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(OB.tertiary)
            }

            Button {
                isSearchVisible = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(OB.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close find bar")
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(MurderUI.subtleSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MurderUI.hairline, lineWidth: 1)
        )
    }

    // MARK: Formatted Editorial Transcript Canvas

    private var formattedTranscriptCanvas: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if filteredTurns.isEmpty && (document.trailingMarkdown?.isEmpty ?? true) {
                    VStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(OB.tertiary)
                        Text(controller.transcriptSearchQuery.isEmpty ? "No transcript turns yet" : "No matching turns")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(OB.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else {
                    ForEach(filteredTurns) { turn in
                        EditorialTurnRow(
                            turn: turn,
                            speakerName: document.displayName(for: turn.speaker),
                            highlightQuery: controller.transcriptSearchQuery,
                            onRenameSpeaker: { controller.renameSpeaker(turn.speaker, to: $0) },
                            onCopyQuote: { controller.copyTurnQuote(turn) },
                            onAddToDictionary: { controller.openQuickDictionary(for: turn) }
                        )
                    }

                    if let trailing = document.trailingMarkdown, !trailing.isEmpty, controller.speakerFilter == nil {
                        trailingMarkdownCard(trailing)
                            .padding(.top, 18)
                    }
                }
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 18)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
    }

    private func trailingMarkdownCard(_ markdown: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(OB.secondary)
                Text("Appended Notes")
                    .textCase(.uppercase)
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.65)
                    .foregroundStyle(OB.tertiary)
            }

            Text(verbatim: markdown)
                .font(.system(size: 13.5))
                .foregroundStyle(OB.text)
                .lineSpacing(4.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .obCard(radius: 16)
    }

    // MARK: Raw Markdown Canvas

    private var rawMarkdownCanvas: some View {
        let content = controller.rawMarkdown.isEmpty ? MeetingMarkdownCodec.encode(document) : controller.rawMarkdown
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: content)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(OB.text)
                    .lineSpacing(4.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .obCard(radius: 16)
            }
            .frame(maxWidth: 780, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct ParticipantFilterItem: View {
    let participant: MeetingParticipant
    let isSelected: Bool
    let isDimmed: Bool
    let onToggleFilter: () -> Void
    let onRename: (String) -> Void

    @State private var hovering = false
    @State private var showRename = false

    var body: some View {
        let style = MurderUI.speakerStyle(for: participant.id)

        HStack(spacing: 4) {
            Button(action: onToggleFilter) {
                Text(verbatim: participant.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(style.foreground.opacity(isDimmed && !hovering ? 0.55 : 1.0))
                    .lineLimit(1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                showRename = true
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(hovering || isSelected ? style.foreground.opacity(0.85) : OB.tertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Rename \(participant.name)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .frame(height: 25)
        .background(
            isSelected ? style.background : (hovering ? MurderUI.rowHover : .clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { showRename = true }
        .popover(isPresented: $showRename, arrowEdge: .bottom) {
            SpeakerRenamePopover(
                speaker: participant.id,
                currentName: participant.name,
                onCommit: onRename,
                onDismiss: { showRename = false }
            )
        }
    }
}
