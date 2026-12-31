import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import CorvanibCore
import ScreenCaptureKit
import SwiftUI

// MARK: - HUD State & Views

private enum TalonUI {
    static let text = OB.text
    static let secondaryText = OB.secondary
    static let primaryForeground = OB.primaryForeground
    static let primaryGradient = OB.primaryGradient
    static let hairlineStrong = Color(
        light: Color.black.opacity(0.14),
        dark: Color.white.opacity(0.18)
    )
}

@MainActor
private final class ScrollingHUDModel: ObservableObject {
    enum Phase: Equatable {
        case calibrating
        case scrolling
        case finishing
    }

    @Published var phase: Phase = .calibrating
    @Published var pixelWidth: Int = 0
    @Published var pixelHeight: Int = 0
    @Published var maxPixelHeight: Int = 16_000
    @Published var previewImage: CGImage?
}

private final class ScrollingBorderPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class ScrollingBorderView: NSView {
    private let insetMargin: CGFloat

    init(frame: NSRect, insetMargin: CGFloat) {
        self.insetMargin = insetMargin
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        // Draw frame strictly outside the captured sourceRect so it can never leak into pixels.
        let inner = bounds.insetBy(dx: insetMargin, dy: insetMargin)
        let outer = inner.insetBy(dx: -1.5, dy: -1.5)
        let pathOuter = CGPath(roundedRect: outer, cornerWidth: 4, cornerHeight: 4, transform: nil)
        let pathInner = CGPath(roundedRect: inner.insetBy(dx: -0.5, dy: -0.5), cornerWidth: 3, cornerHeight: 3, transform: nil)

        ctx.saveGState()
        ctx.addPath(pathOuter)
        ctx.setStrokeColor(NSColor(white: 0, alpha: 0.45).cgColor)
        ctx.setLineWidth(3.0)
        ctx.strokePath()

        ctx.addPath(pathInner)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.96, green: 0.68, blue: 0.24, alpha: 0.96).cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

private final class ScrollingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ScrollingHUDHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct ScrollingHUDView: View {
    @ObservedObject var model: ScrollingHUDModel
    let onDone: () -> Void
    let onCancel: () -> Void

    private var statusTitle: String {
        switch model.phase {
        case .calibrating:
            String(localized: "Calibrating…", comment: "Status shown when Talon starts auto-scrolling capture.")
        case .scrolling:
            String(localized: "Scrolling…", comment: "Status shown while Talon is auto-scrolling and stitching frames.")
        case .finishing:
            String(localized: "Finishing…", comment: "Status shown while assembling the stitched scrolling screenshot.")
        }
    }

    private var statusDotColor: Color {
        switch model.phase {
        case .calibrating, .scrolling:
            .corvanibAmber
        case .finishing:
            .green
        }
    }

