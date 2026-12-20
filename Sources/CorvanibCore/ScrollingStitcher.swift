import Accelerate
import CoreGraphics
import Foundation

public struct ScrollingStitchConfig: Sendable, Equatable {
    public var maxPixelHeight: Int
    public var displayScale: CGFloat
    public var minOverlapFraction: CGFloat
    public var maxStickyHeaderFraction: CGFloat
    public var maxStickyFooterFraction: CGFloat
    /// 0–255 luma mean absolute difference below which a row is considered static.
    public var rowStaticTolerance: Float
    /// 0–255 trimmed luma MAD threshold for accepting a vertical shift match.
    public var matchMaxError: Float

    public init(
        maxPixelHeight: Int = 16_000,
        displayScale: CGFloat = 2.0,
        minOverlapFraction: CGFloat = 0.15,
        maxStickyHeaderFraction: CGFloat = 0.35,
        maxStickyFooterFraction: CGFloat = 0.25,
        rowStaticTolerance: Float = 2.0,
        matchMaxError: Float = 8.0
    ) {
        self.maxPixelHeight = maxPixelHeight
        self.displayScale = displayScale
        self.minOverlapFraction = minOverlapFraction
        self.maxStickyHeaderFraction = maxStickyHeaderFraction
        self.maxStickyFooterFraction = maxStickyFooterFraction
        self.rowStaticTolerance = rowStaticTolerance
        self.matchMaxError = matchMaxError
    }
}

public enum ScrollingStitchOutcome: Equatable, Sendable {
    case initialFrame(totalPixelHeight: Int)
    case appended(deltaY: Int, totalPixelHeight: Int, confidence: Float)
    case unchanged
    case scrolledUp(deltaY: Int)
    case overlapLost
    case reachedMaxHeight(totalPixelHeight: Int)
}

/// Deterministic vertical image stitcher using coarse-to-fine `vDSP` matching with
/// automatic sticky header/footer, scrollbar, and fixed sidebar exclusion.
public final class ScrollingStitcher {
    public let config: ScrollingStitchConfig

    public private(set) var width: Int = 0
    public private(set) var totalPixelHeight: Int = 0
    public private(set) var frameCount: Int = 0
    public private(set) var topStickyHeight: Int = 0
    public private(set) var bottomStickyHeight: Int = 0

    private var frameHeight: Int = 0
    private var scrollbarMaskPx: Int = 0
    private var firstFrame: CGImage?
    private var lastFrame: CGImage?
    private var prevPrepared: PreparedFrame?
    private var prevCommittedEndRow: Int = 0
    private var strips: [CommittedStrip] = []
    private var hasCommittedInitialStrip = false
    private var hitMaxHeight = false

    private struct CommittedStrip {
        let image: CGImage
        var validHeight: Int
    }

    private struct PreparedFrame {
        let width: Int
        let height: Int
        /// Row-major top-down 8-bit grayscale (`gray[0 ..< width]` is the top row).
        let gray: [UInt8]
        let w4: Int
        let h4: Int
        let luma4x: [Float]
        let gradX4x: [Float]
    }

    private struct MatchCandidate {
        let dy: Int
        let error: Float
    }

    public init(config: ScrollingStitchConfig = ScrollingStitchConfig()) {
        self.config = config
    }

    /// Computes a quick 0–255 difference score between two frames (used for settle detection).
    /// Blends global MAD with changed-pixel fraction so sparse white pages still register motion.
    public static func frameDifference(_ a: CGImage, _ b: CGImage) -> Float {
        guard a.width == b.width, a.height == b.height, a.width > 0, a.height > 0 else {
            return 255
        }
        guard let grayA = extractSampledGray(a, maxDimension: 160),
              let grayB = extractSampledGray(b, maxDimension: 160),
              grayA.count == grayB.count, !grayA.isEmpty else {
            return 255
        }
        var sum: Int = 0
        var changedPixels: Int = 0
        for i in 0..<grayA.count {
            let d = abs(Int(grayA[i]) - Int(grayB[i]))
            sum += d
            if d > 4 {
                changedPixels += 1
            }
        }
        let globalMAD = Float(sum) / Float(grayA.count)
        let changedFrac = Float(changedPixels) / Float(grayA.count)
        return max(globalMAD, changedFrac * 25.0)
    }

