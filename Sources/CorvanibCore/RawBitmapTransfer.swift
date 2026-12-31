import Foundation
#if canImport(CoreGraphics) && canImport(Darwin)
import CoreGraphics
import Darwin
import ImageIO

/// Fast, lossless, zero-swizzle cross-process `CGImage` transfer between `Corvanib.app`
/// and `Talon.app`.
///
/// Writes native pixel buffers (typically Apple Silicon `32BGRA` + embedded ICC profile)
/// directly to a `0600` temp file with 64-byte pixel alignment and reads them back via
/// read-only `mmap` + `CGDataProvider`, avoiding ImageIO TIFF BGRA<->RGBA byte-swapping
/// and MainActor decode stalls.
public enum RawBitmapTransfer {
    private static let magic: UInt32 = 0x544C_4E31 // "TLN1"
    private static let version: UInt32 = 1
    private static let headerSize = 48
    private static let pixelAlignment = 64

    /// Writes `image` losslessly in native pixel format to `fileURL` with `0600` permissions.
    @discardableResult
    public static func write(_ image: CGImage, to fileURL: URL) -> Bool {
        guard let prepared = prepareTightPixelSource(from: image) else {
            return false
        }

        let iccData = prepared.colorSpace?.copyICCData() as Data? ?? Data()
        let iccLength = iccData.count
        let unalignedPixelOffset = headerSize + iccLength
        let pixelOffset = (unalignedPixelOffset + pixelAlignment - 1) & ~(pixelAlignment - 1)
        let paddingLength = pixelOffset - unalignedPixelOffset
        let pixelByteCount = UInt64(prepared.bytesPerRow) * UInt64(prepared.height)

        var header = Data(capacity: headerSize)
        appendLE(magic, to: &header)
        appendLE(version, to: &header)
        appendLE(UInt32(prepared.width), to: &header)
        appendLE(UInt32(prepared.height), to: &header)
        appendLE(UInt32(prepared.bitsPerComponent), to: &header)
        appendLE(UInt32(prepared.bitsPerPixel), to: &header)
        appendLE(UInt32(prepared.bytesPerRow), to: &header)
        appendLE(prepared.bitmapInfo.rawValue, to: &header)
        appendLE(UInt32(iccLength), to: &header)
        appendLE(UInt32(pixelOffset), to: &header)
        appendLE(pixelByteCount, to: &header)

        let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return false }

        var success = false
        defer {
            Darwin.close(fd)
            if !success {
                Darwin.unlink(fileURL.path)
            }
        }

        // Write header, ICC profile, alignment padding, and raw pixels without copying the pixel buffer.
        guard writeAll(fd: fd, data: header) else { return false }
        if !iccData.isEmpty {
            guard writeAll(fd: fd, data: iccData) else { return false }
        }
        if paddingLength > 0 {
            var zeros = [UInt8](repeating: 0, count: paddingLength)
            guard writeAll(fd: fd, pointer: &zeros, count: paddingLength) else { return false }
        }

        let pixelBase = CFDataGetBytePtr(prepared.pixelCFData)
        guard let pixelBase else { return false }
        guard writeAll(fd: fd, pointer: pixelBase, count: Int(pixelByteCount)) else { return false }

