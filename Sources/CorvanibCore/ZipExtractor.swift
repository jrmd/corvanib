import Foundation
import zlib

/// Typed failures produced by `ZipExtractor`.
public enum ZipExtractorError: Error, LocalizedError, Equatable, Sendable {
    case unreadableArchive(String)
    case invalidArchive(String)
    case unsupportedFeature(String)
    case unsafePath(String)
    case decompressionFailed(String)
    case checksumMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableArchive(let message),
             .invalidArchive(let message),
             .unsupportedFeature(let message),
             .unsafePath(let message),
             .decompressionFailed(let message),
             .checksumMismatch(let message):
            return message
        }
    }
}

/// Zero-dependency, streaming in-process ZIP extractor backed by Darwin `zlib`.
///
/// Supports stored (method 0) and raw-deflated (method 8) entries, ZIP64 headers, CRC-32 verification,
/// and strict Zip-Slip / symlink path-traversal protection. Works identically on macOS and iOS.
public enum ZipExtractor {
    private static let localFileHeaderSignature: UInt32 = 0x0403_4b50
    private static let centralDirectorySignature: UInt32 = 0x0201_4b50
    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4b50
    private static let zip64EOCDLocatorSignature: UInt32 = 0x0706_4b50
    private static let zip64EOCDSignature: UInt32 = 0x0606_4b50

    private static let eocdMinSize = 22
    private static let maxCommentLength = 65_535
    private static let ioChunkSize = 64 * 1024

    private struct EOCD {
        let entryCount: UInt64
        let centralDirectorySize: UInt64
        let centralDirectoryOffset: UInt64
    }

