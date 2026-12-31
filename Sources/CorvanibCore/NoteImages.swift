import Foundation

/// Parsed Markdown image reference (`![alt](destination)`) discovered inside a note body.
public struct NoteImageReference: Equatable, Hashable, Sendable {
    public let altText: String
    /// Unwrapped image destination (excluding optional angle brackets and title text).
    public let destination: String
    /// Full UTF-16 range of the `![alt](...)` token in the source Markdown string.
    public let utf16Range: NSRange

    public init(altText: String, destination: String, utf16Range: NSRange) {
        self.altText = altText
        self.destination = destination
        self.utf16Range = utf16Range
    }

    public var isRemoteURL: Bool {
        let lower = destination.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let colon = lower.firstIndex(of: ":") else { return false }
        let scheme = lower[..<colon]
        return !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }
}

/// A local image referenced by a note, enriched with disk existence and size metadata.
public struct NoteImageAsset: Identifiable, Equatable, Sendable {
    public let id: String
    public let reference: NoteImageReference
    /// Normalized path relative to the notes directory (e.g. `"assets/screenshot-20261229-120000-a1b2c3.png"`).
    public let relativePath: String
    public let fileURL: URL
    public let filename: String
    public let fileSizeBytes: Int64?
    public let existsOnDisk: Bool

    public init(
        reference: NoteImageReference,
        relativePath: String,
        fileURL: URL,
        fileSizeBytes: Int64?,
        existsOnDisk: Bool
    ) {
        self.id = "\(relativePath)#\(reference.utf16Range.location)"
        self.reference = reference
        self.relativePath = relativePath
        self.fileURL = fileURL
        self.filename = fileURL.lastPathComponent
        self.fileSizeBytes = fileSizeBytes
        self.existsOnDisk = existsOnDisk
    }
}

/// An image file residing inside `<notes>/assets/`.
public struct NoteDiskImageAsset: Identifiable, Equatable, Sendable {
    public var id: String { relativePath }
    public let relativePath: String
    public let fileURL: URL
    public let filename: String
    public let fileSizeBytes: Int64
    public let modifiedAt: Date?

    public init(relativePath: String, fileURL: URL, fileSizeBytes: Int64, modifiedAt: Date?) {
        self.relativePath = relativePath
        self.fileURL = fileURL
        self.filename = fileURL.lastPathComponent
        self.fileSizeBytes = fileSizeBytes
        self.modifiedAt = modifiedAt
    }
}

public enum NoteImageError: LocalizedError, Equatable {
    case unsafePath
    case emptyData

    public var errorDescription: String? {
        switch self {
        case .unsafePath:
            return String(localized: "That image path is outside your Quill notes folder.", comment: "Error when refusing to read or delete an image outside the Quill notes directory.")
        case .emptyData:
            return String(localized: "Could not read image data from the clipboard.", comment: "Error when pasted image data is empty.")
        }
    }
}