    public func append(_ frame: CGImage, allowReverseProbe: Bool = false) -> ScrollingStitchOutcome {
        guard frame.width > 0, frame.height > 0 else { return .overlapLost }

        if hitMaxHeight {
            return .reachedMaxHeight(totalPixelHeight: totalPixelHeight)
        }

        if firstFrame == nil {
            guard let copy = Self.copyBGRA(frame),
                  let prepared = prepareFrame(copy) else {
                return .overlapLost
            }
            width = copy.width
            frameHeight = copy.height
            scrollbarMaskPx = min(Int((20 * max(1, config.displayScale)).rounded()), max(0, width / 8))
            firstFrame = copy
            lastFrame = copy
            prevPrepared = prepared
            prevCommittedEndRow = copy.height
            totalPixelHeight = copy.height
            frameCount = 1
            return .initialFrame(totalPixelHeight: copy.height)
        }

        guard frame.width == width, frame.height == frameHeight else {
            return .overlapLost
        }
        guard let prev = prevPrepared,
              let curr = prepareFrame(frame) else {
            return .overlapLost
        }

        if isUnchanged(prev: prev, curr: curr) {
            return .unchanged
        }

        // Evaluate sticky bands before computing shift so fixed navbars/footers don't pull dy toward 0.
        let detected = detectStickyBands(prev: prev, curr: curr)
        let candidateTop: Int
        let candidateBottom: Int
        if !hasCommittedInitialStrip {
            candidateTop = detected.top
            candidateBottom = detected.bottom
        } else {
            let maxCombined = Int(CGFloat(frameHeight) * 0.60)
            let proposedTop = (detected.top > 0) ? max(topStickyHeight, detected.top) : topStickyHeight
            let proposedBottom = (detected.bottom > 0) ? max(bottomStickyHeight, detected.bottom) : bottomStickyHeight
            if proposedTop + proposedBottom <= maxCombined {
                candidateTop = proposedTop
                candidateBottom = proposedBottom
            } else {
                candidateTop = topStickyHeight
                candidateBottom = bottomStickyHeight
            }
        }

        let usableTop = candidateTop
        let usableBottom = frameHeight - candidateBottom
        let usableH = usableBottom - usableTop
        guard usableH >= 32 else {
            return .overlapLost
        }

        let minOverlap = max(16, Int(CGFloat(usableH) * config.minOverlapFraction))
        let maxShift = usableH - minOverlap
        guard maxShift >= 1 else {
            return .overlapLost
        }

        let activeCols = activeColumns4x(prev: prev, curr: curr, usableTop: usableTop, usableBottom: usableBottom)

        let downMatch = findBestShift(
            prev: prev,
            curr: curr,
            usableTop: usableTop,
            usableBottom: usableBottom,
            maxShift: maxShift,
            activeCols4x: activeCols,
            downward: true
        )

        if allowReverseProbe {
            let upMatch = findBestShift(
                prev: prev,
                curr: curr,
                usableTop: usableTop,
                usableBottom: usableBottom,
                maxShift: maxShift,
                activeCols4x: activeCols,
                downward: false
            )
            if let up = upMatch, up.error <= config.matchMaxError {
                let downError = downMatch?.error ?? .greatestFiniteMagnitude
                if up.error + 0.5 < downError || downError > config.matchMaxError {
                    return .scrolledUp(deltaY: up.dy)
                }
            }
        }

        guard let best = downMatch, best.error <= config.matchMaxError else {
            // Check small upward range to ignore macOS rubber-band overscroll bounce cleanly.
            let bounceMax = min(240, maxShift)
            if bounceMax >= 1,
               let up = findBestShift(
                   prev: prev,
                   curr: curr,
                   usableTop: usableTop,
                   usableBottom: usableBottom,
                   maxShift: bounceMax,
                   activeCols4x: activeCols,
                   downward: false
               ),
               up.error <= config.matchMaxError {
                return .scrolledUp(deltaY: up.dy)
            }
            return .overlapLost
        }

        // Accept match and commit sticky bands discovered on this scroll.
        topStickyHeight = candidateTop
        bottomStickyHeight = candidateBottom

        guard let currCopy = Self.copyBGRA(frame) else {
            return .overlapLost
        }

        if !hasCommittedInitialStrip, let base = firstFrame {
            let initialEnd = max(1, frameHeight - bottomStickyHeight)
            guard let initialStrip = Self.cropTightBGRA(base, topRow: 0, height: initialEnd) else {
                return .overlapLost
            }
            strips.append(CommittedStrip(image: initialStrip, validHeight: initialEnd))
            prevCommittedEndRow = initialEnd
            hasCommittedInitialStrip = true
        }

        let dy = best.dy
        let currStartRow = prevCommittedEndRow - dy
        let currEndRow = frameHeight - bottomStickyHeight

        guard currStartRow >= topStickyHeight else {
            return .overlapLost
        }
        guard currEndRow > currStartRow else {
            return .unchanged
        }

        // Nudge the seam upward slightly inside the verified overlap to land on the lowest-error row.
        var bestTrim = 0
        if let lastStrip = strips.last {
            let maxTrim = min(24, currStartRow - topStickyHeight, lastStrip.validHeight - 1)
            if maxTrim >= 1 {
                var bestRowErr = singleRowMAD(prev: prev, rowA: prevCommittedEndRow - 1, curr: curr, rowB: currStartRow - 1)
                for trim in 1...maxTrim {
                    let prevRow = prevCommittedEndRow - trim - 1
                    let currRow = currStartRow - trim - 1
                    guard prevRow >= 0, currRow >= 0 else { break }
                    let err = singleRowMAD(prev: prev, rowA: prevRow, curr: curr, rowB: currRow)
                    if err < bestRowErr {
                        bestRowErr = err
                        bestTrim = trim
                    }
                }
                if bestTrim > 0 {
                    strips[strips.count - 1].validHeight -= bestTrim
                }
            }
        }

        let sliceTop = currStartRow - bestTrim
        let rawSliceHeight = currEndRow - sliceTop
        guard rawSliceHeight > 0 else {
            return .unchanged
        }

        let currentBodyHeight = strips.reduce(0) { $0 + $1.validHeight }
        let remaining = config.maxPixelHeight - currentBodyHeight - bottomStickyHeight

        if remaining <= 0 {
            hitMaxHeight = true
            totalPixelHeight = currentBodyHeight + bottomStickyHeight
            return .reachedMaxHeight(totalPixelHeight: totalPixelHeight)
        }

        let clampedSliceHeight = min(rawSliceHeight, remaining)
        guard let stripImage = Self.cropTightBGRA(currCopy, topRow: sliceTop, height: clampedSliceHeight) else {
            return .overlapLost
        }

        strips.append(CommittedStrip(image: stripImage, validHeight: clampedSliceHeight))
        prevCommittedEndRow = sliceTop + clampedSliceHeight
        lastFrame = currCopy
        prevPrepared = curr
        frameCount += 1
        totalPixelHeight = currentBodyHeight + clampedSliceHeight + bottomStickyHeight

        if rawSliceHeight > remaining || totalPixelHeight >= config.maxPixelHeight {
            hitMaxHeight = true
            return .reachedMaxHeight(totalPixelHeight: totalPixelHeight)
        }

        let confidence = max(0, min(1, 1 - best.error / max(0.001, config.matchMaxError)))
        return .appended(deltaY: dy, totalPixelHeight: totalPixelHeight, confidence: confidence)
    }