        success = true
        return true
    }

    /// Reads a raw bitmap written by `write(_:to:)` using zero-copy `mmap` backed by a
    /// `CGDataProvider` that calls `munmap` when the `CGImage` is deallocated.
    /// Falls back to `CGImageSource` for standard image formats (TIFF, PNG, etc.).
    public static func read(atPath path: String, unlinkAfterMap: Bool = false) -> CGImage? {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            Darwin.close(fd)
            return nil
        }

        let fileSize = Int(st.st_size)
        guard fileSize >= headerSize else {
            Darwin.close(fd)
            return loadFallbackImage(atPath: path, unlinkAfterLoad: unlinkAfterMap)
        }

        let mapped = mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, fd, 0)
        Darwin.close(fd)
        guard mapped != MAP_FAILED, let basePtr = mapped else {
            return loadFallbackImage(atPath: path, unlinkAfterLoad: unlinkAfterMap)
        }

        let raw = UnsafeRawBufferPointer(start: basePtr, count: fileSize)
        let fileMagic = readUInt32LE(raw, offset: 0)
        let fileVersion = readUInt32LE(raw, offset: 4)
        guard fileMagic == magic, fileVersion == version else {
            munmap(basePtr, fileSize)
            return loadFallbackImage(atPath: path, unlinkAfterLoad: unlinkAfterMap)
        }

        let width = Int(readUInt32LE(raw, offset: 8))
        let height = Int(readUInt32LE(raw, offset: 12))
        let bitsPerComponent = Int(readUInt32LE(raw, offset: 16))
        let bitsPerPixel = Int(readUInt32LE(raw, offset: 20))
        let bytesPerRow = Int(readUInt32LE(raw, offset: 24))
        let bitmapInfo = CGBitmapInfo(rawValue: readUInt32LE(raw, offset: 28))
        let iccLength = Int(readUInt32LE(raw, offset: 32))
        let pixelOffset = Int(readUInt32LE(raw, offset: 36))
        let pixelByteCount = readUInt64LE(raw, offset: 40)

        let expectedPixels = UInt64(bytesPerRow) * UInt64(height)
        let minRowBytes = width * max(1, bitsPerPixel / 8)
        guard width > 0, height > 0,
              bitsPerComponent > 0, bitsPerPixel >= bitsPerComponent,
              bytesPerRow >= minRowBytes,
              iccLength >= 0,
              pixelOffset >= headerSize + iccLength,
              pixelByteCount == expectedPixels,
              UInt64(pixelOffset) + pixelByteCount <= UInt64(fileSize) else {
            munmap(basePtr, fileSize)
            return nil
        }

        let colorSpace: CGColorSpace = {
            if iccLength > 0 {
                let iccData = Data(bytes: basePtr.advanced(by: headerSize), count: iccLength)
                if let iccSpace = CGColorSpace(iccData: iccData as CFData) {
                    return iccSpace
                }
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        // Safe on POSIX/macOS: the kernel keeps the mapped vnode alive until `munmap`.
        if unlinkAfterMap {
            Darwin.unlink(path)
        }

        let region = MappedRegion(base: basePtr, length: fileSize)
        let info = Unmanaged.passRetained(region).toOpaque()
        let pixelPtr = basePtr.advanced(by: pixelOffset)

        guard let provider = CGDataProvider(
            dataInfo: info,
            data: pixelPtr,
            size: Int(pixelByteCount),
            releaseData: { info, _, _ in
                guard let info else { return }
                let box = Unmanaged<MappedRegion>.fromOpaque(info).takeRetainedValue()
                box.unmap()
            }
        ) else {
            Unmanaged<MappedRegion>.fromOpaque(info).release()
            region.unmap()
            return nil
        }

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: bitsPerComponent,
            bitsPerPixel: bitsPerPixel,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Internal Helpers

    private final class MappedRegion {
        let base: UnsafeMutableRawPointer
        let length: Int
        private var isUnmapped = false

        init(base: UnsafeMutableRawPointer, length: Int) {
            self.base = base
            self.length = length
        }

        func unmap() {
            guard !isUnmapped else { return }
            isUnmapped = true
            munmap(base, length)
        }
    }

    private struct PreparedBitmap {
        let width: Int
        let height: Int
        let bitsPerComponent: Int
        let bitsPerPixel: Int
        let bytesPerRow: Int
        let bitmapInfo: CGBitmapInfo
        let colorSpace: CGColorSpace?
        let pixelCFData: CFData
    }

    private static func prepareTightPixelSource(from image: CGImage) -> PreparedBitmap? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        // Fast path: already a tight, standard 8-bit 32-bpp RGB bitmap (matches ScreenCaptureKit,
        // cropDisplaySnapshot, and CGContext.makeImage() with zero extra allocation or swizzle).
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.colorSpace?.model == .rgb,
           let cfData = image.dataProvider?.data {
            let expectedBytes = image.bytesPerRow * height
            if expectedBytes > 0, CFDataGetLength(cfData) == expectedBytes {
                return PreparedBitmap(
                    width: width,
                    height: height,
                    bitsPerComponent: image.bitsPerComponent,
                    bitsPerPixel: image.bitsPerPixel,
                    bytesPerRow: image.bytesPerRow,
                    bitmapInfo: image.bitmapInfo,
                    colorSpace: image.colorSpace,
                    pixelCFData: cfData
                )
            }
        }

        // Fallback: normalize cropped sub-images, non-standard pixel formats, or page-padded
        // IOSurface buffers into a tight native BGRA8888 bitmap once without RGBA swizzling.
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let preferredSpace: CGColorSpace = {
            if let space = image.colorSpace, space.model == .rgb {
                return space
            }
            return srgb
        }()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: bitmapInfo
        )
        guard let ctx else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let tight = ctx.makeImage(), let cfData = tight.dataProvider?.data else {
            return nil
        }
        let expectedBytes = tight.bytesPerRow * tight.height
        guard expectedBytes > 0, CFDataGetLength(cfData) >= expectedBytes else {
            return nil
        }
        return PreparedBitmap(
            width: tight.width,
            height: tight.height,
            bitsPerComponent: tight.bitsPerComponent,
            bitsPerPixel: tight.bitsPerPixel,
            bytesPerRow: tight.bytesPerRow,
            bitmapInfo: tight.bitmapInfo,
            colorSpace: tight.colorSpace,
            pixelCFData: cfData
        )
    }

    private static func loadFallbackImage(atPath path: String, unlinkAfterLoad: Bool) -> CGImage? {
        defer {
            if unlinkAfterLoad {
                Darwin.unlink(path)
            }
        }
        let url = URL(fileURLWithPath: path)
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ value: UInt64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt32LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt32 {
        var value: UInt32 = 0
        withUnsafeMutableBytes(of: &value) { dst in
            dst.copyBytes(from: raw[offset..<(offset + 4)])
        }
        return UInt32(littleEndian: value)
    }

    private static func readUInt64LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        withUnsafeMutableBytes(of: &value) { dst in
            dst.copyBytes(from: raw[offset..<(offset + 8)])
        }
        return UInt64(littleEndian: value)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, pointer: base, count: raw.count)
        }
    }

    private static func writeAll(fd: Int32, pointer: UnsafeRawPointer, count: Int) -> Bool {
        var written = 0
        while written < count {
            let n = Darwin.write(fd, pointer.advanced(by: written), count - written)
            if n > 0 {
                written += n
                continue
            }
            if n == -1 && errno == EINTR {
                continue
            }
            return false
        }
        return true
    }
}
#endif