    private var progress: Double {
        guard model.maxPixelHeight > 0 else { return 0 }
        return min(1.0, max(0.0, Double(model.pixelHeight) / Double(model.maxPixelHeight)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(statusTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TalonUI.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if model.pixelWidth > 0 && model.pixelHeight > 0 {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(model.pixelWidth) × \(model.pixelHeight) px")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(TalonUI.secondaryText)
                        .lineLimit(1)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(Color.corvanibAmber.opacity(0.90))
                                .frame(width: max(2, geo.size.width * progress))
                        }
                    }
                    .frame(height: 4)
                }
            }

            if let preview = model.previewImage {
                HStack {
                    Spacer(minLength: 0)
                    Image(decorative: preview, scale: 2.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 110, maxHeight: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                        )
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }

            HStack(spacing: 6) {
                Button(action: onCancel) {
                    HStack(spacing: 4) {
                        Text(String(localized: "Cancel", comment: "Cancel button in the scrolling capture HUD."))
                            .font(.system(size: 11, weight: .medium))
                        Text("Esc")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(TalonUI.secondaryText)
                    }
                    .foregroundStyle(TalonUI.text.opacity(0.88))
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.10), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onDone) {
                    HStack(spacing: 4) {
                        Text(String(localized: "Done", comment: "Finish button in the scrolling capture HUD."))
                            .font(.system(size: 11, weight: .semibold))
                        Text("↵")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(TalonUI.primaryForeground.opacity(0.72))
                    }
                    .foregroundStyle(TalonUI.primaryForeground)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background(TalonUI.primaryGradient, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 192)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(Color(red: 0.08, green: 0.084, blue: 0.10, opacity: 0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(TalonUI.hairlineStrong, lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 8)
        .environment(\.colorScheme, .dark)
        .fixedSize(horizontal: true, vertical: true)
    }
}

// MARK: - Background Stitch Worker

private actor ScrollingStitchWorker {
    private let stitcher: ScrollingStitcher

    init(config: ScrollingStitchConfig) {
        self.stitcher = ScrollingStitcher(config: config)
    }

    func append(_ frame: CGImage, allowReverseProbe: Bool = false) -> ScrollingStitchOutcome {
        stitcher.append(frame, allowReverseProbe: allowReverseProbe)
    }

    func stickyHeights() -> (top: Int, bottom: Int) {
        (stitcher.topStickyHeight, stitcher.bottomStickyHeight)
    }

    func makePreviewImage() -> CGImage? {
        stitcher.makePreviewImage()
    }

    func finalize() -> CGImage? {
        stitcher.finalize()
    }
}

// MARK: - SCStream Receiver

private final class ScrollingStreamReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias FrameResult = (sequence: UInt64, image: CGImage)
    private let lock = NSLock()
    private var latestSeq: UInt64 = 0
    private var latestImage: CGImage?
    private var waiters: [(afterSeq: UInt64, cont: CheckedContinuation<FrameResult?, Never>)] = []
    private var isStopped = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        guard let copy = Self.copyPixelBufferToCGImage(pixelBuffer) else { return }

        var toResume: [CheckedContinuation<FrameResult?, Never>] = []
        var deliveredSeq: UInt64 = 0

        lock.lock()
        if !isStopped {
            latestSeq &+= 1
            deliveredSeq = latestSeq
            latestImage = copy
            var remaining: [(afterSeq: UInt64, cont: CheckedContinuation<FrameResult?, Never>)] = []
            for waiter in waiters {
                if deliveredSeq > waiter.afterSeq {
                    toResume.append(waiter.cont)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
        }
        lock.unlock()

        for cont in toResume {
            cont.resume(returning: (deliveredSeq, copy))
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finishAllWaiters()
    }

    func currentFrame() -> FrameResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let img = latestImage else { return nil }
        return (latestSeq, img)
    }

    func nextFrame(after sequence: UInt64, timeout: Duration) async -> FrameResult? {
        await withCheckedContinuation { continuation in
            var immediate: FrameResult?
            var stopped = false

            lock.lock()
            if isStopped {
                stopped = true
            } else if latestSeq > sequence, let img = latestImage {
                immediate = (latestSeq, img)
            } else {
                waiters.append((afterSeq: sequence, cont: continuation))
            }
            lock.unlock()

            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
            if stopped {
                continuation.resume(returning: nil)
                return
            }

            Task.detached { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.timeoutWaiter(after: sequence)
            }
        }
    }

    func stop() {
        finishAllWaiters()
    }

    private func timeoutWaiter(after sequence: UInt64) {
        var expired: CheckedContinuation<FrameResult?, Never>?
        lock.lock()
        if let idx = waiters.firstIndex(where: { $0.afterSeq == sequence }) {
            expired = waiters.remove(at: idx).cont
        }
        lock.unlock()
        expired?.resume(returning: nil)
    }

    private func finishAllWaiters() {
        var pending: [CheckedContinuation<FrameResult?, Never>] = []
        lock.lock()
        isStopped = true
        pending = waiters.map(\.cont)
        waiters.removeAll()
        lock.unlock()
        for cont in pending {
            cont.resume(returning: nil)
        }
    }

    /// Copies the locked CVPixelBuffer into a standalone BGRA bitmap so SCStream's IOSurface pool never starves.
    private static func copyPixelBufferToCGImage(_ pixelBuffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let dstBytesPerRow = width * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let dstCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: dstBytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let dstData = dstCtx.data else {
            return nil
        }

        for row in 0..<height {
            let srcRow = baseAddress.advanced(by: row * srcBytesPerRow)
            let dstRow = dstData.advanced(by: row * dstBytesPerRow)
            memcpy(dstRow, srcRow, min(srcBytesPerRow, dstBytesPerRow))
        }
        return dstCtx.makeImage()
    }
}

// MARK: - Auto-Scrolling Capture Session

@MainActor
final class ScrollingCaptureSession {
    static let syntheticEventMarker: Int64 = 0x54414C4F4E534352 // "TALONSCR"
    static let defaultMaxPixelHeight = 16_000

    private enum ScrollInputMode {
        case continuousTrackpad
        case discreteLine
        case pageDownKey
    }

    private let captureRectAppKit: CGRect
    private let screen: NSScreen
    private let display: SCDisplay
    private let scale: CGFloat
    private let previousActiveApp: NSRunningApplication?

    private let hudModel = ScrollingHUDModel()
    private var borderPanel: ScrollingBorderPanel?
    private var hudPanel: ScrollingHUDPanel?
    private var stream: SCStream?
    private var receiver: ScrollingStreamReceiver?
    private let streamQueue = DispatchQueue(label: "com.corvanib.talon.scrollstream", qos: .userInteractive)

    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private var isCancelled = false
    private var isFinished = false
    private var lastPreviewTime = ContinuousClock.now - .seconds(1)

    init(
        appKitRect: CGRect,
        screen: NSScreen,
        display: SCDisplay,
        scale: CGFloat,
        previousActiveApp: NSRunningApplication?
    ) {
        self.captureRectAppKit = appKitRect
        self.screen = screen
        self.display = display
        self.scale = max(1, scale)
        self.previousActiveApp = previousActiveApp
        self.hudModel.maxPixelHeight = Self.defaultMaxPixelHeight
    }

    func cancel() {
        isCancelled = true
    }

    func run() async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        defer { teardown() }

        let primaryHeight = ScreenshotGeometry.primaryScreenHeight()
        guard let sourceRect = ScreenshotGeometry.displayLocalSourceRect(
            appKitRect: captureRectAppKit,
            displayFrame: display.frame,
            primaryHeight: primaryHeight
        ) else {
            return .failure(.captureFailed("Selected scrolling region is empty."))
        }

        presentPanels()

        // Query on-screen windows AFTER panels are shown so our own overlay windows can be excluded explicitly.
        var excludedWindows: [SCWindow] = []
        if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) {
            let ownIDs = Set([borderPanel?.windowNumber, hudPanel?.windowNumber].compactMap { $0 }.map { CGWindowID($0) })
            excludedWindows = content.windows.filter { ownIDs.contains($0.windowID) }
        }

        restoreTargetApp()
        try? await Task.sleep(for: .milliseconds(90))
        guard !isCancelled && !Task.isCancelled else { return .failure(.cancelled) }

        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(1, Int(round(sourceRect.width * scale)))
        config.height = max(1, Int(round(sourceRect.height * scale)))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureResolution = .best
        config.scalesToFit = true
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3

        let receiver = ScrollingStreamReceiver()
        self.receiver = receiver
        let stream = SCStream(filter: filter, configuration: config, delegate: receiver)
        self.stream = stream

        do {
            try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: streamQueue)
            try await stream.startCapture()
        } catch {
            return .failure(.captureFailed(error.localizedDescription))
        }

        guard let first = await receiver.nextFrame(after: 0, timeout: .seconds(2)) else {
            return .failure(.captureFailed("Could not receive initial frame for scrolling capture."))
        }

        let worker = ScrollingStitchWorker(
            config: ScrollingStitchConfig(
                maxPixelHeight: Self.defaultMaxPixelHeight,
                displayScale: scale
            )
        )
        _ = await worker.append(first.image)
        hudModel.pixelWidth = first.image.width
        hudModel.pixelHeight = first.image.height
        hudModel.previewImage = await worker.makePreviewImage()
        lastPreviewTime = .now

        installKeyMonitors()

        // Route synthetic scroll events via event.location without warping the user's cursor.
        let cgRect = ScreenshotGeometry.cgRect(fromAppKitRect: captureRectAppKit, primaryHeight: primaryHeight)
        let probePoints: [CGPoint] = [
            CGPoint(x: cgRect.midX, y: cgRect.midY),
            CGPoint(x: cgRect.minX + cgRect.width * 0.72, y: cgRect.midY),
            CGPoint(x: cgRect.midX, y: cgRect.minY + cgRect.height * 0.72),
        ]

        var notice: String?
        var currentSeq = first.sequence
        var currentImage = first.image

        var activeMode: ScrollInputMode = .continuousTrackpad
        var activePoint = probePoints[0]
        var scrollDirection: Int32 = -1
        var gain: CGFloat = 1.0
        let probePixels = min(240, max(100, Int(captureRectAppKit.height * 0.28)))
        var calibrated = false

        // Multi-point, multi-strategy probe: continuous trackpad -> discrete line -> Page Down fallback.
        probeLoop: for point in probePoints {
            if isCancelled || isFinished || Task.isCancelled { break }
            let strategies: [(mode: ScrollInputMode, delta: Int32)] = [
                (.continuousTrackpad, Int32(probePixels)),
                (.discreteLine, 5),
            ]
            for strategy in strategies {
                if isCancelled || isFinished || Task.isCancelled { break probeLoop }
                await sendScroll(mode: strategy.mode, at: point, delta: -strategy.delta)
                guard let settled = await waitForSettledFrame(
                    after: currentSeq,
                    baseline: currentImage,
                    receiver: receiver,
                    motionTimeoutMs: 220,
                    quietSettleMs: 50,
                    maxWaitMs: 340
                ) else { continue }

                currentSeq = settled.sequence
                currentImage = settled.image
                let outcome = await worker.append(settled.image, allowReverseProbe: true)
                switch outcome {
                case .appended(let dy, let totalH, _):
                    calibrated = true
                    activeMode = strategy.mode
                    activePoint = point
                    scrollDirection = -1
                    gain = Self.initialGain(mode: strategy.mode, dyPixels: dy, scale: scale, sentDelta: strategy.delta)
                    await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                    break probeLoop

                case .scrolledUp:
                    // System or third-party scroll reverser flipped direction — invert and scroll back down.
                    let recoverDelta = strategy.delta * 2
                    await sendScroll(mode: strategy.mode, at: point, delta: recoverDelta)
                    if let rev = await waitForSettledFrame(
                        after: currentSeq,
                        baseline: currentImage,
                        receiver: receiver,
                        motionTimeoutMs: 240,
                        quietSettleMs: 55,
                        maxWaitMs: 400
                    ) {
                        currentSeq = rev.sequence
                        currentImage = rev.image
                        if case .appended(let dy, let totalH, _) = await worker.append(rev.image, allowReverseProbe: false) {
                            calibrated = true
                            activeMode = strategy.mode
                            activePoint = point
                            scrollDirection = 1
                            gain = Self.initialGain(mode: strategy.mode, dyPixels: dy, scale: scale, sentDelta: recoverDelta)
                            await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                            break probeLoop
                        }
                    }

                case .reachedMaxHeight(let totalH):
                    await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                    notice = Self.maxHeightNotice
                    isFinished = true
                    break probeLoop

                case .unchanged, .overlapLost, .initialFrame:
                    continue
                }
            }
        }

        // Last-resort Page Down probe for wheel-blocked web pages and PDF viewers (no cursor move needed).
        if !calibrated && !isFinished && !isCancelled && !Task.isCancelled {
            postPageDownKey()
            if let settled = await waitForSettledFrame(
                after: currentSeq,
                baseline: currentImage,
                receiver: receiver,
                motionTimeoutMs: 260,
                quietSettleMs: 60,
                maxWaitMs: 420
            ) {
                currentSeq = settled.sequence
                currentImage = settled.image
                let outcome = await worker.append(settled.image, allowReverseProbe: false)
                switch outcome {
                case .appended(_, let totalH, _):
                    calibrated = true
                    activeMode = .pageDownKey
                    await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                case .reachedMaxHeight(let totalH):
                    await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                    notice = Self.maxHeightNotice
                    isFinished = true
                default:
                    break
                }
            }
        }

        if !calibrated && !isFinished && !isCancelled {
            notice = String(
                localized: "This area couldn’t be scrolled automatically.",
                comment: "Notice toast when auto-scroll probe detects no movement in the selected area."
            )
            isFinished = true
        }

        if !isFinished && !isCancelled {
            hudModel.phase = .scrolling
        }

        var staleSteps = 0
        var recoveryAttempted = false

        while !isCancelled && !isFinished && !Task.isCancelled {
            let sticky = await worker.stickyHeights()
            let usablePx = max(64, currentImage.height - sticky.top - sticky.bottom)
            let usablePoints = CGFloat(usablePx) / scale
            let desiredMovePoints = usablePoints * 0.78

            let rawStep: Int32
            switch activeMode {
            case .continuousTrackpad:
                let clampedGain = max(0.10, min(4.0, gain))
                rawStep = Int32(max(140, min(2400, Int((desiredMovePoints / clampedGain).rounded()))))
            case .discreteLine:
                let clampedGain = max(2.0, min(160.0, gain))
                rawStep = Int32(max(3, min(60, Int((desiredMovePoints / clampedGain).rounded()))))
            case .pageDownKey:
                rawStep = 1
            }

            await sendScroll(mode: activeMode, at: activePoint, delta: scrollDirection * rawStep)

            guard let settled = await waitForSettledFrame(
                after: currentSeq,
                baseline: currentImage,
                receiver: receiver,
                motionTimeoutMs: 140,
                quietSettleMs: 45,
                maxWaitMs: 220
            ) else {
                staleSteps += 1
                if staleSteps >= 2 { break }
                continue
            }

            currentSeq = settled.sequence
            currentImage = settled.image

            let outcome = await worker.append(settled.image, allowReverseProbe: false)
            switch outcome {
            case .appended(let dy, let totalH, _):
                staleSteps = 0
                recoveryAttempted = false
                if activeMode != .pageDownKey {
                    let measuredGain = (CGFloat(dy) / scale) / max(1, CGFloat(rawStep))
                    gain = gain * 0.4 + measuredGain * 0.6
                }
                await updateHUD(worker: worker, totalHeight: totalH, forcePreview: false)

            case .unchanged, .scrolledUp:
                staleSteps += 1
                if staleSteps >= 2 {
                    isFinished = true
                }

            case .overlapLost:
                if !recoveryAttempted && activeMode != .pageDownKey {
                    recoveryAttempted = true
                    let halfBack = -scrollDirection * max(40, rawStep / 2)
                    await sendScroll(mode: activeMode, at: activePoint, delta: halfBack)
                    if let recovered = await waitForSettledFrame(
                        after: currentSeq,
                        baseline: currentImage,
                        receiver: receiver,
                        motionTimeoutMs: 180,
                        quietSettleMs: 55,
                        maxWaitMs: 300
                    ) {
                        currentSeq = recovered.sequence
                        currentImage = recovered.image
                        if case .appended(_, let totalH, _) = await worker.append(recovered.image, allowReverseProbe: false) {
                            await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                            staleSteps = 0
                            continue
                        }
                    }
                }
                notice = String(
                    localized: "Scrolling stopped early to avoid a seam mismatch.",
                    comment: "Notice toast shown when auto-scrolling stops because consecutive frames lost overlap."
                )
                isFinished = true

            case .reachedMaxHeight(let totalH):
                await updateHUD(worker: worker, totalHeight: totalH, forcePreview: true)
                notice = Self.maxHeightNotice
                isFinished = true

            case .initialFrame:
                break
            }
        }

        if isCancelled || Task.isCancelled {
            return .failure(.cancelled)
        }

        hudModel.phase = .finishing
        let finalStream = stream
        self.stream = nil
        receiver.stop()
        try? await finalStream.stopCapture()
        teardown()

        guard let finalImage = await worker.finalize() else {
            return .failure(.captureFailed("Failed to stitch scrolling screenshot."))
        }

        let logicalSize = CGSize(
            width: CGFloat(finalImage.width) / scale,
            height: CGFloat(finalImage.height) / scale
        )
        return .success(
            CapturedScreenshot(
                image: finalImage,
                displayScale: scale,
                logicalSize: logicalSize,
                sourceScreenFrame: screen.frame,
                notice: notice,
                captureMode: .scrolling,
                sourceAppName: previousActiveApp?.localizedName,
                sourceBundleID: previousActiveApp?.bundleIdentifier,
                sourceWindowTitle: previousActiveApp.flatMap {
                    ScreenshotCaptureCoordinator.frontmostWindowTitle(for: $0.processIdentifier)
                }
            )
        )
    }

    private static var maxHeightNotice: String {
        String(
            localized: "Reached maximum scrolling height (16,000 px).",
            comment: "Notice toast shown when a scrolling screenshot hits the maximum pixel height cap."
        )
    }

    private static func initialGain(mode: ScrollInputMode, dyPixels: Int, scale: CGFloat, sentDelta: Int32) -> CGFloat {
        let raw = (CGFloat(dyPixels) / scale) / max(1, CGFloat(sentDelta))
        switch mode {
        case .continuousTrackpad:
            return max(0.25, min(4.0, raw))
        case .discreteLine:
            return max(4.0, min(160.0, raw))
        case .pageDownKey:
            return 1.0
        }
    }

    private func updateHUD(worker: ScrollingStitchWorker, totalHeight: Int, forcePreview: Bool) async {
        hudModel.pixelHeight = totalHeight
        let now = ContinuousClock.now
        if forcePreview || lastPreviewTime.duration(to: now) >= .milliseconds(150) {
            lastPreviewTime = now
            hudModel.previewImage = await worker.makePreviewImage()
        }
    }

    // MARK: - Damage-Driven Frame Settle Detection

    private func waitForSettledFrame(
        after startSeq: UInt64,
        baseline: CGImage,
        receiver: ScrollingStreamReceiver,
        motionTimeoutMs: Int,
        quietSettleMs: Int,
        maxWaitMs: Int
    ) async -> (sequence: UInt64, image: CGImage)? {
        let clock = ContinuousClock()
        let start = clock.now
        let motionDeadline = start.advanced(by: .milliseconds(motionTimeoutMs))
        let maxDeadline = start.advanced(by: .milliseconds(maxWaitMs))

        var lastSeq = startSeq
        var lastImg = baseline
        var sawMotion = false
        var stableCount = 0

        while clock.now < maxDeadline && !isCancelled && !isFinished {
            if !sawMotion {
                let remaining = clock.now.duration(to: motionDeadline)
                if remaining <= .zero {
                    return (lastSeq, lastImg)
                }
                guard let next = await receiver.nextFrame(after: lastSeq, timeout: remaining) else {
                    return (lastSeq, lastImg)
                }
                let diffFromBaseline = ScrollingStitcher.frameDifference(baseline, next.image)
                lastSeq = next.sequence
                lastImg = next.image
                if diffFromBaseline > 0.35 {
                    sawMotion = true
                }
            } else {
                // SCStream is damage-driven: silence for quietSettleMs means scrolling has stopped.
                guard let next = await receiver.nextFrame(after: lastSeq, timeout: .milliseconds(quietSettleMs)) else {
                    return (lastSeq, lastImg)
                }
                let diffFromPrev = ScrollingStitcher.frameDifference(lastImg, next.image)
                lastSeq = next.sequence
                lastImg = next.image
                if diffFromPrev < 0.25 {
                    stableCount += 1
                    if stableCount >= 1 {
                        return (lastSeq, lastImg)
                    }
                } else {
                    stableCount = 0
                }
            }
        }

        return (lastSeq, lastImg)
    }

    // MARK: - Multi-Strategy Scroll Injection

    private func sendScroll(mode: ScrollInputMode, at cgPoint: CGPoint, delta: Int32) async {
        switch mode {
        case .continuousTrackpad:
            await postContinuousTrackpadBurst(at: cgPoint, totalDelta: delta)
        case .discreteLine:
            postDiscreteLineScroll(at: cgPoint, lines: delta)
        case .pageDownKey:
            postPageDownKey()
        }
    }

    /// Sends a trackpad-style burst (began 0 → changed chunks → ended 0) spaced at 8ms
    /// so macOS HID / Blink's coalescer don't swallow or clamp large jumps down to ~200 px.
    private func postContinuousTrackpadBurst(at cgPoint: CGPoint, totalDelta: Int32) async {
        guard totalDelta != 0 else { return }
        let source = CGEventSource(stateID: .privateState)
        let sign: Int32 = totalDelta < 0 ? -1 : 1
        let magnitude = abs(totalDelta)
        let maxChunk: Int32 = 220
        let chunkCount = max(1, min(12, Int((Float(magnitude) / Float(maxChunk)).rounded(.up))))

        let base = magnitude / Int32(chunkCount)
        let remainder = magnitude % Int32(chunkCount)

        postTrackpadWheelEvent(source: source, at: cgPoint, delta: 0, phase: 1) // 1 = began
        for i in 0..<chunkCount {
            if isCancelled || isFinished { return }
            let chunkMag = base + (i < Int(remainder) ? 1 : 0)
            let chunk = sign * chunkMag
            postTrackpadWheelEvent(source: source, at: cgPoint, delta: chunk, phase: 2) // 2 = changed
            try? await Task.sleep(for: .milliseconds(8))
        }
        postTrackpadWheelEvent(source: source, at: cgPoint, delta: 0, phase: 4) // 4 = ended
    }

    private func postTrackpadWheelEvent(source: CGEventSource?, at cgPoint: CGPoint, delta: Int32, phase: Int64) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }
        event.location = cgPoint
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        event.post(tap: .cghidEventTap)
    }