    private struct CentralDirectoryEntry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let isDirectory: Bool
    }

    /// Extracts all entries from `zipURL` into `destinationDirectory`.
    public static func extract(
        zipURL: URL,
        to destinationDirectory: URL,
        fileManager: FileManager = .default
    ) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: zipURL)
        } catch {
            throw ZipExtractorError.unreadableArchive("Could not open zip archive \(zipURL.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            throw ZipExtractorError.unreadableArchive("Could not determine size of \(zipURL.lastPathComponent): \(error.localizedDescription)")
        }
        guard fileSize >= UInt64(eocdMinSize) else {
            throw ZipExtractorError.invalidArchive("Archive \(zipURL.lastPathComponent) is truncated or not a valid ZIP file.")
        }

        let eocd = try parseEndOfCentralDirectory(handle: handle, fileSize: fileSize)
        guard eocd.centralDirectoryOffset <= fileSize,
              eocd.centralDirectorySize <= fileSize - eocd.centralDirectoryOffset else {
            throw ZipExtractorError.invalidArchive("Central directory bounds exceed archive size.")
        }

        let cdData = try readExact(handle: handle, offset: eocd.centralDirectoryOffset, count: Int(eocd.centralDirectorySize))
        let entries = try parseCentralDirectory(data: cdData, expectedCount: eocd.entryCount)

        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destinationRoot = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = destinationRoot.path

        for entry in entries {
            let targetURL = try safeDestinationURL(for: entry.name, isDirectory: entry.isDirectory, root: destinationRoot, rootPath: rootPath)
            if entry.isDirectory {
                try fileManager.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            try fileManager.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let dataStart = try resolveLocalDataOffset(handle: handle, entry: entry, fileSize: fileSize)
            guard dataStart <= fileSize, entry.compressedSize <= fileSize - dataStart else {
                throw ZipExtractorError.invalidArchive("Entry '\(entry.name)' data extends past end of archive.")
            }

            if fileManager.fileExists(atPath: targetURL.path) {
                try fileManager.removeItem(at: targetURL)
            }
            guard fileManager.createFile(atPath: targetURL.path, contents: nil) else {
                throw ZipExtractorError.unreadableArchive("Could not create extracted file '\(entry.name)'.")
            }

            let outHandle = try FileHandle(forWritingTo: targetURL)
            do {
                defer { try? outHandle.close() }
                try handle.seek(toOffset: dataStart)
                switch entry.compressionMethod {
                case 0:
                    try extractStored(from: handle, to: outHandle, entry: entry)
                case 8:
                    try extractDeflated(from: handle, to: outHandle, entry: entry)
                default:
                    throw ZipExtractorError.unsupportedFeature("Unsupported ZIP compression method \(entry.compressionMethod) for '\(entry.name)'.")
                }
            } catch {
                try? fileManager.removeItem(at: targetURL)
                throw error
            }
        }
    }

    // MARK: - EOCD & ZIP64

    private static func parseEndOfCentralDirectory(handle: FileHandle, fileSize: UInt64) throws -> EOCD {
        let searchLength = Int(min(fileSize, UInt64(eocdMinSize + maxCommentLength)))
        let searchOffset = fileSize - UInt64(searchLength)
        let tail = try readExact(handle: handle, offset: searchOffset, count: searchLength)

        var eocdLocalOffset: Int?
        var cursor = tail.count - eocdMinSize
        while cursor >= 0 {
            if readUInt32(tail, at: cursor) == endOfCentralDirectorySignature {
                let commentLength = Int(readUInt16(tail, at: cursor + 20))
                if cursor + eocdMinSize + commentLength == tail.count {
                    eocdLocalOffset = cursor
                    break
                }
            }
            cursor -= 1
        }

        guard let localOffset = eocdLocalOffset else {
            throw ZipExtractorError.invalidArchive("Could not find ZIP End of Central Directory record.")
        }

        let diskNumber = readUInt16(tail, at: localOffset + 4)
        let cdDisk = readUInt16(tail, at: localOffset + 6)
        guard diskNumber == 0, cdDisk == 0 else {
            throw ZipExtractorError.unsupportedFeature("Multi-disk ZIP archives are not supported.")
        }

        let entries16 = readUInt16(tail, at: localOffset + 10)
        let cdSize32 = readUInt32(tail, at: localOffset + 12)
        let cdOffset32 = readUInt32(tail, at: localOffset + 16)

        let needsZip64 = entries16 == 0xFFFF || cdSize32 == 0xFFFF_FFFF || cdOffset32 == 0xFFFF_FFFF
        if !needsZip64 {
            return EOCD(
                entryCount: UInt64(entries16),
                centralDirectorySize: UInt64(cdSize32),
                centralDirectoryOffset: UInt64(cdOffset32)
            )
        }

        let eocdFileOffset = searchOffset + UInt64(localOffset)
        guard eocdFileOffset >= 20 else {
            throw ZipExtractorError.invalidArchive("Missing ZIP64 End of Central Directory locator.")
        }
        let locator = try readExact(handle: handle, offset: eocdFileOffset - 20, count: 20)
        guard readUInt32(locator, at: 0) == zip64EOCDLocatorSignature else {
            throw ZipExtractorError.invalidArchive("Invalid ZIP64 End of Central Directory locator.")
        }
        let zip64EOCDOffset = readUInt64(locator, at: 8)
        guard zip64EOCDOffset + 56 <= fileSize else {
            throw ZipExtractorError.invalidArchive("ZIP64 End of Central Directory record is out of bounds.")
        }
        let zip64 = try readExact(handle: handle, offset: zip64EOCDOffset, count: 56)
        guard readUInt32(zip64, at: 0) == zip64EOCDSignature else {
            throw ZipExtractorError.invalidArchive("Invalid ZIP64 End of Central Directory signature.")
        }
        let zip64Disk = readUInt32(zip64, at: 16)
        let zip64CDDisk = readUInt32(zip64, at: 20)
        guard zip64Disk == 0, zip64CDDisk == 0 else {
            throw ZipExtractorError.unsupportedFeature("Multi-disk ZIP64 archives are not supported.")
        }
        let totalEntries = readUInt64(zip64, at: 32)
        let cdSize = readUInt64(zip64, at: 40)
        let cdOffset = readUInt64(zip64, at: 48)
        return EOCD(entryCount: totalEntries, centralDirectorySize: cdSize, centralDirectoryOffset: cdOffset)
    }

    // MARK: - Central Directory Parsing

    private static func parseCentralDirectory(data: Data, expectedCount: UInt64) throws -> [CentralDirectoryEntry] {
        var entries: [CentralDirectoryEntry] = []
        entries.reserveCapacity(Int(min(expectedCount, 10_000)))
        var offset = 0

        for _ in 0..<expectedCount {
            guard offset + 46 <= data.count else {
                throw ZipExtractorError.invalidArchive("Central directory header is truncated.")
            }
            guard readUInt32(data, at: offset) == centralDirectorySignature else {
                throw ZipExtractorError.invalidArchive("Invalid central directory entry signature.")
            }

            let versionMadeBy = readUInt16(data, at: offset + 4)
            let flags = readUInt16(data, at: offset + 8)
            if (flags & 0x0001) != 0 {
                throw ZipExtractorError.unsupportedFeature("Encrypted ZIP entries are not supported.")
            }

            let compressionMethod = readUInt16(data, at: offset + 10)
            let crc32 = readUInt32(data, at: offset + 16)
            var compressedSize = UInt64(readUInt32(data, at: offset + 20))
            var uncompressedSize = UInt64(readUInt32(data, at: offset + 24))
            let filenameLength = Int(readUInt16(data, at: offset + 28))
            let extraLength = Int(readUInt16(data, at: offset + 30))
            let commentLength = Int(readUInt16(data, at: offset + 32))
            let externalAttributes = readUInt32(data, at: offset + 38)
            var localHeaderOffset = UInt64(readUInt32(data, at: offset + 42))

            let nameStart = offset + 46
            let extraStart = nameStart + filenameLength
            let nextEntryOffset = extraStart + extraLength + commentLength
            guard nextEntryOffset <= data.count else {
                throw ZipExtractorError.invalidArchive("Central directory entry fields exceed bounds.")
            }

            let nameBytes = data[nameStart..<extraStart]
            guard let name = String(bytes: nameBytes, encoding: .utf8), !name.contains("\0") else {
                throw ZipExtractorError.invalidArchive("ZIP entry has an invalid UTF-8 filename.")
            }

            if uncompressedSize == 0xFFFF_FFFF || compressedSize == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF {
                let extraSlice = data[extraStart..<(extraStart + extraLength)]
                parseZip64ExtraField(
                    extraSlice,
                    uncompressedSize: &uncompressedSize,
                    compressedSize: &compressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            let creatorOS = versionMadeBy >> 8
            let unixMode = (externalAttributes >> 16) & 0o170_000
            if creatorOS == 3 && unixMode == 0o120_000 {
                throw ZipExtractorError.unsafePath("Symlink entries are not permitted in ZIP archives: '\(name)'.")
            }
            let isDirectory = name.hasSuffix("/") || (creatorOS == 3 && unixMode == 0o040_000)

            entries.append(CentralDirectoryEntry(
                name: name,
                compressionMethod: compressionMethod,
                crc32: crc32,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset,
                isDirectory: isDirectory
            ))
            offset = nextEntryOffset
        }

        return entries
    }

    private static func parseZip64ExtraField(
        _ extra: Data,
        uncompressedSize: inout UInt64,
        compressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        let bytes = Data(extra)
        var cursor = 0
        while cursor + 4 <= bytes.count {
            let headerID = readUInt16(bytes, at: cursor)
            let fieldSize = Int(readUInt16(bytes, at: cursor + 2))
            let fieldStart = cursor + 4
            let fieldEnd = fieldStart + fieldSize
            guard fieldEnd <= bytes.count else { break }

            if headerID == 0x0001 {
                var pos = fieldStart
                if uncompressedSize == 0xFFFF_FFFF, pos + 8 <= fieldEnd {
                    uncompressedSize = readUInt64(bytes, at: pos)
                    pos += 8
                }
                if compressedSize == 0xFFFF_FFFF, pos + 8 <= fieldEnd {
                    compressedSize = readUInt64(bytes, at: pos)
                    pos += 8
                }
                if localHeaderOffset == 0xFFFF_FFFF, pos + 8 <= fieldEnd {
                    localHeaderOffset = readUInt64(bytes, at: pos)
                }
                return
            }
            cursor = fieldEnd
        }
    }

    // MARK: - Path Traversal Validation

    private static func safeDestinationURL(
        for entryName: String,
        isDirectory: Bool,
        root: URL,
        rootPath: String
    ) throws -> URL {
        guard !entryName.isEmpty else {
            throw ZipExtractorError.unsafePath("Empty ZIP entry path.")
        }
        if entryName.hasPrefix("/") || entryName.hasPrefix("\\") || entryName.contains("\\") {
            throw ZipExtractorError.unsafePath("Absolute or backslash path is not permitted: '\(entryName)'.")
        }

        let components = entryName.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component == ".." {
                throw ZipExtractorError.unsafePath("Path traversal entry is not permitted: '\(entryName)'.")
            }
        }

        let candidate = root.appendingPathComponent(entryName, isDirectory: isDirectory).standardizedFileURL
        let candidatePath = candidate.path
        if candidatePath == rootPath {
            if isDirectory {
                return candidate
            }
            throw ZipExtractorError.unsafePath("Entry resolves to extraction root: '\(entryName)'.")
        }
        guard candidatePath.hasPrefix(rootPath + "/") else {
            throw ZipExtractorError.unsafePath("Entry escapes destination directory: '\(entryName)'.")
        }
        return candidate
    }

    // MARK: - Local File Header & Extraction

    private static func resolveLocalDataOffset(
        handle: FileHandle,
        entry: CentralDirectoryEntry,
        fileSize: UInt64
    ) throws -> UInt64 {
        guard entry.localHeaderOffset + 30 <= fileSize else {
            throw ZipExtractorError.invalidArchive("Local file header for '\(entry.name)' is out of bounds.")
        }
        let header = try readExact(handle: handle, offset: entry.localHeaderOffset, count: 30)
        guard readUInt32(header, at: 0) == localFileHeaderSignature else {
            throw ZipExtractorError.invalidArchive("Invalid local file header signature for '\(entry.name)'.")
        }
        let localNameLength = UInt64(readUInt16(header, at: 26))
        let localExtraLength = UInt64(readUInt16(header, at: 28))
        return entry.localHeaderOffset + 30 + localNameLength + localExtraLength
    }

    private static func extractStored(
        from input: FileHandle,
        to output: FileHandle,
        entry: CentralDirectoryEntry
    ) throws {
        guard entry.compressedSize == entry.uncompressedSize else {
            throw ZipExtractorError.invalidArchive("Stored entry '\(entry.name)' has mismatched compressed and uncompressed sizes.")
        }
        var remaining = entry.compressedSize
        var runningCRC: uLong = zlib.crc32(0, nil, 0)

        while remaining > 0 {
            let chunkCount = Int(min(remaining, UInt64(ioChunkSize)))
            guard let chunk = try input.read(upToCount: chunkCount), !chunk.isEmpty else {
                throw ZipExtractorError.invalidArchive("Unexpected EOF while reading stored entry '\(entry.name)'.")
            }
            runningCRC = updateCRC(runningCRC, bytes: chunk)
            try output.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }

        let finalCRC = UInt32(truncatingIfNeeded: runningCRC)
        guard finalCRC == entry.crc32 else {
            throw ZipExtractorError.checksumMismatch("CRC-32 mismatch for '\(entry.name)'.")
        }
    }

    private static func extractDeflated(
        from input: FileHandle,
        to output: FileHandle,
        entry: CentralDirectoryEntry
    ) throws {
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ZipExtractorError.decompressionFailed("Failed to initialize zlib inflater (\(initStatus)).")
        }
        defer { inflateEnd(&stream) }

        var remaining = entry.compressedSize
        var totalWritten: UInt64 = 0
        var runningCRC: uLong = zlib.crc32(0, nil, 0)
        var reachedStreamEnd = false
        var outputBuffer = Data(count: ioChunkSize)

        while remaining > 0 && !reachedStreamEnd {
            let toRead = Int(min(remaining, UInt64(ioChunkSize)))
            guard let compressedChunk = try input.read(upToCount: toRead), !compressedChunk.isEmpty else {
                throw ZipExtractorError.invalidArchive("Unexpected EOF while reading deflated entry '\(entry.name)'.")
            }
            remaining -= UInt64(compressedChunk.count)

            try compressedChunk.withUnsafeBytes { inputRaw in
                guard let inputBase = inputRaw.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: inputBase)
                stream.avail_in = uInt(inputRaw.count)
                defer {
                    stream.next_in = nil
                    stream.avail_in = 0
                }

                while !reachedStreamEnd {
                    var availOutAfter: uInt = 0
                    let produced: Int = try outputBuffer.withUnsafeMutableBytes { outRaw in
                        guard let outBase = outRaw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                        stream.next_out = outBase
                        stream.avail_out = uInt(outRaw.count)

                        let status = inflate(&stream, Z_NO_FLUSH)
                        switch status {
                        case Z_OK:
                            break
                        case Z_STREAM_END:
                            reachedStreamEnd = true
                        case Z_BUF_ERROR:
                            break
                        default:
                            throw ZipExtractorError.decompressionFailed("Deflate error (\(status)) while extracting '\(entry.name)'.")
                        }
                        availOutAfter = stream.avail_out
                        return outRaw.count - Int(availOutAfter)
                    }

                    if produced > 0 {
                        totalWritten += UInt64(produced)
                        if totalWritten > entry.uncompressedSize {
                            throw ZipExtractorError.decompressionFailed("Decompressed size exceeded header for '\(entry.name)'.")
                        }
                        let slice = outputBuffer.prefix(produced)
                        runningCRC = updateCRC(runningCRC, bytes: slice)
                        try output.write(contentsOf: slice)
                    }

                    if reachedStreamEnd { break }
                    if stream.avail_in == 0 && availOutAfter > 0 { break }
                    if produced == 0 && stream.avail_in == 0 { break }
                }
            }
        }

        guard reachedStreamEnd else {
            throw ZipExtractorError.decompressionFailed("Incomplete deflate stream for '\(entry.name)'.")
        }
        guard totalWritten == entry.uncompressedSize else {
            throw ZipExtractorError.decompressionFailed("Decompressed size mismatch for '\(entry.name)'.")
        }
        let finalCRC = UInt32(truncatingIfNeeded: runningCRC)
        guard finalCRC == entry.crc32 else {
            throw ZipExtractorError.checksumMismatch("CRC-32 mismatch for '\(entry.name)'.")
        }
    }

    // MARK: - Low-Level Helpers

    private static func updateCRC(_ current: uLong, bytes: Data) -> uLong {
        guard !bytes.isEmpty else { return current }
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return current }
            return zlib.crc32(current, base, uInt(raw.count))
        }
    }

    private static func readExact(handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        guard count > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw ZipExtractorError.invalidArchive("Unexpected end of ZIP archive.")
            }
            result.append(chunk)
        }
        return result
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let low = UInt64(readUInt32(data, at: offset))
        let high = UInt64(readUInt32(data, at: offset + 4))
        return low | (high << 32)
    }
}