/// Utilities for parsing, storing, resolving, syncing, and removing local Markdown image assets for Quill.
public enum NoteImages {
    public static let assetsFolderName = "assets"

    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "svg",
    ]

    private static let imageRegex = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(([^)\n]+)\)"#
    )
    private static let inlineCodeRegex = try! NSRegularExpression(
        pattern: #"`[^`\n]+`"#
    )
    private static let timestampLock = NSLock()
    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    // MARK: - Parsing

    /// Extracts all Markdown image references (`![alt](destination)`) outside fenced code blocks and inline code spans.
    public static func extractReferences(in markdown: String) -> [NoteImageReference] {
        guard markdown.contains("![") else { return [] }
        let ns = markdown as NSString
        var results: [NoteImageReference] = []
        var inCodeFence = false
        var fenceChar: UInt16 = 0
        var lineStart = 0

        while lineStart < ns.length {
            let lineRangeWithNewline = ns.lineRange(for: NSRange(location: lineStart, length: 0))
            let rawLine = ns.substring(with: lineRangeWithNewline)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

            if !inCodeFence {
                if trimmed.hasPrefix("```") {
                    if !trimmed.dropFirst(3).contains("`") {
                        inCodeFence = true
                        fenceChar = 0x60
                    }
                    lineStart = NSMaxRange(lineRangeWithNewline)
                    continue
                } else if trimmed.hasPrefix("~~~") {
                    inCodeFence = true
                    fenceChar = 0x7E
                    lineStart = NSMaxRange(lineRangeWithNewline)
                    continue
                }
            } else {
                if (fenceChar == 0x60 && trimmed.hasPrefix("```"))
                    || (fenceChar == 0x7E && trimmed.hasPrefix("~~~")) {
                    inCodeFence = false
                }
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            if rawLine.contains("![") {
                var contentLength = lineRangeWithNewline.length
                if rawLine.hasSuffix("\n") { contentLength -= 1 }
                if contentLength > 0 && ns.character(at: lineStart + contentLength - 1) == 13 {
                    contentLength -= 1
                }
                let lineRange = NSRange(location: lineStart, length: max(0, contentLength))
                let codeRanges = rawLine.contains("`")
                    ? inlineCodeRegex.matches(in: markdown, range: lineRange).map(\.range)
                    : []

                let matches = imageRegex.matches(in: markdown, range: lineRange)
                for match in matches {
                    let fullRange = match.range
                    if !codeRanges.isEmpty && codeRanges.contains(where: { NSIntersectionRange($0, fullRange).length > 0 }) {
                        continue
                    }
                    let alt = ns.substring(with: match.range(at: 1))
                    let rawDest = ns.substring(with: match.range(at: 2))
                    let cleanedDest = parseDestination(rawDest)
                    guard !cleanedDest.isEmpty else { continue }
                    results.append(NoteImageReference(
                        altText: alt,
                        destination: cleanedDest,
                        utf16Range: fullRange
                    ))
                }
            }

            lineStart = NSMaxRange(lineRangeWithNewline)
        }

        return results
    }

    /// Parses the destination portion of `![alt](destination)`, unwrapping `<...>` and stripping optional `"title"`.
    public static func parseDestination(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("<"), let close = trimmed.firstIndex(of: ">") {
            let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<close]
            return inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip optional title separated by whitespace (`url "title"` or `url 'title'`).
        if let quoteStart = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let afterSpace = trimmed[quoteStart...].trimmingCharacters(in: .whitespaces)
            if afterSpace.hasPrefix("\"") || afterSpace.hasPrefix("'") {
                return String(trimmed[..<quoteStart])
            }
        }
        return trimmed
    }

    // MARK: - Path Resolution & Naming

    /// Resolves a local relative Markdown image path strictly inside `notesDirectory`.
    /// Returns `nil` for remote URLs, absolute paths, or any path escaping `notesDirectory`.
    public static func resolveLocalURL(for destination: String, notesDirectory: URL) -> (url: URL, relativePath: String)? {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject URL schemes (http:, https:, data:, file:, etc.).
        if let colon = trimmed.firstIndex(of: ":") {
            let scheme = trimmed[..<colon]
            if !scheme.isEmpty && scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }) {
                return nil
            }
        }

        let decoded = trimmed.removingPercentEncoding ?? trimmed
        if decoded.hasPrefix("/") || decoded.hasPrefix("~") {
            return nil
        }

        let normalizedInput = decoded.hasPrefix("./") ? String(decoded.dropFirst(2)) : decoded
        guard !normalizedInput.isEmpty else { return nil }

        let rootURL = notesDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let candidateURL = rootURL.appendingPathComponent(normalizedInput).standardizedFileURL.resolvingSymlinksInPath()
        let candidatePath = candidateURL.path

        guard candidatePath.hasPrefix(rootPath) else { return nil }
        let relative = String(candidatePath.dropFirst(rootPath.count))
        guard !relative.isEmpty else { return nil }
        return (candidateURL, relative)
    }

    /// Generates a readable, collision-safe, URL-safe image filename for `<notes>/assets/`.
    public static func generatedFilename(
        baseName: String? = nil,
        fileExtension: String,
        now: Date = Date(),
        id: UUID = UUID()
    ) -> String {
        let rawExt = fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
            .lowercased()
        let safeExt = supportedExtensions.contains(rawExt) ? rawExt : "png"

        let slug: String = {
            guard let baseName else { return "image" }
            let stem = (baseName as NSString).deletingPathExtension
            var out = ""
            var lastWasDash = false
            for scalar in stem.lowercased().unicodeScalars {
                if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                    out.append(Character(scalar))
                    lastWasDash = false
                } else if !lastWasDash && !out.isEmpty {
                    out.append("-")
                    lastWasDash = true
                }
                if out.count >= 28 { break }
            }
            let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return trimmed.isEmpty ? "image" : trimmed
        }()

        let stamp = timestampLock.withLock { timestampFormatter.string(from: now) }
        let shortID = String(id.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(6))
        return "\(slug)-\(stamp)-\(shortID).\(safeExt)"
    }

    /// Formats a clean Markdown image tag for a relative asset path.
    public static func markdownLink(altText: String = "", relativePath: String) -> String {
        let cleanedAlt = altText
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "![\(cleanedAlt)](\(relativePath))"
    }

    /// Formats a byte count cleanly for UI badges (`248 KB`, `1.8 MB`).
    public static func formattedByteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    // MARK: - Body Mutations

    /// Removes a specific image reference from a Markdown body, collapsing redundant blank lines when it stood alone.
    public static func removingReference(_ reference: NoteImageReference, from body: String) -> String {
        let ns = body as NSString
        guard reference.utf16Range.location != NSNotFound,
              NSMaxRange(reference.utf16Range) <= ns.length else {
            return body
        }

        let lineRange = ns.lineRange(for: reference.utf16Range)
        let lineRaw = ns.substring(with: lineRange)
        let beforeOnLine = ns.substring(with: NSRange(location: lineRange.location, length: reference.utf16Range.location - lineRange.location))
        let afterStart = NSMaxRange(reference.utf16Range)
        let afterOnLine = ns.substring(with: NSRange(location: afterStart, length: NSMaxRange(lineRange) - afterStart))

        let onlyImageOnLine = beforeOnLine.trimmingCharacters(in: .whitespaces).isEmpty
            && afterOnLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if onlyImageOnLine {
            let mutable = NSMutableString(string: body)
            mutable.deleteCharacters(in: lineRange)
            // Collapse an extra blank line left right at the deletion point.
            if lineRange.location > 0 && lineRange.location < mutable.length {
                let prevIsNewline = mutable.character(at: lineRange.location - 1) == 10
                let currIsNewline = mutable.character(at: lineRange.location) == 10
                if prevIsNewline && currIsNewline {
                    let prevPrevIsNewline = lineRange.location >= 2 && mutable.character(at: lineRange.location - 2) == 10
                    if prevPrevIsNewline {
                        mutable.deleteCharacters(in: NSRange(location: lineRange.location, length: 1))
                    }
                }
            }
            if !lineRaw.hasSuffix("\n") && (mutable as String).hasSuffix("\n") {
                mutable.deleteCharacters(in: NSRange(location: mutable.length - 1, length: 1))
            }
            return mutable as String
        }

        // Inline image alongside text on the same line: remove the token and avoid double spaces.
        var removeRange = reference.utf16Range
        if beforeOnLine.hasSuffix(" ") && afterOnLine.hasPrefix(" ") {
            removeRange.length += 1
        }
        let mutable = NSMutableString(string: body)
        mutable.deleteCharacters(in: removeRange)
        return mutable as String
    }

    /// Removes all Markdown image references pointing to any of `targetRelativePaths` (case-insensitive normalized).
    public static func removingReferences(matchingRelativePaths paths: Set<String>, notesDirectory: URL, from body: String) -> String {
        let normalizedTargets = Set(paths.map { $0.lowercased() })
        let matches = extractReferences(in: body)
            .filter { ref in
                guard let resolved = resolveLocalURL(for: ref.destination, notesDirectory: notesDirectory) else { return false }
                return normalizedTargets.contains(resolved.relativePath.lowercased())
            }
            .sorted { $0.utf16Range.location > $1.utf16Range.location }

        var updated = body
        for ref in matches {
            updated = removingReference(ref, from: updated)
        }
        return updated
    }

    // MARK: - Sync Migration Helper

    /// Non-destructively copies image assets from `<sourceNotesDir>/assets/` into `<destinationNotesDir>/assets/`.
    public static func copyAssetsNonDestructively(
        from sourceNotesDir: URL,
        to destinationNotesDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let sourceAssets = sourceNotesDir.appendingPathComponent(assetsFolderName, isDirectory: true)
        guard fileManager.fileExists(atPath: sourceAssets.path) else { return }

        let destAssets = destinationNotesDir.appendingPathComponent(assetsFolderName, isDirectory: true)
        let resolvedSource = sourceAssets.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedDest = destAssets.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedSource != resolvedDest else { return }

        if !fileManager.fileExists(atPath: destAssets.path) {
            try fileManager.createDirectory(at: destAssets, withIntermediateDirectories: true)
        }

        let items = try fileManager.contentsOfDirectory(
            at: sourceAssets,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        for item in items {
            let ext = item.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let target = destAssets.appendingPathComponent(item.lastPathComponent)
            guard !fileManager.fileExists(atPath: target.path) else { continue }
            try fileManager.copyItem(at: item, to: target)
        }
    }
}

