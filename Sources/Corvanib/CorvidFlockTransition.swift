import SwiftUI

// MARK: - Pixel-Art Murder of Crows Screen Transition

/// Full-window 16-bit pixel-art flock of ravens/crows and Bayer-dithered ink sweep
/// that flies diagonally across Murder Mode whenever a new meeting starts.
struct CorvidFlockTransitionOverlay: View {
    let triggerToken: Int
    var species: CorvidSpecies = .carrionCrow

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeRun: FlockRun?

    /// Total runtime of the pixel-art flock sweep + trailing drifting feathers.
    static let totalDuration: TimeInterval = 1.38
    /// Moment the dense core of the murder + Bayer sweep covers the window — seam for swapping views.
    static let screenSwapDelay: TimeInterval = 0.36

    private static let birdImagesBySpecies: [CorvidSpecies: [Image]] = Dictionary(
        uniqueKeysWithValues: CorvidSpecies.allCases.map { sp in
            (sp, sp.allFlyingFrameAssetNames.map { Image($0).interpolation(.none) })
        }
    )

    private static let featherImagesBySpecies: [CorvidSpecies: [Image]] = Dictionary(
        uniqueKeysWithValues: CorvidSpecies.allCases.map { sp in
            (sp, sp.allFeatherAssetNames.map { Image($0).interpolation(.none) })
        }
    )

    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    var body: some View {
        ZStack {
            if let run = activeRun, !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                    let elapsed = max(0, timeline.date.timeIntervalSince(run.startDate))
                    Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                        guard elapsed <= Self.totalDuration else { return }
                        render(run: run, elapsed: elapsed, in: &context, size: size)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: triggerToken) { _, newValue in
            guard newValue > 0, !reduceMotion else { return }
            launchFlock(seed: UInt64(bitPattern: Int64(newValue)) ^ UInt64(Date().timeIntervalSinceReferenceDate * 1000))
        }
    }

