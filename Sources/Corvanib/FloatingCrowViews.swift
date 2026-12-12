import SwiftUI

// MARK: - Pixel-Art Crow Companion Sprites & Pizazz

/// Crisp 16-bit pixel-art crow sprite rendered with nearest-neighbor scaling and dual-mode
/// contrast shadows so it reads cleanly over both pitch-black and bright-white wallpapers.
struct PixelCrowSprite: View {
    enum Pose: Equatable {
        case idle
        case blink
        case alert
        case caw
        case think
        case happy
        case flying(Int)

        func assetName(for species: CorvidSpecies) -> String {
            switch self {
            case .idle: species.poseAssetName(.idle)
            case .blink: species.poseAssetName(.blink)
            case .alert: species.poseAssetName(.alert)
            case .caw: species.poseAssetName(.caw)
            case .think: species.poseAssetName(.think)
            case .happy: species.poseAssetName(.happy)
            case .flying(let frame): species.flyingFrameAssetName(frame)
            }
        }
    }

    let pose: Pose
    let size: CGFloat
    var species: CorvidSpecies = .carrionCrow
    var facingLeft: Bool = false

    var body: some View {
        Image(pose.assetName(for: species))
            .resizable()
            .interpolation(.none)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .scaleEffect(x: facingLeft ? -1 : 1, y: 1)
            .shadow(color: .black.opacity(0.36), radius: 1.5, x: 0, y: 1)
    }
}

/// Animated pixel-art crow familiar that breathes, blinks, tilts its head, flaps when dragged,
/// caws live with your voice while listening, ponders while cleaning up, and hops on paste.
struct LivingPixelCrow: View {
    let phase: IslandPhase
    let isHovered: Bool
    let isDragging: Bool
    var isCelebratingPaste: Bool = false
    let audioLevel: Float
    let facingLeft: Bool
    var size: CGFloat = 46
    var species: CorvidSpecies = .carrionCrow
    var showGroundShadow: Bool = false
    var needsSetup: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pasteHop = false
    @State private var idlePose: PixelCrowSprite.Pose = .idle
    @State private var idleBreathUp = false

    private static let fixedEpoch = Date(timeIntervalSinceReferenceDate: 0)

    private var needsActiveTimeline: Bool {
        guard !reduceMotion else { return false }
        if isDragging { return true }
        switch phase {
        case .listening, .working: return true
        case .hidden, .pasted, .error: return false
        }
    }

    private var timelineInterval: TimeInterval {
        if isDragging { return 1.0 / 30.0 }
        switch phase {
        case .listening, .working: return 1.0 / 24.0
        default: return 0.25
        }
    }

    private var isRestingIdle: Bool {
        !reduceMotion && !isDragging && !isHovered && !isCelebratingPaste && phase == .hidden
    }