    public func finalize() -> CGImage? {
        guard let first = firstFrame else { return nil }
        if strips.isEmpty {
            return first
        }

        let bodyHeight = strips.reduce(0) { $0 + $1.validHeight }
        let footerHeight = min(bottomStickyHeight, lastFrame?.height ?? 0)
        let finalHeight = bodyHeight + footerHeight
        guard width > 0, finalHeight > 0 else { return first }

        guard let ctx = Self.makeBGRAContext(width: width, height: finalHeight, colorSpace: first.colorSpace) else {
            return first
        }
        ctx.interpolationQuality = .none

        var yTop = 0
        for strip in strips {
            let h = min(strip.validHeight, strip.image.height)
            guard h > 0 else { continue }
            let drawImage: CGImage
            if h < strip.image.height,
               let cropped = strip.image.cropping(to: CGRect(x: 0, y: 0, width: strip.image.width, height: h)) {
                drawImage = cropped
            } else {
                drawImage = strip.image
            }
            ctx.draw(drawImage, in: CGRect(x: 0, y: finalHeight - yTop - h, width: width, height: h))
            yTop += h
        }

        if footerHeight > 0, let last = lastFrame,
           let footerCrop = last.cropping(to: CGRect(x: 0, y: last.height - footerHeight, width: width, height: footerHeight)) {
            ctx.draw(footerCrop, in: CGRect(x: 0, y: 0, width: width, height: footerHeight))
        }

        return ctx.makeImage()
    }