    private func launchFlock(seed: UInt64) {
        let run = FlockRun(id: UUID(), startDate: Date(), flock: FlockChoreography.generate(seed: seed))
        activeRun = run
        let runID = run.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.totalDuration + 0.08))
            if activeRun?.id == runID {
                activeRun = nil
            }
        }
    }

    // MARK: - Frame Renderer

    private func render(run: FlockRun, elapsed: TimeInterval, in context: inout GraphicsContext, size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        let isDark = colorScheme == .dark

        let birdSprites = Self.birdImagesBySpecies[species] ?? []
        let featherSprites = Self.featherImagesBySpecies[species] ?? []
        let resolvedCrows = birdSprites.map { context.resolve($0) }
        let resolvedFeathers = featherSprites.map { context.resolve($0) }

        // 1. Far distant pixel flock
        for bird in run.flock.birds where bird.layer == .far {
            drawBird(bird, elapsed: elapsed, sprites: resolvedCrows, in: &context, size: size)
        }

        // 2. Signature Bayer 4x4 dithered ink wave sweeping diagonally with the core of the flock
        drawBayerSweep(elapsed: elapsed, in: &context, size: size, isDark: isDark)

        // 3. Tumbling pixel-art feathers in the slipstream
        for feather in run.flock.feathers {
            drawFeather(feather, elapsed: elapsed, sprites: resolvedFeathers, in: &context, size: size)
        }

        // 4. Midground main murder
        for bird in run.flock.birds where bird.layer == .mid {
            drawBird(bird, elapsed: elapsed, sprites: resolvedCrows, in: &context, size: size)
        }

        // 5. Huge foreground hero ravens sweeping past the lens
        for bird in run.flock.birds where bird.layer == .hero {
            drawBird(bird, elapsed: elapsed, sprites: resolvedCrows, in: &context, size: size)
        }
    }

    // MARK: - Bayer 4×4 Dithered Diagonal Sweep

    private func drawBayerSweep(elapsed: TimeInterval, in context: inout GraphicsContext, size: CGSize, isDark: Bool) {
        let t = elapsed / 0.80
        guard t > 0, t < 1 else { return }

        let env = sin(t * .pi)
        let peakDensity = 0.88 * pow(env, 0.72)
        guard peakDensity > 0.04 else { return }

        let step: CGFloat = 8
        let cols = Int(ceil(size.width / step))
        let rows = Int(ceil(size.height / step))

        // Normalized diagonal coordinate s = (nx + (1 - ny)) * 0.5 runs from 0 (bottom-left) to 1 (top-right)
        let waveCenter = -0.22 + t * 1.44
        let halfWidth = 0.24

        var darkPath = Path()
        let invW = 1.0 / Double(max(1, size.width))
        let invH = 1.0 / Double(max(1, size.height))
        let widthD = Double(max(1, size.width))
        let stepD = Double(step)

        for r in 0..<rows {
            let y = CGFloat(r) * step
            let ny = Double(y) * invH
            let bayerRow = Self.bayer4[r & 3]
            // diag = (nx + 1 - ny) * 0.5 in [waveCenter - halfWidth, waveCenter + halfWidth]
            // => nx in [2*(waveCenter - halfWidth) - (1 - ny), 2*(waveCenter + halfWidth) - (1 - ny)]
            let oneMinusNy = 1.0 - ny
            let minNx = 2.0 * (waveCenter - halfWidth) - oneMinusNy
            let maxNx = 2.0 * (waveCenter + halfWidth) - oneMinusNy
            let cStart = max(0, Int(floor(minNx * widthD / stepD)))
            let cEnd = min(cols - 1, Int(ceil(maxNx * widthD / stepD)))
            guard cStart <= cEnd else { continue }
            for c in cStart...cEnd {
                let x = CGFloat(c) * step
                let nx = Double(x) * invW
                let diag = (nx + oneMinusNy) * 0.5
                let dist = abs(diag - waveCenter)
                guard dist < halfWidth else { continue }

                let falloff = cos((dist / halfWidth) * (.pi * 0.5))
                let density = peakDensity * falloff * falloff
                if density > bayerRow[c & 3] {
                    darkPath.addRect(CGRect(x: x, y: y, width: step, height: step))
                }
            }
        }

        let inkColor = isDark
            ? Color(red: 0.03, green: 0.03, blue: 0.045).opacity(0.62)
            : Color(red: 0.08, green: 0.075, blue: 0.10).opacity(0.32)
        context.fill(darkPath, with: .color(inkColor))
    }

    // MARK: - Pixel-Art Crow Drawing

    private func drawBird(
        _ bird: CrowActor,
        elapsed: TimeInterval,
        sprites: [GraphicsContext.ResolvedImage],
        in context: inout GraphicsContext,
        size: CGSize
    ) {
        let localT = (elapsed - bird.delay) / bird.duration
        guard localT >= -0.05, localT <= 1.08 else { return }

        let u = min(1.08, max(-0.05, localT))
        let pos = bird.position(at: u, in: size)
        let nextPos = bird.position(at: u + 0.015, in: size)
        let heading = atan2(nextPos.y - pos.y, nextPos.x - pos.x)
        // Gentle damped bank angle keeps pixel art crisp while following the swooping arc
        let bankAngle = heading * 0.42

        let fadeIn = min(1.0, max(0.0, (localT + 0.04) / 0.08))
        let fadeOut = min(1.0, max(0.0, (1.06 - localT) / 0.11))
        let alpha = bird.opacity * fadeIn * fadeOut
        guard alpha > 0.01 else { return }

        let frameIndex = Int(floor(elapsed * bird.frameRate + bird.frameOffset)) % sprites.count
        let sprite = sprites[(frameIndex + sprites.count) % sprites.count]

        let drawSize: CGFloat = bird.layer == .hero
            ? bird.size * (0.88 + 0.24 * sin(min(1, max(0, u)) * .pi))
            : bird.size

        // Subtle trailing afterimage behind fast foreground hero ravens
        if bird.layer == .hero {
            let trailPos = bird.position(at: u - 0.026, in: size)
            let prevSprite = sprites[(frameIndex + sprites.count - 1) % sprites.count]
            drawSprite(prevSprite, at: trailPos, size: drawSize * 0.97, angle: bankAngle, alpha: alpha * 0.18, in: &context)
        }

        drawSprite(sprite, at: pos, size: drawSize, angle: bankAngle, alpha: alpha, in: &context)
    }

    // MARK: - Pixel-Art Feather Drawing

    private func drawFeather(
        _ f: DriftingFeather,
        elapsed: TimeInterval,
        sprites: [GraphicsContext.ResolvedImage],
        in context: inout GraphicsContext,
        size: CGSize
    ) {
        let dt = elapsed - f.spawnTime
        guard dt >= 0, dt <= f.lifetime else { return }

        let u = dt / f.lifetime
        let burst = 1.0 - exp(-dt * 4.2)
        let driftX = f.burstDX * burst + f.driftX * dt + sin(dt * f.flutterFreq + f.phase) * f.flutterAmp
        let driftY = f.burstDY * burst + f.gravityY * dt * dt * 0.5 + cos(dt * f.flutterFreq * 0.8 + f.phase) * (f.flutterAmp * 0.35)

        let pos = CGPoint(
            x: f.originX * size.width + CGFloat(driftX),
            y: f.originY * size.height + CGFloat(driftY)
        )

        let fadeIn = min(1.0, dt / 0.07)
        let fadeOut = 1.0 - pow(max(0, (u - 0.56) / 0.44), 1.6)
        let alpha = f.opacity * fadeIn * max(0, fadeOut)
        guard alpha > 0.01 else { return }

        let angle = f.initialAngle + f.spin * dt + sin(dt * f.flutterFreq + f.phase) * 0.42
        let sprite = sprites[f.variant % sprites.count]

        drawSprite(sprite, at: pos, size: f.size, angle: angle, alpha: alpha, in: &context)
    }

    private func drawSprite(
        _ sprite: GraphicsContext.ResolvedImage,
        at position: CGPoint,
        size: CGFloat,
        angle: Double,
        alpha: Double,
        in context: inout GraphicsContext
    ) {
        var copy = context
        copy.opacity = alpha
        copy.translateBy(x: position.x, y: position.y)
        copy.rotate(by: .radians(angle))
        let rect = CGRect(x: -size * 0.5, y: -size * 0.5, width: size, height: size)
        copy.draw(sprite, in: rect)
    }
}