    var body: some View {
        Group {
            if needsActiveTimeline {
                TimelineView(.periodic(from: Self.fixedEpoch, by: timelineInterval)) { context in
                    let now = context.date.timeIntervalSinceReferenceDate
                    crowContent(
                        pose: resolvedPose(at: now),
                        bobY: resolvedBobY(at: now),
                        tilt: resolvedTilt(at: now)
                    )
                }
            } else {
                let staticPose = resolvedStaticPose()
                let staticBob: CGFloat = {
                    if reduceMotion { return 0 }
                    if isHovered && phase == .hidden { return -1.5 }
                    if case .pasted = phase { return -1.0 }
                    if isRestingIdle { return idleBreathUp ? -0.75 : 0.75 }
                    return 0
                }()
                crowContent(pose: staticPose, bobY: staticBob, tilt: 0)
                    .animation(
                        isRestingIdle ? .easeInOut(duration: 1.75).repeatForever(autoreverses: true) : .easeOut(duration: 0.15),
                        value: idleBreathUp
                    )
                    .onAppear {
                        if isRestingIdle { idleBreathUp = true }
                    }
                    .onChange(of: isRestingIdle) { _, resting in
                        idleBreathUp = resting
                        if !resting { idlePose = .idle }
                    }
                    .task(id: isRestingIdle) {
                        guard isRestingIdle else { return }
                        var tick = 0
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .milliseconds(4600))
                            guard !Task.isCancelled else { break }
                            idlePose = .blink
                            try? await Task.sleep(for: .milliseconds(180))
                            guard !Task.isCancelled else { break }
                            idlePose = .idle
                            tick += 1
                            if tick % 3 == 0 {
                                try? await Task.sleep(for: .milliseconds(2200))
                                guard !Task.isCancelled else { break }
                                idlePose = .think
                                try? await Task.sleep(for: .milliseconds(850))
                                guard !Task.isCancelled else { break }
                                idlePose = .idle
                            }
                        }
                    }
            }
        }
        .onChange(of: phase) { _, newPhase in
            guard !reduceMotion, case .pasted = newPhase else { return }
            triggerPasteHop()
        }
        .onChange(of: isCelebratingPaste) { _, celebrating in
            guard !reduceMotion, celebrating else { return }
            triggerPasteHop()
        }
    }

    @ViewBuilder
    private func crowContent(pose: PixelCrowSprite.Pose, bobY: CGFloat, tilt: Double) -> some View {
        ZStack {
            if showGroundShadow && !isDragging {
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [Color.black.opacity(0.32), Color.black.opacity(0.14), .clear],
                            center: .center,
                            startRadius: 0,
                            endRadius: size * 0.26
                        )
                    )
                    .frame(width: size * 0.54, height: max(4, size * 0.12))
                    .offset(y: size * 0.42)
            }

            PixelCrowSprite(pose: pose, size: isDragging ? size * 1.18 : size, species: species, facingLeft: facingLeft)
                .rotationEffect(.degrees(tilt))
                .offset(y: bobY + (pasteHop ? -4.5 : 0))

            if needsSetup && phase == .hidden && !isHovered && !isDragging {
                PixelExclamationMark(color: .corvanibAmber)
                    .offset(x: facingLeft ? -size * 0.34 : size * 0.34, y: -size * 0.30 + bobY * 0.5)
            } else if case .error = phase {
                PixelExclamationMark(color: islandRed)
                    .offset(x: facingLeft ? -size * 0.32 : size * 0.32, y: -size * 0.32)
            }
        }
        .frame(width: size, height: size)
    }

    private func resolvedStaticPose() -> PixelCrowSprite.Pose {
        if isDragging { return .flying(1) }
        if isCelebratingPaste && phase == .hidden { return .happy }
        switch phase {
        case .hidden:
            if isHovered { return .alert }
            return reduceMotion ? .idle : idlePose
        case .listening:
            return audioLevel > 0.06 ? .caw : .alert
        case .working:
            return .think
        case .pasted:
            return .happy
        case .error:
            return .caw
        }
    }

    private func triggerPasteHop() {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.52)) {
            pasteHop = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(210))
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                pasteHop = false
            }
        }
    }

    private func resolvedPose(at time: TimeInterval) -> PixelCrowSprite.Pose {
        if isDragging {
            if reduceMotion { return .flying(1) }
            let frame = Int(floor(time * 12.0)) % 5
            return .flying(frame)
        }
        if isCelebratingPaste && phase == .hidden {
            return .happy
        }
        switch phase {
        case .hidden:
            if isHovered { return .alert }
            if reduceMotion { return .idle }
            // Calm alive idle: occasional quick blink (~every 4.8s) and curious upward glance (~every 12.5s)
            let blinkPhase = time.truncatingRemainder(dividingBy: 4.8)
            if blinkPhase > 4.62 { return .blink }
            let glancePhase = time.truncatingRemainder(dividingBy: 12.5)
            if glancePhase > 11.45 && glancePhase < 12.30 { return .think }
            return .idle
        case .listening:
            return audioLevel > 0.06 ? .caw : .alert
        case .working:
            if reduceMotion { return .think }
            let cycle = time.truncatingRemainder(dividingBy: 1.8)
            return cycle < 1.25 ? .think : .alert
        case .pasted:
            return .happy
        case .error:
            return .caw
        }
    }

    private func resolvedBobY(at time: TimeInterval) -> CGFloat {
        guard !reduceMotion else { return 0 }
        if isDragging {
            return CGFloat(sin(time * 14.0) * 2.5)
        }
        switch phase {
        case .hidden:
            if isHovered { return -1.5 }
            return CGFloat(sin(time * 1.8) * 0.75)
        case .listening:
            let voiceLift = CGFloat(min(1.0, max(0.0, Double(audioLevel) * 5.0))) * -2.2
            return voiceLift + CGFloat(sin(time * 5.0) * 0.5)
        case .working:
            return CGFloat(sin(time * 4.2) * 1.1)
        case .pasted:
            return -1.0
        case .error:
            return 0
        }
    }

    private func resolvedTilt(at time: TimeInterval) -> Double {
        guard !reduceMotion else { return 0 }
        if isDragging {
            return (facingLeft ? 1 : -1) * (5.0 + sin(time * 12.0) * 3.0)
        }
        if case .working = phase {
            return sin(time * 2.6) * 2.5
        }
        return 0
    }
}