    public func makePreviewImage(maxPixelWidth: Int = 144, maxPixelHeight: Int = 440) -> CGImage? {
        guard let first = firstFrame, width > 0, totalPixelHeight > 0 else { return nil }
        guard maxPixelWidth > 0, maxPixelHeight > 0 else { return nil }

        let scale = min(
            1.0,
            min(
                CGFloat(maxPixelWidth) / CGFloat(width),
                CGFloat(maxPixelHeight) / CGFloat(totalPixelHeight)
            )
        )
        let outW = max(1, Int((CGFloat(width) * scale).rounded()))
        let outH = max(1, Int((CGFloat(totalPixelHeight) * scale).rounded()))

        guard let ctx = Self.makeBGRAContext(width: outW, height: outH, colorSpace: first.colorSpace) else {
            return nil
        }
        ctx.interpolationQuality = .medium

        if strips.isEmpty {
            ctx.draw(first, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            return ctx.makeImage()
        }

        let totalH = CGFloat(totalPixelHeight)
        let scaleY = CGFloat(outH) / totalH
        var yTop: CGFloat = 0

        for strip in strips {
            let h = min(strip.validHeight, strip.image.height)
            guard h > 0 else { continue }
            let drawImage: CGImage
            if h < strip.image.height,
               let cropped = strip.image.cropping(to: CGRect(x: 0, y: 0, width: strip.image.width, height: h)) {
                drawImage = cropped
            } else {
                drawImage = strip.image
            }
            let destH = CGFloat(h) * scaleY
            let destY = CGFloat(outH) - (yTop + CGFloat(h)) * scaleY
            ctx.draw(drawImage, in: CGRect(x: 0, y: destY, width: CGFloat(outW), height: max(0.5, destH)))
            yTop += CGFloat(h)
        }

        let footerH = min(bottomStickyHeight, lastFrame?.height ?? 0)
        if footerH > 0, let last = lastFrame,
           let footerCrop = last.cropping(to: CGRect(x: 0, y: last.height - footerH, width: width, height: footerH)) {
            let destH = CGFloat(footerH) * scaleY
            ctx.draw(footerCrop, in: CGRect(x: 0, y: 0, width: CGFloat(outW), height: max(0.5, destH)))
        }

        return ctx.makeImage()
    }

    // MARK: - Frame Preparation

    private func prepareFrame(_ image: CGImage) -> PreparedFrame? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        var gray = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = gray.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        let w4 = max(1, w / 4)
        let h4 = max(1, h / 4)
        let count4 = w4 * h4
        var gray4 = [UInt8](repeating: 0, count: count4)
        let ok4: Bool = gray4.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w4,
                      height: h4,
                      bitsPerComponent: 8,
                      bytesPerRow: w4,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w4, height: h4))
            return true
        }
        guard ok4 else { return nil }

        var luma4x = [Float](repeating: 0, count: count4)
        vDSP_vfltu8(gray4, 1, &luma4x, 1, vDSP_Length(count4))

        var gradX4x = [Float](repeating: 0, count: count4)
        if w4 > 1 {
            let rowLen = vDSP_Length(w4 - 1)
            luma4x.withUnsafeBufferPointer { lumaPtr in
                gradX4x.withUnsafeMutableBufferPointer { gradPtr in
                    guard let lumaBase = lumaPtr.baseAddress,
                          let gradBase = gradPtr.baseAddress else { return }
                    for y4 in 0..<h4 {
                        let off = y4 * w4
                        vDSP_vsub(lumaBase + off, 1, lumaBase + off + 1, 1, gradBase + off, 1, rowLen)
                        vDSP_vabs(gradBase + off, 1, gradBase + off, 1, rowLen)
                    }
                }
            }
        }

        return PreparedFrame(width: w, height: h, gray: gray, w4: w4, h4: h4, luma4x: luma4x, gradX4x: gradX4x)
    }

    // MARK: - Unchanged & Sticky Detection

    private func isUnchanged(prev: PreparedFrame, curr: PreparedFrame) -> Bool {
        let usableW = max(1, prev.width - scrollbarMaskPx)
        let rowStep = max(1, prev.height / 200)
        let colStep = max(1, usableW / 160)

        var totalDiff = 0
        var samples = 0
        var changedRows = 0
        var testedRows = 0

        prev.gray.withUnsafeBufferPointer { p in
            curr.gray.withUnsafeBufferPointer { c in
                var y = 0
                while y < prev.height {
                    let off = y * prev.width
                    var rowDiff = 0
                    var rowCount = 0
                    var x = 0
                    while x < usableW {
                        let d = abs(Int(p[off + x]) - Int(c[off + x]))
                        rowDiff += d
                        rowCount += 1
                        x += colStep
                    }
                    totalDiff += rowDiff
                    samples += rowCount
                    testedRows += 1
                    if rowCount > 0 && Float(rowDiff) / Float(rowCount) > 0.6 {
                        changedRows += 1
                    }
                    y += rowStep
                }
            }
        }

        guard samples > 0, testedRows > 0 else { return true }
        let globalMAD = Float(totalDiff) / Float(samples)
        let changedFraction = Float(changedRows) / Float(testedRows)
        return globalMAD < 0.35 && changedFraction < 0.005
    }

    private func detectStickyBands(prev: PreparedFrame, curr: PreparedFrame) -> (top: Int, bottom: Int) {
        let usableW = max(1, prev.width - scrollbarMaskPx)
        let colStep = max(1, usableW / 96)
        let maxTop = Int(CGFloat(prev.height) * config.maxStickyHeaderFraction)
        let maxBottom = Int(CGFloat(prev.height) * config.maxStickyFooterFraction)
        let marginPad = Int((8 * max(1, config.displayScale)).rounded())

        func rowStats(_ y: Int) -> (mad: Float, energy: Float) {
            let off = y * prev.width
            var diffSum = 0
            var energySum = 0
            var count = 0
            var lastVal = Int(prev.gray[off])
            var x = 0
            while x < usableW {
                let pv = Int(prev.gray[off + x])
                let cv = Int(curr.gray[off + x])
                diffSum += abs(pv - cv)
                energySum += abs(pv - lastVal)
                lastVal = pv
                count += 1
                x += colStep
            }
            guard count > 0 else { return (0, 0) }
            let inv = 1.0 / Float(count)
            return (Float(diffSum) * inv, Float(energySum) * inv)
        }

        // Top sticky band scan
        var firstChangingTop = maxTop
        var lastTexturedTop = -1
        for y in 0..<maxTop {
            let s = rowStats(y)
            if s.mad > config.rowStaticTolerance {
                firstChangingTop = y
                break
            }
            if s.energy > 2.5 {
                lastTexturedTop = y
            }
        }
        let detectedTop: Int
        if lastTexturedTop < 0 {
            detectedTop = 0
        } else {
            detectedTop = min(maxTop, min(firstChangingTop, lastTexturedTop + marginPad))
        }

        // Bottom sticky band scan
        var firstChangingBottomOffset = maxBottom
        var lastTexturedBottomOffset = -1
        for offset in 0..<maxBottom {
            let y = prev.height - 1 - offset
            let s = rowStats(y)
            if s.mad > config.rowStaticTolerance {
                firstChangingBottomOffset = offset
                break
            }
            if s.energy > 2.5 {
                lastTexturedBottomOffset = offset
            }
        }
        let detectedBottom: Int
        if lastTexturedBottomOffset < 0 {
            detectedBottom = 0
        } else {
            detectedBottom = min(maxBottom, min(firstChangingBottomOffset, lastTexturedBottomOffset + marginPad))
        }

        return (detectedTop, detectedBottom)
    }

    // MARK: - Column Activity Mask

    private func activeColumns4x(
        prev: PreparedFrame,
        curr: PreparedFrame,
        usableTop: Int,
        usableBottom: Int
    ) -> [Int] {
        let usableW4 = max(1, (prev.width - scrollbarMaskPx) / 4)
        let top4 = max(0, usableTop / 4)
        let bottom4 = min(prev.h4, max(top4 + 1, usableBottom / 4))
        let rows = bottom4 - top4
        guard rows > 0 else { return Array(0..<usableW4) }

        var active: [Int] = []
        active.reserveCapacity(usableW4)

        let invRows = 1.0 / Float(rows)
        for x4 in 0..<usableW4 {
            var sum: Float = 0
            for y4 in top4..<bottom4 {
                let idx = y4 * prev.w4 + x4
                sum += abs(prev.luma4x[idx] - curr.luma4x[idx])
            }
            if sum * invRows > 1.0 {
                active.append(x4)
            }
        }

        let fraction = Float(active.count) / Float(usableW4)
        // Lower bound of 5% (min 4 cols) keeps narrow text columns on wide white pages
        // from falling back to all columns where 85% trimming would discard the text itself.
        if active.count >= 4 && fraction >= 0.05 && fraction < 0.95 {
            return active
        }
        return Array(0..<usableW4)
    }

    // MARK: - Coarse-to-Fine Shift Matching

    private func findBestShift(
        prev: PreparedFrame,
        curr: PreparedFrame,
        usableTop: Int,
        usableBottom: Int,
        maxShift: Int,
        activeCols4x: [Int],
        downward: Bool
    ) -> MatchCandidate? {
        guard !activeCols4x.isEmpty else { return nil }

        let top4 = usableTop / 4
        let bottom4 = min(prev.h4, usableBottom / 4)
        let usableH4 = bottom4 - top4
        let maxShift4 = min(maxShift / 4, usableH4 - 2)

        // Build 1x fine columns corresponding to active 4x columns, capped at 320 samples.
        let fineCols = makeFineSampleColumns(activeCols4x: activeCols4x, width: prev.width - scrollbarMaskPx)
        guard !fineCols.isEmpty else { return nil }

        if maxShift4 < 2 {
            // Very small viewport fallback: direct fine search.
            var best: MatchCandidate?
            for dy in 1...maxShift {
                let err = fineTrimmedError(
                    prev: prev,
                    curr: curr,
                    usableTop: usableTop,
                    usableBottom: usableBottom,
                    dy: dy,
                    downward: downward,
                    sampleCols: fineCols
                )
                if best == nil || err < best!.error {
                    best = MatchCandidate(dy: dy, error: err)
                }
            }
            return best
        }

        // Coarse pass over contiguous 24-float per-row signatures (16 luma + 8 gradient buckets).
        // Each candidate shift scores the entire overlap in a single vDSP pass with zero inner loops.
        let lumaBuckets = 16
        let gradBuckets = 8
        let sigWidth = lumaBuckets + gradBuckets
        let lumaCols = Self.evenlySpaced(from: activeCols4x, count: lumaBuckets)
        let gradCols = Self.evenlySpaced(from: activeCols4x, count: gradBuckets)

        var sigPrev = [Float](repeating: 0, count: usableH4 * sigWidth)
        var sigCurr = [Float](repeating: 0, count: usableH4 * sigWidth)

        Self.fillRowSignatures(
            out: &sigPrev,
            luma: prev.luma4x,
            grad: prev.gradX4x,
            w4: prev.w4,
            top4: top4,
            rowCount: usableH4,
            lumaCols: lumaCols,
            gradCols: gradCols,
            sigWidth: sigWidth
        )
        Self.fillRowSignatures(
            out: &sigCurr,
            luma: curr.luma4x,
            grad: curr.gradX4x,
            w4: curr.w4,
            top4: top4,
            rowCount: usableH4,
            lumaCols: lumaCols,
            gradCols: gradCols,
            sigWidth: sigWidth
        )

        var scores = [Float](repeating: .greatestFiniteMagnitude, count: maxShift4 + 1)
        var diffBuf = [Float](repeating: 0, count: usableH4 * sigWidth)
        var absBuf = [Float](repeating: 0, count: usableH4 * sigWidth)

        sigPrev.withUnsafeBufferPointer { pPtr in
            sigCurr.withUnsafeBufferPointer { cPtr in
                diffBuf.withUnsafeMutableBufferPointer { dPtr in
                    absBuf.withUnsafeMutableBufferPointer { aPtr in
                        guard let pBase = pPtr.baseAddress,
                              let cBase = cPtr.baseAddress,
                              let dBase = dPtr.baseAddress,
                              let aBase = aPtr.baseAddress else { return }
                        for dy4 in 1...maxShift4 {
                            let overlap4 = usableH4 - dy4
                            let elemCount = vDSP_Length(overlap4 * sigWidth)
                            let pStart = (downward ? dy4 : 0) * sigWidth
                            let cStart = (downward ? 0 : dy4) * sigWidth
                            vDSP_vsub(cBase + cStart, 1, pBase + pStart, 1, dBase, 1, elemCount)
                            vDSP_vabs(dBase, 1, aBase, 1, elemCount)
                            var mean: Float = 0
                            vDSP_meanv(aBase, 1, &mean, elemCount)
                            scores[dy4] = mean
                        }
                    }
                }
            }
        }

        // Pick top 2 distinct coarse minima separated by at least 2 coarse steps.
        let ordered = (1...maxShift4).sorted { scores[$0] < scores[$1] }
        var topCoarse: [Int] = []
        for c in ordered {
            if topCoarse.allSatisfy({ abs($0 - c) >= 2 }) {
                topCoarse.append(c)
                if topCoarse.count == 2 { break }
            }
        }

        // Fine pass at native 1x resolution around each top coarse candidate,
        // then re-score near-ties densely (rowStep = 1) to eliminate periodic line-grid aliasing.
        var candidates: [MatchCandidate] = []
        var tested = Set<Int>()
        for coarse in topCoarse {
            let center = coarse * 4
            let lo = max(1, center - 5)
            let hi = min(maxShift, center + 5)
            for dy in lo...hi {
                guard tested.insert(dy).inserted else { continue }
                let err = fineTrimmedError(
                    prev: prev,
                    curr: curr,
                    usableTop: usableTop,
                    usableBottom: usableBottom,
                    dy: dy,
                    downward: downward,
                    sampleCols: fineCols
                )
                candidates.append(MatchCandidate(dy: dy, error: err))
            }
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.error < $1.error }
        let minErr = candidates[0].error
        let tiePool = candidates.prefix(5).filter { $0.error <= minErr + 1.0 }
        guard tiePool.count > 1 else {
            return candidates[0]
        }

        var best: MatchCandidate?
        for cand in tiePool {
            let denseErr = fineTrimmedError(
                prev: prev,
                curr: curr,
                usableTop: usableTop,
                usableBottom: usableBottom,
                dy: cand.dy,
                downward: downward,
                sampleCols: fineCols,
                forceDenseRows: true
            )
            if best == nil || denseErr < best!.error {
                best = MatchCandidate(dy: cand.dy, error: denseErr)
            }
        }
        return best
    }

    private static func evenlySpaced(from cols: [Int], count: Int) -> [Int] {
        guard !cols.isEmpty, count > 0 else { return [] }
        if cols.count <= count {
            return cols
        }
        var out: [Int] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let idx = (i * cols.count) / count
            out.append(cols[idx])
        }
        return out
    }

    private static func fillRowSignatures(
        out: inout [Float],
        luma: [Float],
        grad: [Float],
        w4: Int,
        top4: Int,
        rowCount: Int,
        lumaCols: [Int],
        gradCols: [Int],
        sigWidth: Int
    ) {
        let lumaWeight: Float = 0.6
        let gradWeight: Float = 0.4
        let lCount = lumaCols.count
        let gCount = gradCols.count
        let gradOffset = sigWidth - 8 // always matches lumaBuckets = 16
        luma.withUnsafeBufferPointer { lPtr in
            grad.withUnsafeBufferPointer { gPtr in
                for r in 0..<rowCount {
                    let srcRow = (top4 + r) * w4
                    let dstRow = r * sigWidth
                    for i in 0..<lCount {
                        out[dstRow + i] = lPtr[srcRow + lumaCols[i]] * lumaWeight
                    }
                    for i in 0..<gCount {
                        out[dstRow + gradOffset + i] = gPtr[srcRow + gradCols[i]] * gradWeight
                    }
                }
            }
        }
    }

    private func makeFineSampleColumns(activeCols4x: [Int], width: Int) -> [Int] {
        guard width > 0, !activeCols4x.isEmpty else { return [] }
        let maxSamples = 64
        var cols: [Int] = []
        cols.reserveCapacity(min(maxSamples, activeCols4x.count))

        if activeCols4x.count <= maxSamples {
            for x4 in activeCols4x {
                cols.append(min(width - 1, x4 * 4 + 2))
            }
        } else {
            for i in 0..<maxSamples {
                let idx = (i * activeCols4x.count) / maxSamples
                cols.append(min(width - 1, activeCols4x[idx] * 4 + 2))
            }
        }
        return cols
    }

    /// Computes an 85% trimmed mean across sampled columns so localized animations don't corrupt matches.
    private func fineTrimmedError(
        prev: PreparedFrame,
        curr: PreparedFrame,
        usableTop: Int,
        usableBottom: Int,
        dy: Int,
        downward: Bool,
        sampleCols: [Int],
        forceDenseRows: Bool = false
    ) -> Float {
        let overlap = (usableBottom - usableTop) - dy
        guard overlap > 0, !sampleCols.isEmpty else { return .greatestFiniteMagnitude }

        let rowStep = forceDenseRows ? 1 : max(1, overlap / 180)
        var colSums = [Float](repeating: 0, count: sampleCols.count)
        var rowCount = 0

        prev.gray.withUnsafeBufferPointer { p in
            curr.gray.withUnsafeBufferPointer { c in
                var o = 0
                while o < overlap {
                    let pRow = (downward ? (usableTop + dy + o) : (usableTop + o)) * prev.width
                    let cRow = (downward ? (usableTop + o) : (usableTop + dy + o)) * curr.width
                    for i in 0..<sampleCols.count {
                        let x = sampleCols[i]
                        colSums[i] += Float(abs(Int(p[pRow + x]) - Int(c[cRow + x])))
                    }
                    rowCount += 1
                    o += rowStep
                }
            }
        }

        guard rowCount > 0 else { return .greatestFiniteMagnitude }
        let invRows = 1.0 / Float(rowCount)
        for i in 0..<colSums.count {
            colSums[i] *= invRows
        }

        colSums.sort()
        let keepCount = max(1, Int((Float(colSums.count) * 0.85).rounded(.down)))
        var total: Float = 0
        for i in 0..<keepCount {
            total += colSums[i]
        }
        return total / Float(keepCount)
    }

    private func singleRowMAD(prev: PreparedFrame, rowA: Int, curr: PreparedFrame, rowB: Int) -> Float {
        let usableW = max(1, prev.width - scrollbarMaskPx)
        let colStep = max(1, usableW / 320)
        let offA = rowA * prev.width
        let offB = rowB * curr.width
        var sum = 0
        var count = 0
        prev.gray.withUnsafeBufferPointer { p in
            curr.gray.withUnsafeBufferPointer { c in
                var x = 0
                while x < usableW {
                    sum += abs(Int(p[offA + x]) - Int(c[offB + x]))
                    count += 1
                    x += colStep
                }
            }
        }
        return count > 0 ? Float(sum) / Float(count) : 255
    }

    // MARK: - CoreGraphics Bitmap Helpers

    private static func makeBGRAContext(width: Int, height: Int, colorSpace: CGColorSpace?) -> CGContext? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let primary: CGColorSpace = (colorSpace?.model == .rgb) ? colorSpace! : srgb
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: primary,
            bitmapInfo: bitmapInfo
        ) {
            return ctx
        }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: bitmapInfo
        )
    }

    private static func copyBGRA(_ image: CGImage) -> CGImage? {
        guard let ctx = makeBGRAContext(width: image.width, height: image.height, colorSpace: image.colorSpace) else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    private static func cropTightBGRA(_ image: CGImage, topRow: Int, height: Int) -> CGImage? {
        let rect = CGRect(x: 0, y: topRow, width: image.width, height: height)
        guard let cropped = image.cropping(to: rect),
              let ctx = makeBGRAContext(width: cropped.width, height: cropped.height, colorSpace: image.colorSpace) else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        return ctx.makeImage()
    }

    private static func extractSampledGray(_ image: CGImage, maxDimension: Int) -> [UInt8]? {
        let scale = min(1.0, CGFloat(maxDimension) / CGFloat(max(image.width, image.height)))
        let w = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        var out = [UInt8](repeating: 0, count: w * h)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? out : nil
    }
}