    private func postDiscreteLineScroll(at cgPoint: CGPoint, lines: Int32) {
        let source = CGEventSource(stateID: .privateState)
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 1,
            wheel1: lines,
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }
        event.location = cgPoint
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        event.post(tap: .cghidEventTap)
    }

    private func postPageDownKey() {
        let source = CGEventSource(stateID: .privateState)
        let pageDownKeyCode: CGKeyCode = 121
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: pageDownKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: pageDownKeyCode, keyDown: false) else {
            return
        }
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // MARK: - Controls & Keyboard Monitors

    private func finishFromHUD() {
        isFinished = true
    }

    private func cancelFromHUD() {
        isCancelled = true
    }

    private func installKeyMonitors() {
        let keyHandler: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            switch event.keyCode {
            case 53: // Escape
                self.cancelFromHUD()
            case 36, 76, 49: // Return / Enter / Space
                self.finishFromHUD()
            default:
                break
            }
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            Task { @MainActor in keyHandler(event) }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 || event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 {
                keyHandler(event)
                return nil
            }
            return event
        }
    }

    // MARK: - Panels & Lifecycle

    private func presentPanels() {
        let margin: CGFloat = 6
        let borderFrame = captureRectAppKit.insetBy(dx: -margin, dy: -margin)
        let border = ScrollingBorderPanel(
            contentRect: borderFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        border.setFrame(borderFrame, display: false)
        border.level = .floating
        border.ignoresMouseEvents = true
        border.sharingType = .none
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.animationBehavior = .none
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        border.contentView = ScrollingBorderView(frame: NSRect(origin: .zero, size: borderFrame.size), insetMargin: margin)
        border.orderFrontRegardless()
        self.borderPanel = border

        let hudView = ScrollingHUDView(
            model: hudModel,
            onDone: { [weak self] in self?.finishFromHUD() },
            onCancel: { [weak self] in self?.cancelFromHUD() }
        )
        let hosting = ScrollingHUDHostingView(rootView: hudView)
        let hudSize = hosting.fittingSize
        let hudFrame = Self.preferredHUDFrame(size: hudSize, captureRect: captureRectAppKit, screen: screen)
        let hud = ScrollingHUDPanel(
            contentRect: hudFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.setFrame(hudFrame, display: false)
        hud.level = .floating
        hud.becomesKeyOnlyIfNeeded = true
        hud.sharingType = .none
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = false
        hud.animationBehavior = .none
        hud.hidesOnDeactivate = false
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hud.contentView = hosting
        hud.orderFrontRegardless()
        self.hudPanel = hud
    }

    private static func preferredHUDFrame(size: CGSize, captureRect: CGRect, screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let gap: CGFloat = 14
        let w = max(192, ceil(size.width))
        let h = max(108, ceil(size.height))

        let originX: CGFloat
        let originY: CGFloat

        if captureRect.maxX + gap + w <= visible.maxX - 8 {
            originX = captureRect.maxX + gap
            originY = min(visible.maxY - h - 8, max(visible.minY + 8, captureRect.maxY - h))
        } else if captureRect.minX - gap - w >= visible.minX + 8 {
            originX = captureRect.minX - gap - w
            originY = min(visible.maxY - h - 8, max(visible.minY + 8, captureRect.maxY - h))
        } else if captureRect.minY - gap - h >= visible.minY + 8 {
            originX = min(visible.maxX - w - 8, max(visible.minX + 8, captureRect.midX - w / 2))
            originY = captureRect.minY - gap - h
        } else {
            originX = min(visible.maxX - w - 8, max(visible.minX + 8, visible.maxX - w - 16))
            originY = min(visible.maxY - h - 8, max(visible.minY + 8, captureRect.maxY - h))
        }

        return NSRect(x: round(originX), y: round(originY), width: w, height: h)
    }

    private func restoreTargetApp() {
        guard let previous = previousActiveApp, !previous.isTerminated else { return }
        NSApp.yieldActivation(to: previous)
        previous.activate()
    }

    private func teardown() {
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }

        if let s = stream {
            stream = nil
            Task.detached { try? await s.stopCapture() }
        }
        receiver?.stop()
        receiver = nil

        if let border = borderPanel {
            border.orderOut(nil)
            border.contentView = nil
            border.close()
            borderPanel = nil
        }
        if let hud = hudPanel {
            hud.orderOut(nil)
            hud.contentView = nil
            hud.close()
            hudPanel = nil
        }
    }
}