// MARK: - Choreography & Procedural Flock Data

private struct FlockRun: Identifiable {
    let id: UUID
    let startDate: Date
    let flock: FlockChoreography
}

private enum DepthLayer {
    case far
    case mid
    case hero
}

private struct CrowActor {
    let layer: DepthLayer
    let start: CGPoint     // normalized window coords (offscreen <0 or >1)
    let control: CGPoint   // quadratic Bezier swoop control point
    let end: CGPoint       // normalized exit point
    let delay: TimeInterval
    let duration: TimeInterval
    let size: CGFloat
    let frameRate: Double
    let frameOffset: Double
    let opacity: Double

    func position(at u: Double, in size: CGSize) -> CGPoint {
        let t = CGFloat(u)
        let inv = 1.0 - t
        let nx = inv * inv * start.x + 2 * inv * t * control.x + t * t * end.x
        let ny = inv * inv * start.y + 2 * inv * t * control.y + t * t * end.y
        return CGPoint(x: nx * size.width, y: ny * size.height)
    }
}

private struct DriftingFeather {
    let variant: Int
    let originX: CGFloat
    let originY: CGFloat
    let burstDX: Double
    let burstDY: Double
    let driftX: Double
    let gravityY: Double
    let flutterAmp: Double
    let flutterFreq: Double
    let phase: Double
    let initialAngle: Double
    let spin: Double
    let size: CGFloat
    let spawnTime: TimeInterval
    let lifetime: TimeInterval
    let opacity: Double
}

private struct FlockChoreography {
    let birds: [CrowActor]
    let feathers: [DriftingFeather]