/// Tiny crisp 2pt-grid pixel exclamation icon for setup-needed or error states.
private struct PixelExclamationMark: View {
    let color: Color

    var body: some View {
        Canvas { ctx, _ in
            let u: CGFloat = 2
            var p = Path()
            p.addRect(CGRect(x: u, y: 0, width: u, height: u * 3))
            p.addRect(CGRect(x: u, y: u * 4, width: u, height: u))
            ctx.fill(p, with: .color(color))
        }
        .frame(width: 6, height: 10)
        .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
    }
}

// MARK: - Bayer 4×4 Dithered Obsidian Surface Overlay

/// Subtle ordered-dither pixel texture inside the expanded floating card so the entire
/// companion shares Corvanib's Bayer dither + 16-bit pixel-art visual language.
struct FloaterBayerSurface: View {
    let phase: IslandPhase
    let audioLevel: Float
    let crowOnRight: Bool

    private static let bayer4: [[Double]] = [
        [ 0,  8,  2, 10],
        [12,  4, 14,  6],
        [ 3, 11,  1,  9],
        [15,  7, 13,  5],
    ].map { $0.map { ($0 + 0.5) / 16.0 } }

    private struct CacheKey: Hashable {
        let width: Int
        let height: Int
        let crowOnRight: Bool
    }

    @MainActor
    private static var cachedMasks: [CacheKey: NSImage] = [:]

    @MainActor
    private static func maskImage(size: CGSize, crowOnRight: Bool) -> NSImage? {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let key = CacheKey(width: w, height: h, crowOnRight: crowOnRight)
        if let cached = cachedMasks[key] { return cached }

        let scale = 2
        let pw = w * scale
        let ph = h * scale
        guard let ctx = CGContext(
            data: nil,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))