// MARK: - NoteStore Image Asset Operations

public extension NoteStore {
    var assetsDirectory: URL {
        directory.appendingPathComponent(NoteImages.assetsFolderName, isDirectory: true)
    }

    /// Saves image bytes atomically under `<notes>/assets/` and returns the relative Markdown path (e.g. `"assets/image-....png"`).
    @discardableResult
    func saveImageAsset(
        data: Data,
        fileExtension: String,
        baseName: String? = nil,
        now: Date = Date(),
        id: UUID = UUID()
    ) throws -> String {
        guard !data.isEmpty else { throw NoteImageError.emptyData }
        try ensureDirectoryExists()
        let fm = FileManager.default
        let assetsDir = assetsDirectory
        if !fm.fileExists(atPath: assetsDir.path) {
            try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        }

        var filename = NoteImages.generatedFilename(baseName: baseName, fileExtension: fileExtension, now: now, id: id)
        var targetURL = assetsDir.appendingPathComponent(filename)
        var counter = 2
        while fm.fileExists(atPath: targetURL.path) {
            let stem = (filename as NSString).deletingPathExtension
            let ext = (filename as NSString).pathExtension
            filename = "\(stem)-\(counter).\(ext)"
            targetURL = assetsDir.appendingPathComponent(filename)
            counter += 1
        }

        try data.write(to: targetURL, options: .atomic)
        DiagnosticLog.log(.app, "saved quill image asset bytes=\(data.count) ext=\(targetURL.pathExtension.lowercased())")
        return "\(NoteImages.assetsFolderName)/\(filename)"
    }

