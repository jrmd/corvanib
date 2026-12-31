import SwiftUI

/// High-resolution Bayer-dithered dot-matrix audio visualizer with thin crisscrossing harmonic ribbons.
/// Collapses to a sleek horizontal spine in silence and unzips into braided loops with crisp negative space when speaking.
struct DitheredAudioWave: View {
    private let levelProvider: @MainActor () -> Float
    var dotPitch: CGFloat = 2.0
    var adaptiveAppearance: Bool = false
    @State private var state = WaveDynamics()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    #if !CORVANIB_HELPER
    init(controller: AppController, dotPitch: CGFloat = 2.0) {
        self.levelProvider = { controller.audioLevel }
        self.dotPitch = dotPitch
        self.adaptiveAppearance = false
    }
    #endif

    init(
        levelProvider: @escaping @MainActor () -> Float,
        dotPitch: CGFloat = 2.0,
        adaptiveAppearance: Bool = false
    ) {
        self.levelProvider = levelProvider
        self.dotPitch = dotPitch
        self.adaptiveAppearance = adaptiveAppearance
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
            let rawLevel = Self.debugLevel(at: now) ?? levelProvider()
            let frame = state.step(rawLevel: rawLevel, time: now, reduceMotion: reduceMotion)

            Canvas(opaque: false, rendersAsynchronously: true) { canvas, size in
                drawMatrix(in: &canvas, size: size, frame: frame, time: now)
            }
        }
    }

    private func drawMatrix(in canvas: inout GraphicsContext, size: CGSize, frame: WaveDynamics.Frame, time: TimeInterval) {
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

        // Keep each ribbon razor-thin (~1 bright dot + 1 dithered edge dot) so crisscrossing loops show crisp dark pockets.
        let t1 = 0.115 + 0.025 * amp
        let t2 = 0.105 + 0.020 * amp
        let t3 = 0.095 + 0.015 * amp

        // Idle whisper stays sleek on the centerline; voice unzips the ribbons generously across the height.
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
        let useRects = pitch <= 2.2
        let invT1 = 1.0 / t1
        let invT2 = 1.0 / t2
        let invT3 = 1.0 / t3
        let w2Scale = 0.35 + 0.60 * active
        let w3Scale = 0.15 + 0.58 * active
        let invCols = 1.0 / Double(cols)
        let invRows = 1.0 / Double(rows)

        @inline(__always)
        func addDot(to path: inout Path, cx: CGFloat, cy: CGFloat, r: CGFloat) {
            let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
            if useRects {
                path.addRect(rect)
            } else {
                path.addEllipse(in: rect)
            }
        }

        for c in 0..<cols {
            let u = (Double(c) + 0.5) * invCols
            let edgeSin = sin(Double.pi * u)
            // Taper ends cleanly into the centerline while keeping the central 80% wide open for braided loops.
            let env = pow(edgeSin, 0.90)
            // Secondary subtle standing-wave pinch modulation makes loops breathe organically.
            let braidMod = 0.88 + 0.12 * sin(u * .pi * 3.0 + phase * 0.35)

            // Three opposing crisscrossing ribbons that carve open distinct braided loops when speaking.
            let w1 =  env * ribbonAmp * braidMod * 0.94 * sin(u * .pi * 2.0 * 1.85 - phase * 1.15)
            let w2 = -env * ribbonAmp * (0.22 + 0.78 * active) * 0.90 * sin(u * .pi * 2.0 * 1.55 + phase * 0.96 + 0.55)
            let w3 =  env * ribbonAmp * (0.12 + 0.88 * active) * 0.68 * sin(u * .pi * 2.0 * 2.75 - phase * 1.65 + 2.05)

            let cx = originX + (CGFloat(c) + 0.5) * pitch

            for r in 0..<rows {
                let v = ((Double(r) + 0.5) * invRows) * 2.0 - 1.0
                let cy = originY + (CGFloat(r) + 0.5) * pitch

                let d1 = (v - w1) * invT1
                let d2 = (v - w2) * invT2
                let d3 = (v - w3) * invT3

                // Short-circuit exp() when |d| > 2.6 (exp(-6.76) ≈ 0.001, far below 0.14 visibility floor).
                let e1 = abs(d1) < 2.6 ? exp(-(d1 * d1)) : 0.0
                let e2 = abs(d2) < 2.6 ? exp(-(d2 * d2)) * w2Scale : 0.0
                let e3 = abs(d3) < 2.6 ? exp(-(d3 * d3)) * w3Scale : 0.0

                // Additive field: individual ribbons sit around 0.8–1.0, crossing nodes spike >1.2 for bright intersections.
                let energy = min(1.6, e1 + e2 + e3)
                let threshold = Self.bayer4[r & 3][c & 3]

                if energy >= 1.12 {
                    addDot(to: &peakPath, cx: cx, cy: cy, r: rPeak)
                } else if energy >= 0.62 {
                    addDot(to: &brightPath, cx: cx, cy: cy, r: rBright)
                } else if energy >= 0.14 {
                    let norm = (energy - 0.14) / 0.48
                    if norm > threshold {
                        if norm > 0.65 {
                            addDot(to: &brightPath, cx: cx, cy: cy, r: rBright * 0.92)
                        } else {
                            addDot(to: &midPath, cx: cx, cy: cy, r: rMid)
                        }
                    } else if norm > threshold * 0.58 {
                        addDot(to: &faintPath, cx: cx, cy: cy, r: rFaint)
                    } else if edgeSin > 0.12 {
                        addDot(to: &bgPath, cx: cx, cy: cy, r: rBg)
                    }
                } else if edgeSin > 0.12 {
                    // Subtle backlit dot grid visible inside the dark braided pockets.
                    if edgeSin > 0.35 || threshold < edgeSin * 2.2 {
                        addDot(to: &bgPath, cx: cx, cy: cy, r: rBg)
                    }
                }
            }
        }

        if adaptiveAppearance && colorScheme == .light {
            // Crisp obsidian ink dot tones for Light Liquid Glass surfaces.
            let ink = Color(red: 0.110, green: 0.106, blue: 0.129)
            let peakInk = Color(red: 0.045, green: 0.045, blue: 0.060)
            canvas.fill(bgPath, with: .color(ink.opacity(0.10)))
            canvas.fill(faintPath, with: .color(ink.opacity(0.26)))
            canvas.fill(midPath, with: .color(ink.opacity(0.58)))
            canvas.fill(brightPath, with: .color(ink.opacity(0.88)))
            canvas.fill(peakPath, with: .color(peakInk))
        } else {
            let bone = Color.corvanibBone
            canvas.fill(bgPath, with: .color(bone.opacity(0.09)))
            canvas.fill(faintPath, with: .color(bone.opacity(0.24)))
            canvas.fill(midPath, with: .color(bone.opacity(0.55)))
            canvas.fill(brightPath, with: .color(bone.opacity(0.86)))
            canvas.fill(peakPath, with: .color(.white))
        }
    }

    #if DEBUG
    private static let isDebugPreview: Bool = {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("-obIsland") || args.contains("-obCompactNotch") || args.contains("-obFloater")
    }()
    #endif

    private static func debugLevel(at time: TimeInterval) -> Float? {
        #if DEBUG
        guard isDebugPreview else { return nil }
        // Synthetic speech cadence with clear silent pauses and expressive syllable peaks.
        let gate = sin(time * 1.4) > -0.25 ? 1.0 : 0.0
        let syllable = max(0, sin(time * 6.5) * 0.5 + sin(time * 3.1) * 0.4 + 0.35)
        return Float(min(1, gate * syllable * 0.9))
        #else
        return nil
        #endif
    }
}