        let step: CGFloat = 3
        let cols = Int(ceil(CGFloat(w) / step))
        let rows = Int(ceil(CGFloat(h) / step))
        let originX = crowOnRight ? 0.90 : 0.10
        let invW = 1.0 / Double(w)
        let invH = 1.0 / Double(h)
        let dotSize = step * 0.68
        let boost = 0.32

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
                    ctx.fill(CGRect(x: x, y: CGFloat(h) - y - dotSize, width: dotSize, height: dotSize))
                }
            }
        }

        guard let cg = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: w, height: h))
        image.isTemplate = true
        if cachedMasks.count >= 16 { cachedMasks.removeAll(keepingCapacity: true) }
        cachedMasks[key] = image
        return image
    }

    private var tint: Color {
        switch phase {
        case .listening:
            let alpha = 0.075 + min(0.06, Double(audioLevel) * 0.20)
            return Color.corvanibBone.opacity(alpha)
        case .working:
            return Color.corvanibBone.opacity(0.075)
        case .pasted:
            return Color.corvanibGreen.opacity(0.14)
        case .error:
            return islandRed.opacity(0.15)
        case .hidden:
            return Color.corvanibBone.opacity(0.065)
        }
    }

    var body: some View {
        GeometryReader { geo in
            if let mask = Self.maskImage(size: geo.size, crowOnRight: crowOnRight) {
                Image(nsImage: mask)
                    .renderingMode(.template)
                    .foregroundStyle(tint)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Unclipped Pixel-Art Sparkles & Feather Bursts

/// Floating pixel-art 4-point stars, speech embers, and shed pixel feathers that pop
/// unclipped around the crow on hover, take-off, speech peaks, thinking, drag, and paste.
struct CrowPizazzOverlay: View {
    let phase: IslandPhase
    let isHovered: Bool
    let isDragging: Bool
    var isCelebratingPaste: Bool = false
    let audioLevel: Float
    let crowOriginOffset: CGPoint
    var species: CorvidSpecies = .carrionCrow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var burst: BurstEvent?

    private static let featherImagesBySpecies: [CorvidSpecies: [Image]] = Dictionary(
        uniqueKeysWithValues: CorvidSpecies.allCases.map { sp in
            (sp, sp.allFeatherAssetNames.map { Image($0).interpolation(.none) })
        }
    )

    private var featherImages: [Image] {
        Self.featherImagesBySpecies[species] ?? []
    }

    private var needsLiveTicks: Bool {
        guard !reduceMotion else { return false }
        if burst != nil || isDragging { return true }
        switch phase {
        case .listening, .working: return true
        case .hidden where isHovered: return true
        default: return false
        }
    }

    var body: some View {
        ZStack {
            if needsLiveTicks {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let now = context.date.timeIntervalSinceReferenceDate
                    Canvas(opaque: false, rendersAsynchronously: false) { ctx, size in
                        let anchor = CGPoint(
                            x: size.width * 0.5 + crowOriginOffset.x,
                            y: size.height * 0.5 + crowOriginOffset.y
                        )
                        drawAmbientPizazz(now: now, anchor: anchor, in: &ctx)
                        if let burst {
                            drawBurst(burst, now: now, anchor: anchor, in: &ctx)
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: phase) { oldPhase, newPhase in
            guard !reduceMotion else { return }
            switch newPhase {
            case .listening where oldPhase != .listening:
                triggerBurst(kind: .takeoff)
            case .pasted:
                triggerBurst(kind: .celebrate)
            default:
                break
            }
        }
        .onChange(of: isCelebratingPaste) { _, celebrating in
            guard !reduceMotion, celebrating else { return }
            triggerBurst(kind: .celebrate)
        }
        .onChange(of: isDragging) { wasDragging, nowDragging in
            guard !reduceMotion else { return }
            if nowDragging && !wasDragging {
                triggerBurst(kind: .dragLift)
            }
        }
        .onChange(of: species) { _, _ in
            guard !reduceMotion else { return }
            triggerBurst(kind: .takeoff)
        }
    }

    private func triggerBurst(kind: BurstEvent.Kind) {
        let ev = BurstEvent(id: UUID(), kind: kind, startTime: Date().timeIntervalSinceReferenceDate)
        burst = ev
        let id = ev.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(ev.duration + 0.06))
            if burst?.id == id {
                burst = nil
            }
        }
    }

    private func drawAmbientPizazz(now: TimeInterval, anchor: CGPoint, in ctx: inout GraphicsContext) {
        switch phase {
        case .hidden where isHovered && !isDragging:
            // Two quiet bone-white 16-bit pixel stars twinkling near the alert crow's crest
            let s1 = 0.5 + 0.5 * sin(now * 4.2)
            let s2 = 0.5 + 0.5 * sin(now * 4.2 + 2.1)
            drawPixelStar(
                at: CGPoint(x: anchor.x - 14, y: anchor.y - 20),
                radius: s1 > 0.55 ? 2 : 1,
                color: Color.corvanibBone.opacity(0.35 + 0.55 * s1),
                in: &ctx
            )
            drawPixelStar(
                at: CGPoint(x: anchor.x + 16, y: anchor.y - 16),
                radius: s2 > 0.60 ? 2 : 1,
                color: Color.corvanibBone.opacity(0.25 + 0.45 * s2),
                in: &ctx
            )

        case .working:
            // Three orbiting crisp 16-bit sparkles floating gently upward while Corvanib cleans up
            for i in 0..<3 {
                let phaseShift = Double(i) * 0.333
                let u = (now * 0.72 + phaseShift).truncatingRemainder(dividingBy: 1.0)
                let x = anchor.x + CGFloat(sin((u + phaseShift) * .pi * 2.0) * 18.0)
                let y = anchor.y - 10 - CGFloat(u * 26.0)
                let alpha = sin(u * .pi) * 0.92
                let color = i == 1 ? Color.corvanibGreen : Color.corvanibBone
                drawPixelStar(
                    at: CGPoint(x: x, y: y),
                    radius: u < 0.65 ? 2 : 1,
                    color: color.opacity(alpha),
                    in: &ctx
                )
            }

        case .listening where audioLevel > 0.075:
            // Crisp pixel voice embers rising from the crow as you speak
            let energy = min(1.0, Double(audioLevel) * 4.5)
            for i in 0..<4 {
                let u = (now * 1.45 + Double(i) * 0.25).truncatingRemainder(dividingBy: 1.0)
                let spread = CGFloat(Double(i - 1) * 7.5 + sin(now * 5.0 + Double(i)) * 3.0)
                let x = anchor.x + spread
                let y = anchor.y - 14 - CGFloat(u * 24.0 * energy)
                let alpha = sin(u * .pi) * energy * 0.95
                let color: Color = i == 2 ? Color.corvanibGreen : Color.corvanibBone
                drawPixelStar(
                    at: CGPoint(x: x, y: y),
                    radius: (u < 0.5 && energy > 0.5) ? 2 : 1,
                    color: color.opacity(alpha),
                    in: &ctx
                )
            }

        default:
            break
        }

        if isDragging {
            // A tiny pixel feather drifting gently underneath the flapping crow while dragged
            let resolved = featherImages.map { ctx.resolve($0) }
            for i in 0..<2 {
                let u = (now * 1.15 + Double(i) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let x = anchor.x + CGFloat(sin(u * .pi * 2.5 + Double(i) * 2.0) * 14.0)
                let y = anchor.y + 8 + CGFloat(u * 28.0)
                let alpha = sin(u * .pi) * 0.85
                drawPixelFeather(resolved[i % resolved.count], at: CGPoint(x: x, y: y), size: 18, angle: u * 2.2 + Double(i), alpha: alpha, in: &ctx)
            }
        }
    }

    private func drawBurst(_ burst: BurstEvent, now: TimeInterval, anchor: CGPoint, in ctx: inout GraphicsContext) {
        let dt = now - burst.startTime
        guard dt >= 0, dt <= burst.duration else { return }
        let u = dt / burst.duration
        let ease = 1.0 - pow(1.0 - u, 2.6)
        let fade = 1.0 - pow(max(0, (u - 0.42) / 0.58), 1.6)

        // Pixel stars popping radially around the crow
        for spark in burst.sparks {
            let x = anchor.x + CGFloat(spark.vx * ease)
            let y = anchor.y - 6 + CGFloat(spark.vy * ease + 18.0 * u * u)
            let alpha = max(0, fade * spark.alpha)
            guard alpha > 0.02 else { continue }
            drawPixelStar(
                at: CGPoint(x: x, y: y),
                radius: u < 0.55 ? spark.radius : 1,
                color: spark.color.opacity(alpha),
                in: &ctx
            )
        }

        // 2 tiny tumbling pixel feathers popping out of the wings
        let resolvedFeathers = featherImages.map { ctx.resolve($0) }
        for f in burst.feathers {
            let x = anchor.x + CGFloat(f.vx * ease + sin(dt * 7.5 + f.phase) * 5.0)
            let y = anchor.y - 4 + CGFloat(f.vy * ease + 26.0 * u * u)
            let alpha = max(0, fade * 0.92)
            guard alpha > 0.02 else { continue }
            let sprite = resolvedFeathers[f.variant % resolvedFeathers.count]
            drawPixelFeather(sprite, at: CGPoint(x: x, y: y), size: f.size, angle: f.angle + f.spin * dt, alpha: alpha, in: &ctx)
        }
    }

    /// Classic 16-bit pixel cross-star snapped onto a crisp 2pt pixel grid.
    private func drawPixelStar(at point: CGPoint, radius: Int, color: Color, in ctx: inout GraphicsContext) {
        let px: CGFloat = 2
        let gx = (point.x / px).rounded() * px
        let gy = (point.y / px).rounded() * px
        var p = Path()
        p.addRect(CGRect(x: gx, y: gy, width: px, height: px))
        if radius >= 2 {
            p.addRect(CGRect(x: gx - px, y: gy, width: px, height: px))
            p.addRect(CGRect(x: gx + px, y: gy, width: px, height: px))
            p.addRect(CGRect(x: gx, y: gy - px, width: px, height: px))
            p.addRect(CGRect(x: gx, y: gy + px, width: px, height: px))
        }
        ctx.fill(p, with: .color(color))
    }

    private func drawPixelFeather(
        _ sprite: GraphicsContext.ResolvedImage,
        at position: CGPoint,
        size: CGFloat,
        angle: Double,
        alpha: Double,
        in ctx: inout GraphicsContext
    ) {
        var copy = ctx
        copy.opacity = alpha
        copy.translateBy(x: position.x, y: position.y)
        copy.rotate(by: .radians(angle))
        copy.draw(sprite, in: CGRect(x: -size * 0.5, y: -size * 0.5, width: size, height: size))
    }
}

private struct BurstEvent: Identifiable {
    enum Kind {
        case takeoff
        case celebrate
        case dragLift
    }

    struct Spark {
        let vx: Double
        let vy: Double
        let radius: Int
        let color: Color
        let alpha: Double
    }

    struct Feather {
        let variant: Int
        let vx: Double
        let vy: Double
        let size: CGFloat
        let angle: Double
        let spin: Double
        let phase: Double
    }

    let id: UUID
    let kind: Kind
    let startTime: TimeInterval
    let duration: TimeInterval
    let sparks: [Spark]
    let feathers: [Feather]

    init(id: UUID, kind: Kind, startTime: TimeInterval) {
        self.id = id
        self.kind = kind
        self.startTime = startTime
        switch kind {
        case .takeoff:
            self.duration = 0.68
            self.sparks = [
                Spark(vx: -24, vy: -24, radius: 2, color: .corvanibBone, alpha: 0.95),
                Spark(vx: 22, vy: -26, radius: 2, color: .corvanibBone, alpha: 0.90),
                Spark(vx: -6, vy: -32, radius: 1, color: .corvanibAsh, alpha: 0.85),
                Spark(vx: 14, vy: -14, radius: 1, color: .corvanibBone, alpha: 0.80),
                Spark(vx: -18, vy: -10, radius: 1, color: .corvanibBone, alpha: 0.80),
            ]
            self.feathers = [
                Feather(variant: 0, vx: -28, vy: -18, size: 22, angle: -0.4, spin: -2.2, phase: 0.4),
                Feather(variant: 2, vx: 26, vy: -22, size: 20, angle: 0.6, spin: 2.0, phase: 1.9),
            ]
        case .celebrate:
            self.duration = 0.85
            self.sparks = [
                Spark(vx: -28, vy: -26, radius: 2, color: .corvanibGreen, alpha: 1.0),
                Spark(vx: 28, vy: -28, radius: 2, color: .corvanibBone, alpha: 1.0),
                Spark(vx: 0, vy: -36, radius: 2, color: .corvanibGreen, alpha: 0.95),
                Spark(vx: -16, vy: -32, radius: 1, color: .corvanibBone, alpha: 0.90),
                Spark(vx: 16, vy: -30, radius: 1, color: .corvanibGreen, alpha: 0.90),
                Spark(vx: -32, vy: -10, radius: 1, color: .corvanibBone, alpha: 0.80),
                Spark(vx: 30, vy: -12, radius: 1, color: .corvanibBone, alpha: 0.80),
            ]
            self.feathers = [
                Feather(variant: 1, vx: -24, vy: -24, size: 21, angle: 0.2, spin: -2.5, phase: 0.8),
                Feather(variant: 3, vx: 24, vy: -20, size: 19, angle: -0.5, spin: 2.3, phase: 2.5),
            ]
        case .dragLift:
            self.duration = 0.55
            self.sparks = [
                Spark(vx: -18, vy: -16, radius: 1, color: .corvanibBone, alpha: 0.80),
                Spark(vx: 18, vy: -14, radius: 1, color: .corvanibBone, alpha: 0.80),
            ]
            self.feathers = [
                Feather(variant: 0, vx: -16, vy: -10, size: 20, angle: 0.3, spin: -2.0, phase: 1.1),
            ]
        }
    }
}

// MARK: - Narrow Audio-Meter Wrappers (Isolate 12–47 Hz audioLevel updates from parent views)

struct MeteredLivingPixelCrow: View {
    let phase: IslandPhase
    let isHovered: Bool
    let isDragging: Bool
    let isCelebratingPaste: Bool
    @ObservedObject var meter: AudioLevelMeter
    var facingLeft: Bool = false
    var size: CGFloat = 46
    var species: CorvidSpecies = .carrionCrow
    var showGroundShadow: Bool = false
    var needsSetup: Bool = false

    var body: some View {
        LivingPixelCrow(
            phase: phase,
            isHovered: isHovered,
            isDragging: isDragging,
            isCelebratingPaste: isCelebratingPaste,
            audioLevel: phase == .listening ? meter.level : 0,
            facingLeft: facingLeft,
            size: size,
            species: species,
            showGroundShadow: showGroundShadow,
            needsSetup: needsSetup
        )
    }
}

struct MeteredFloaterBayerSurface: View {
    let phase: IslandPhase
    @ObservedObject var meter: AudioLevelMeter
    let crowOnRight: Bool

    var body: some View {
        FloaterBayerSurface(
            phase: phase,
            audioLevel: phase == .listening ? meter.level : 0,
            crowOnRight: crowOnRight
        )
    }
}

struct MeteredCrowPizazzOverlay: View {
    let phase: IslandPhase
    let isHovered: Bool
    let isDragging: Bool
    let isCelebratingPaste: Bool
    @ObservedObject var meter: AudioLevelMeter
    let crowOriginOffset: CGPoint
    var species: CorvidSpecies = .carrionCrow

    var body: some View {
        CrowPizazzOverlay(
            phase: phase,
            isHovered: isHovered,
            isDragging: isDragging,
            isCelebratingPaste: isCelebratingPaste,
            audioLevel: phase == .listening ? meter.level : 0,
            crowOriginOffset: crowOriginOffset,
            species: species
        )
    }
}