    /// Resolves all local image references in `body` against the current notes directory.
    func localImageAssets(in body: String) -> [NoteImageAsset] {
        let fm = FileManager.default
        let dir = directory
        return NoteImages.extractReferences(in: body).compactMap { ref in
            guard let resolved = NoteImages.resolveLocalURL(for: ref.destination, notesDirectory: dir) else {
                return nil
            }
            var size: Int64?
            var exists = false
            var st = Darwin.stat()
            if stat(resolved.url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                exists = true
                size = Int64(st.st_size)
            } else {
                exists = fm.fileExists(atPath: resolved.url.path)
            }
            return NoteImageAsset(
                reference: ref,
                relativePath: resolved.relativePath,
                fileURL: resolved.url,
                fileSizeBytes: size,
                existsOnDisk: exists
            )
        }
    }

    /// Returns unique normalized relative asset paths referenced by `body`.
    func referencedAssetPaths(in body: String) -> Set<String> {
        let dir = directory
        var paths = Set<String>()
        for ref in NoteImages.extractReferences(in: body) {
            if let resolved = NoteImages.resolveLocalURL(for: ref.destination, notesDirectory: dir) {
                paths.insert(resolved.relativePath.lowercased())
            }
        }
        return paths
    }

    /// Lists image files inside `<notes>/assets/` that are not referenced by any of the provided note bodies.
    func unusedImageAssets(referencedByBodies bodies: [String]) -> [NoteDiskImageAsset] {
        let fm = FileManager.default
        let assetsDir = assetsDirectory
        guard fm.fileExists(atPath: assetsDir.path) else { return [] }

        let dir = directory
        var referenced = Set<String>()
        for body in bodies {
            for ref in NoteImages.extractReferences(in: body) {
                if let resolved = NoteImages.resolveLocalURL(for: ref.destination, notesDirectory: dir) {
                    referenced.insert(resolved.relativePath.lowercased())
                }
            }
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let items = (try? fm.contentsOfDirectory(
            at: assetsDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        var unused: [NoteDiskImageAsset] = []
        for url in items {
            guard NoteImages.supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let vals = try? url.resourceValues(forKeys: Set(keys))
            guard vals?.isRegularFile == true else { continue }
            let rel = "\(NoteImages.assetsFolderName)/\(url.lastPathComponent)"
            guard !referenced.contains(rel.lowercased()) else { continue }
            unused.append(NoteDiskImageAsset(
                relativePath: rel,
                fileURL: url,
                fileSizeBytes: Int64(vals?.fileSize ?? 0),
                modifiedAt: vals?.contentModificationDate
            ))
        }

        unused.sort { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        return unused
    }

    /// Moves a local image inside the notes directory to Trash (or removes it permanently if `moveToTrash` is `false`).
    /// Refuses paths outside the notes directory.
    @discardableResult
    func deleteImageAsset(at fileURL: URL, moveToTrash: Bool = true) throws -> Bool {
        let fm = FileManager.default
        let rootURL = directory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let targetURL = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard targetURL.path.hasPrefix(rootPath) else {
            throw NoteImageError.unsafePath
        }
        guard fm.fileExists(atPath: targetURL.path) else { return false }

        if moveToTrash {
            #if os(iOS)
            let trashDir = directory.appendingPathComponent(".Trash", isDirectory: true)
            if !fm.fileExists(atPath: trashDir.path) {
                try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
            }
            let stem = targetURL.deletingPathExtension().lastPathComponent
            let ext = targetURL.pathExtension
            var candidate = trashDir.appendingPathComponent(targetURL.lastPathComponent)
            if fm.fileExists(atPath: candidate.path) {
                let uniqueName = ext.isEmpty
                    ? "\(stem)-\(UUID().uuidString)"
                    : "\(stem)-\(UUID().uuidString).\(ext)"
                candidate = trashDir.appendingPathComponent(uniqueName)
            }
            do {
                try fm.moveItem(at: targetURL, to: candidate)
            } catch {
                try fm.removeItem(at: targetURL)
            }
            #else
            var trashedURL: NSURL?
            try fm.trashItem(at: targetURL, resultingItemURL: &trashedURL)
            #endif
        } else {
            try fm.removeItem(at: targetURL)
        }

        // Clean up an empty `assets/` directory if no files remain (skip hidden files like .DS_Store check).
        let assetsDir = assetsDirectory
        if let remaining = try? fm.contentsOfDirectory(atPath: assetsDir.path),
           remaining.isEmpty {
            try? fm.removeItem(at: assetsDir)
        }

        DiagnosticLog.log(.app, "removed quill image asset trash=\(moveToTrash)")
        return true
    }

    /// Removes `relativePath` from disk only if none of `remainingBodies` reference it.
    @discardableResult
    func deleteImageAssetIfUnreferenced(
        relativePath: String,
        remainingBodies: [String],
        moveToTrash: Bool = true
    ) throws -> Bool {
        guard let resolved = NoteImages.resolveLocalURL(for: relativePath, notesDirectory: directory) else {
            return false
        }
        let targetKey = resolved.relativePath.lowercased()
        let isStillReferenced = remainingBodies.contains { body in
            referencedAssetPaths(in: body).contains(targetKey)
        }
        guard !isStillReferenced else { return false }
        return try deleteImageAsset(at: resolved.url, moveToTrash: moveToTrash)
    }
}