    static func generate(seed: UInt64) -> FlockChoreography {
        var rng = SplitMix64(seed: seed == 0 ? 0xC047_1D00 : seed)
        var birds: [CrowActor] = []
        birds.reserveCapacity(43)

        // 1. Far distant swarm (16 smaller fast-flapping pixel crows)
        for i in 0..<16 {
            let spread = Double(i) / 15.0
            let lane = rng.nextDouble(in: -0.32...0.36)
            let start = CGPoint(
                x: -0.22 + lane * 0.55 - rng.nextDouble(in: 0.0...0.16),
                y: 0.92 + lane * 0.45 + rng.nextDouble(in: -0.18...0.24)
            )
            let end = CGPoint(
                x: 1.18 + lane * 0.35 + rng.nextDouble(in: 0.0...0.16),
                y: -0.18 + lane * 0.45 + rng.nextDouble(in: -0.18...0.22)
            )
            let mid = CGPoint(
                x: (start.x + end.x) * 0.5 + rng.nextDouble(in: -0.16...0.14),
                y: (start.y + end.y) * 0.5 + rng.nextDouble(in: -0.20...0.14)
            )
            birds.append(CrowActor(
                layer: .far,
                start: start,
                control: mid,
                end: end,
                delay: spread * 0.34 + rng.nextDouble(in: 0.0...0.08),
                duration: rng.nextDouble(in: 0.58...0.78),
                size: CGFloat(rng.nextDouble(in: 56...88)),
                frameRate: rng.nextDouble(in: 11.5...14.5),
                frameOffset: rng.nextDouble(in: 0...5),
                opacity: rng.nextDouble(in: 0.45...0.70)
            ))
        }

        // 2. Midground main murder (20 crisp pixel crows forming a sweeping diagonal front)
        for i in 0..<20 {
            let laneNorm = (Double(i) / 19.0) * 2.0 - 1.0
            let start = CGPoint(
                x: -0.18 + min(0.35, max(-0.22, laneNorm * 0.24)) - rng.nextDouble(in: 0.02...0.14),
                y: 0.62 + laneNorm * 0.54 + rng.nextDouble(in: -0.08...0.08)
            )
            let end = CGPoint(
                x: 1.18 + laneNorm * 0.16 + rng.nextDouble(in: 0.02...0.14),
                y: 0.28 + laneNorm * 0.50 + rng.nextDouble(in: -0.14...0.10)
            )
            let mid = CGPoint(
                x: (start.x + end.x) * 0.5 + rng.nextDouble(in: -0.12...0.12),
                y: (start.y + end.y) * 0.5 - rng.nextDouble(in: 0.04...0.20)
            )
            let waveProgress = Double(i % 7) / 6.0
            birds.append(CrowActor(
                layer: .mid,
                start: start,
                control: mid,
                end: end,
                delay: 0.01 + waveProgress * 0.26 + rng.nextDouble(in: 0.0...0.08),
                duration: rng.nextDouble(in: 0.54...0.74),
                size: CGFloat(rng.nextDouble(in: 112...174)),
                frameRate: rng.nextDouble(in: 9.5...12.5),
                frameOffset: rng.nextDouble(in: 0...5),
                opacity: rng.nextDouble(in: 0.90...1.0)
            ))
        }

        // 3. Foreground hero ravens (7 massive close-up pixel ravens grazing the lens)
        let heroLanes: [(startY: Double, endY: Double, delay: Double, size: Double)] = [
            (0.95, 0.10, 0.05, 250),
            (0.74, -0.08, 0.10, 320),
            (1.12, 0.36, 0.13, 275),
            (0.42, -0.18, 0.16, 235),
            (0.88, 0.02, 0.20, 350),
            (1.06, 0.22, 0.26, 245),
            (0.58, -0.14, 0.31, 220),
        ]
        for h in heroLanes {
            let start = CGPoint(x: -0.28 - rng.nextDouble(in: 0.0...0.08), y: h.startY + rng.nextDouble(in: -0.06...0.06))
            let end = CGPoint(x: 1.32 + rng.nextDouble(in: 0.0...0.08), y: h.endY + rng.nextDouble(in: -0.06...0.06))
            let mid = CGPoint(
                x: 0.50 + rng.nextDouble(in: -0.10...0.10),
                y: (start.y + end.y) * 0.5 - rng.nextDouble(in: 0.05...0.14)
            )
            birds.append(CrowActor(
                layer: .hero,
                start: start,
                control: mid,
                end: end,
                delay: h.delay,
                duration: rng.nextDouble(in: 0.48...0.60),
                size: CGFloat(h.size * rng.nextDouble(in: 0.92...1.08)),
                frameRate: rng.nextDouble(in: 7.5...9.5),
                frameOffset: rng.nextDouble(in: 0...5),
                opacity: 1.0
            ))
        }

        // 4. Shed pixel feathers tumbling in the slipstream (34 feathers across the canvas)
        var feathers: [DriftingFeather] = []
        feathers.reserveCapacity(34)
        for i in 0..<34 {
            let progress = Double(i) / 33.0
            let ox = CGFloat(0.06 + progress * 0.86 + rng.nextDouble(in: -0.08...0.08))
            let oy = CGFloat(0.88 - progress * 0.72 + rng.nextDouble(in: -0.22...0.22))
            let spawn = 0.14 + progress * 0.34 + rng.nextDouble(in: 0.0...0.08)
            feathers.append(DriftingFeather(
                variant: i % 4,
                originX: ox,
                originY: oy,
                burstDX: rng.nextDouble(in: 48...155),
                burstDY: rng.nextDouble(in: -120 ... -24),
                driftX: rng.nextDouble(in: 14...58),
                gravityY: rng.nextDouble(in: 75...165),
                flutterAmp: rng.nextDouble(in: 10...26),
                flutterFreq: rng.nextDouble(in: 3.4...6.2),
                phase: rng.nextDouble(in: 0...(2 * .pi)),
                initialAngle: rng.nextDouble(in: 0...(2 * .pi)),
                spin: rng.nextDouble(in: -2.8...2.8),
                size: CGFloat(rng.nextDouble(in: 24...44)),
                spawnTime: spawn,
                lifetime: rng.nextDouble(in: 0.64...0.90),
                opacity: rng.nextDouble(in: 0.68...0.96)
            ))
        }

        return FlockChoreography(birds: birds, feathers: feathers)
    }
}

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextUnit() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + nextUnit() * (range.upperBound - range.lowerBound)
    }
}