/// Adaptive auto-gain voice envelope and continuous phase integrator so normal speaking volume drives lush braided loops.
private final class WaveDynamics {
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

        // Light noise gate clears silent room floor without swallowing quiet desk-distance speech.
        let gated = max(0.0, Double(rawLevel) - 0.008)

        // Adaptive peak tracks the user's mic gain so quiet and loud microphones both fill the wave cleanly.
        if gated > rollingPeak {
            rollingPeak += (gated - rollingPeak) * (1.0 - exp(-dt * 10.0))
        } else {
            rollingPeak = max(0.14, rollingPeak + (0.14 - rollingPeak) * (1.0 - exp(-dt * 0.35)))
        }

        let normalized = min(1.0, gated / max(0.14, rollingPeak))
        // Generous lift curve so conversational speech reaches 70–95% height while silence stays flat at 0.
        let target = pow(normalized, 0.56)

        // Snappy attack on syllables and responsive release between words.
        let attackRate = 1.0 - exp(-dt * 48.0)
        let releaseRate = 1.0 - exp(-dt * 11.0)
        let rate = target > fastAmp ? attackRate : releaseRate
        fastAmp += (target - fastAmp) * rate

        let slowRate = 1.0 - exp(-dt * 5.0)
        slowAmp += (fastAmp - slowAmp) * slowRate

        // Flow speeds up noticeably while speaking and drifts calmly when silent.
        let speed = reduceMotion ? 0.65 : (1.8 + slowAmp * 7.2)
        phase += dt * speed

        let activity = min(1.0, max(0.0, (fastAmp - 0.02) / 0.22))
        return Frame(amplitude: fastAmp, speechActivity: activity, phase: phase)
    }
}
