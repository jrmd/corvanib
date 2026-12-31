import AppKit
import CorvanibCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom Text Attributes for Background Decorations

private extension NSAttributedString.Key {
    static let quillCodeBlock = NSAttributedString.Key("com.corvanib.quill.codeBlock")
    static let quillBlockquote = NSAttributedString.Key("com.corvanib.quill.blockquote")
    static let quillHorizontalRule = NSAttributedString.Key("com.corvanib.quill.horizontalRule")
    static let quillCheckboxRange = NSAttributedString.Key("com.corvanib.quill.checkboxRange")
    static let quillWikilinkTarget = NSAttributedString.Key("com.corvanib.quill.wikilinkTarget")
    static let quillWikilinkRange = NSAttributedString.Key("com.corvanib.quill.wikilinkRange")
    static let quillWikilinkResolved = NSAttributedString.Key("com.corvanib.quill.wikilinkResolved")
    static let quillImagePreview = NSAttributedString.Key("com.corvanib.quill.imagePreview")
}

struct QuillPasteboardImage {
    let data: Data
    let fileExtension: String
    let altText: String
    let baseName: String?
}

final class QuillStyledImageInfo: NSObject {
    let id: String
    let reference: NoteImageReference
    let relativePath: String
    let fileURL: URL
    let existsOnDisk: Bool
    let previewSize: NSSize
    let lineRange: NSRange
    let fileSizeBytes: Int64?

    init(
        id: String,
        reference: NoteImageReference,
        relativePath: String,
        fileURL: URL,
        existsOnDisk: Bool,
        previewSize: NSSize,
        lineRange: NSRange,
        fileSizeBytes: Int64?
    ) {
        self.id = id
        self.reference = reference
        self.relativePath = relativePath
        self.fileURL = fileURL
        self.existsOnDisk = existsOnDisk
        self.previewSize = previewSize
        self.lineRange = lineRange
        self.fileSizeBytes = fileSizeBytes
    }
}

// MARK: - Image Cache & Fast Metadata Reader

@MainActor
private enum QuillImageCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 48
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    private static var sizeCache: [String: NSSize] = [:]

    private static func cacheKey(for url: URL) -> (key: String, exists: Bool, sizeBytes: Int64?) {
        var st = Darwin.stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return (url.path, false, nil)
        }
        let size = Int64(st.st_size)
        let key = "\(url.path)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(size)"
        return (key, true, size)
    }

    static func metadata(for url: URL) -> (exists: Bool, sizeBytes: Int64?, naturalSize: NSSize?) {
        let info = cacheKey(for: url)
        guard info.exists else { return (false, nil, nil) }
        if let cached = sizeCache[info.key] {
            return (true, info.sizeBytes, cached)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else {
            return (true, info.sizeBytes, nil)
        }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapped = orientation >= 5 && orientation <= 8
        let natural = swapped ? NSSize(width: h, height: w) : NSSize(width: w, height: h)
        if sizeCache.count > 256 { sizeCache.removeAll(keepingCapacity: true) }
        sizeCache[info.key] = natural
        return (true, info.sizeBytes, natural)
    }

    static func image(for url: URL) -> NSImage? {
        let info = cacheKey(for: url)
        guard info.exists else { return nil }
        let nsKey = info.key as NSString
        if let cached = cache.object(forKey: nsKey) {
            return cached
        }
        guard let loaded = NSImage(contentsOf: url) else { return nil }
        let cost = Int(info.sizeBytes ?? 0)
        cache.setObject(loaded, forKey: nsKey, cost: max(1, cost))
        return loaded
    }

    static func previewSize(naturalSize: NSSize?, maxWidth: CGFloat, exists: Bool) -> NSSize {
        let clampedMaxWidth = max(180, min(maxWidth, 560))
        guard exists else {
            return NSSize(width: min(clampedMaxWidth, 380), height: 52)
        }
        guard let naturalSize, naturalSize.width > 0, naturalSize.height > 0 else {
            return NSSize(width: min(clampedMaxWidth, 360), height: 180)
        }
        // Treat pixel dimensions roughly like Retina 2x points so screenshots don't blow up gigantic.
        let baseWidth = naturalSize.width / 2.0
        let baseHeight = naturalSize.height / 2.0
        let maxHeight: CGFloat = 360
        let scale = min(1.0, min(clampedMaxWidth / max(baseWidth, 1), maxHeight / max(baseHeight, 1)))
        let w = max(96, floor(baseWidth * scale))
        let h = max(56, floor(baseHeight * scale))
        return NSSize(width: w, height: h)
    }
}

enum QuillWikilinkAutocompleteKeyAction {
    case moveUp
    case moveDown
    case commit
    case dismiss
}

// MARK: - Adaptive Editor Palette

private enum QuillEditorPalette {
    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static let bodyText = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 1),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    static let secondaryText = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.62),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.62)
    )
    static let completedTaskText = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.48),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.48)
    )
    static let syntaxMuted = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.30),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.30)
    )
    static let placeholder = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.30),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.32)
    )
    static let accent = adaptive(
        light: NSColor(calibratedRed: 0.110, green: 0.106, blue: 0.129, alpha: 1),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    static let listMarker = adaptive(
        light: NSColor(calibratedRed: 0.110, green: 0.106, blue: 0.129, alpha: 0.68),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.68)
    )
    static let volatileText = NSColor.secondaryLabelColor
    static let inlineCodeBackground = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.065),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.095)
    )
    static let codeBlockFill = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.045),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.065)
    )
    static let codeBlockStroke = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.085),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.10)
    )
    static let quoteBar = NSColor.labelColor.withAlphaComponent(0.28)
    static let dividerRule = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.15),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.18)
    )
    static let selectionTint = adaptive(
        light: NSColor(calibratedRed: 0.110, green: 0.106, blue: 0.129, alpha: 0.16),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.22)
    )
    static let wikilinkResolvedText = adaptive(
        light: NSColor(calibratedRed: 0.055, green: 0.055, blue: 0.070, alpha: 1),
        dark: NSColor(calibratedRed: 0.985, green: 0.973, blue: 0.955, alpha: 1)
    )
    static let wikilinkResolvedFill = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.06),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.095)
    )
    static let wikilinkResolvedStroke = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.14),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.18)
    )
    static let wikilinkResolvedUnderline = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.52),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.56)
    )
    static let wikilinkUnresolvedText = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.58),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.58)
    )
    static let wikilinkUnresolvedFill = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.035),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.05)
    )
    static let wikilinkUnresolvedStroke = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.09),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.11)
    )
    static let wikilinkUnresolvedUnderline = adaptive(
        light: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.102, alpha: 0.30),
        dark: NSColor(calibratedRed: 0.949, green: 0.933, blue: 0.914, alpha: 0.32)
    )
    static let imageCardFill = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.03),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.045)
    )
    static let imageCardStroke = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.11),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.14)
    )
    static let imageActionPill = adaptive(
        light: NSColor(calibratedWhite: 0.98, alpha: 0.92),
        dark: NSColor(calibratedWhite: 0.13, alpha: 0.88)
    )
    static let imageActionStroke = adaptive(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.12),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.16)
    )
    static let imageDestructiveTint = adaptive(
        light: NSColor(calibratedRed: 0.78, green: 0.18, blue: 0.18, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.98, green: 0.42, blue: 0.40, alpha: 1.0)
    )
}

// MARK: - Inline Rich WYSIWYG Markdown Styler

@MainActor
private enum QuillMarkdownStyler {
    static let bodyFontSize: CGFloat = 14.5

    static let baseBodyFont: NSFont = .systemFont(ofSize: bodyFontSize, weight: .regular)

    static let baseParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.38
        style.paragraphSpacing = 5
        return style
    }()

    static let baseTypingAttributes: [NSAttributedString.Key: Any] = [
        .font: baseBodyFont,
        .foregroundColor: QuillEditorPalette.bodyText,
        .paragraphStyle: baseParagraphStyle,
        .kern: 0.0,
    ]

    // Cached regexes
    private static let headingRegex = try! NSRegularExpression(pattern: "^(#{1,6})(\\s+)(.*)$")
    private static let fenceRegex = try! NSRegularExpression(pattern: "^\\s*(```|~~~)")
    private static let ruleRegex = try! NSRegularExpression(pattern: "^\\s*(?:---+\\s*|___+\\s*|\\*\\*\\*+\\s*)$")
    private static let blockquoteRegex = try! NSRegularExpression(pattern: "^(\\s*>\\s?)(.*)$")
    private static let checklistRegex = try! NSRegularExpression(pattern: "^(\\s*[-*+]\\s+)(\\[([ xX])\\])(\\s*)(.*)$")
    private static let bulletListRegex = try! NSRegularExpression(pattern: "^(\\s*[-*+]\\s+)(.*)$")
    private static let numberedListRegex = try! NSRegularExpression(pattern: "^(\\s*\\d+\\.\\s+)(.*)$")

    private static let inlineCodeRegex = try! NSRegularExpression(pattern: "(`)([^`\\n]+)(`)")
    private static let boldItalicRegex = try! NSRegularExpression(pattern: "(\\*\\*\\*)(.+?)(\\*\\*\\*)")
    private static let boldAsteriskRegex = try! NSRegularExpression(pattern: "(\\*\\*)(?!\\s)(.+?)(?<!\\s)(\\*\\*)")
    private static let boldUnderscoreRegex = try! NSRegularExpression(pattern: "(?<![\\w])(__)(?!\\s)(.+?)(?<!\\s)(__)(?![\\w])")
    private static let italicAsteriskRegex = try! NSRegularExpression(pattern: "(?<!\\*)(\\*)(?!\\s|\\*)([^\\*\\n]+?)(?<!\\s)(\\*)(?!\\*)")
    private static let italicUnderscoreRegex = try! NSRegularExpression(pattern: "(?<![\\w])(_)(?!\\s|_)([^_\\n]+?)(?<!\\s)(_)(?![\\w])")
    private static let strikethroughRegex = try! NSRegularExpression(pattern: "(~~)(?!\\s)(.+?)(?<!\\s)(~~)")
    private static let linkRegex = try! NSRegularExpression(pattern: "(?<!!)(\\[)([^\\]\\n]+)(\\]\\([^\\)\\n]+\\))")
    private static let standaloneImageRegex = try! NSRegularExpression(pattern: "^\\s*!\\[([^\\]]*)\\]\\(([^)\\n]+)\\)\\s*$")

    static func style(
        textStorage: NSTextStorage,
        volatileRange: NSRange? = nil,
        availableContentWidth: CGFloat = 680,
        notesDirectory: URL? = nil,
        resolveWikilink: (String) -> Bool = { _ in false }
    ) {
        let fullText = textStorage.string as NSString
        let fullRange = NSRange(location: 0, length: fullText.length)
        guard fullRange.length > 0 else { return }

        textStorage.beginEditing()
        defer { textStorage.endEditing() }

        // Reset entire document to clean editorial base attributes.
        textStorage.setAttributes(baseTypingAttributes, range: fullRange)

        var inCodeBlock = false
        var lineStart = 0

        while lineStart < fullText.length {
            let lineRangeWithNewline = fullText.lineRange(for: NSRange(location: lineStart, length: 0))
            let lineTextWithNewline = fullText.substring(with: lineRangeWithNewline)
            var contentLength = lineRangeWithNewline.length
            if lineTextWithNewline.hasSuffix("\n") {
                contentLength -= 1
            }
            if contentLength > 0 && fullText.character(at: lineStart + contentLength - 1) == 13 {
                contentLength -= 1
            }
            let lineRange = NSRange(location: lineStart, length: max(0, contentLength))
            let lineString = fullText.substring(with: lineRange)
            let localFull = NSRange(location: 0, length: (lineString as NSString).length)

            if fenceRegex.firstMatch(in: lineString, range: localFull) != nil {
                inCodeBlock.toggle()
                let codePara = NSMutableParagraphStyle()
                codePara.lineHeightMultiple = 1.32
                codePara.paragraphSpacing = 2
                codePara.firstLineHeadIndent = 14
                codePara.headIndent = 14
                textStorage.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: QuillEditorPalette.syntaxMuted,
                    .paragraphStyle: codePara,
                    .quillCodeBlock: true,
                ], range: lineRangeWithNewline)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            if inCodeBlock {
                let codePara = NSMutableParagraphStyle()
                codePara.lineHeightMultiple = 1.32
                codePara.paragraphSpacing = 1.5
                codePara.firstLineHeadIndent = 14
                codePara.headIndent = 14
                textStorage.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: QuillEditorPalette.bodyText,
                    .paragraphStyle: codePara,
                    .quillCodeBlock: true,
                ], range: lineRangeWithNewline)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            if lineRange.length == 0 {
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Horizontal rule
            if ruleRegex.firstMatch(in: lineString, range: localFull) != nil {
                let rulePara = NSMutableParagraphStyle()
                rulePara.lineHeightMultiple = 1.25
                rulePara.paragraphSpacingBefore = 6
                rulePara.paragraphSpacing = 6
                textStorage.addAttributes([
                    .foregroundColor: QuillEditorPalette.syntaxMuted.withAlphaComponent(0.22),
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    .paragraphStyle: rulePara,
                    .quillHorizontalRule: true,
                ], range: lineRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Standalone local Markdown image (`![alt](assets/...)`)
            if let notesDirectory,
               lineString.contains("!["),
               let imgMatch = standaloneImageRegex.firstMatch(in: lineString, range: localFull) {
                let rawDest = (lineString as NSString).substring(with: imgMatch.range(at: 2))
                let dest = NoteImages.parseDestination(rawDest)
                if let resolved = NoteImages.resolveLocalURL(for: dest, notesDirectory: notesDirectory) {
                    let alt = (lineString as NSString).substring(with: imgMatch.range(at: 1))
                    let meta = QuillImageCache.metadata(for: resolved.url)
                    let maxCardWidth = max(180, availableContentWidth - 16)
                    let previewSize = QuillImageCache.previewSize(
                        naturalSize: meta.naturalSize,
                        maxWidth: maxCardWidth,
                        exists: meta.exists
                    )
                    let imgPara = NSMutableParagraphStyle()
                    imgPara.lineHeightMultiple = 1.15
                    imgPara.paragraphSpacingBefore = 6
                    imgPara.paragraphSpacing = previewSize.height + 16

                    let refRange = NSRange(location: lineStart + imgMatch.range.location, length: imgMatch.range.length)
                    let ref = NoteImageReference(altText: alt, destination: dest, utf16Range: refRange)
                    let info = QuillStyledImageInfo(
                        id: "\(resolved.relativePath)#\(lineRange.location)",
                        reference: ref,
                        relativePath: resolved.relativePath,
                        fileURL: resolved.url,
                        existsOnDisk: meta.exists,
                        previewSize: previewSize,
                        lineRange: lineRange,
                        fileSizeBytes: meta.sizeBytes
                    )

                    textStorage.addAttributes([
                        .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                        .foregroundColor: QuillEditorPalette.syntaxMuted,
                        .paragraphStyle: imgPara,
                        .quillImagePreview: info,
                    ], range: lineRange)
                    lineStart = NSMaxRange(lineRangeWithNewline)
                    continue
                }
            }

            // Headings (# .. ######)
            if let match = headingRegex.firstMatch(in: lineString, range: localFull) {
                let hashesRange = match.range(at: 1)
                let spaceRange = match.range(at: 2)
                let textRange = match.range(at: 3)
                let level = hashesRange.length

                let (size, weight, tracking, beforeSpacing, afterSpacing): (CGFloat, NSFont.Weight, CGFloat, CGFloat, CGFloat) = switch level {
                case 1: (22, .bold, -0.45, 10, 6)
                case 2: (18, .semibold, -0.30, 8, 4)
                case 3: (15.5, .semibold, -0.15, 6, 3)
                default: (14.5, .semibold, -0.05, 4, 2)
                }

                let headingFont = NSFont.systemFont(ofSize: size, weight: weight)
                let markerFont = NSFont.systemFont(ofSize: max(12.5, size * 0.72), weight: .medium)
                let headingPara = NSMutableParagraphStyle()
                headingPara.lineHeightMultiple = 1.25
                headingPara.paragraphSpacingBefore = lineStart == 0 ? 2 : beforeSpacing
                headingPara.paragraphSpacing = afterSpacing

                let markerGlobal = NSRange(location: lineStart + hashesRange.location, length: hashesRange.length + spaceRange.length)
                let contentGlobal = NSRange(location: lineStart + textRange.location, length: textRange.length)

                textStorage.addAttributes([
                    .paragraphStyle: headingPara,
                    .font: headingFont,
                    .kern: tracking,
                    .foregroundColor: QuillEditorPalette.bodyText,
                ], range: lineRange)

                textStorage.addAttributes([
                    .font: markerFont,
                    .foregroundColor: QuillEditorPalette.syntaxMuted,
                    .kern: 0.0,
                ], range: markerGlobal)

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: headingFont, subrange: textRange)
                _ = contentGlobal
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Blockquote
            if let match = blockquoteRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let quotePara = NSMutableParagraphStyle()
                quotePara.lineHeightMultiple = 1.38
                quotePara.paragraphSpacing = 4
                quotePara.firstLineHeadIndent = 16
                quotePara.headIndent = 16

                let italicFont = fontWithTraits(.italicFontMask, from: baseBodyFont)
                textStorage.addAttributes([
                    .paragraphStyle: quotePara,
                    .font: italicFont,
                    .foregroundColor: QuillEditorPalette.secondaryText,
                    .quillBlockquote: true,
                ], range: lineRangeWithNewline)

                textStorage.addAttributes([
                    .foregroundColor: QuillEditorPalette.syntaxMuted,
                ], range: NSRange(location: lineStart + markerRange.location, length: markerRange.length))

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: italicFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Task checklist (- [ ] / - [x])
            if let match = checklistRegex.firstMatch(in: lineString, range: localFull) {
                let bulletRange = match.range(at: 1)
                let boxRange = match.range(at: 2)
                let stateRange = match.range(at: 3)
                let trailingSpaceRange = match.range(at: 4)
                let contentRange = match.range(at: 5)

                let stateChar = (lineString as NSString).substring(with: stateRange).lowercased()
                let isChecked = stateChar == "x"

                let leadingSpaces = leadingSpaceCount(in: lineString)
                let indentPx = CGFloat(min(leadingSpaces / 2, 4)) * 16
                let listPara = NSMutableParagraphStyle()
                listPara.lineHeightMultiple = 1.38
                listPara.paragraphSpacing = 3.5
                listPara.firstLineHeadIndent = 4 + indentPx
                listPara.headIndent = 26 + indentPx

                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)

                let prefixGlobal = NSRange(
                    location: lineStart + bulletRange.location,
                    length: bulletRange.length + boxRange.length + trailingSpaceRange.length
                )
                let boxGlobal = NSRange(location: lineStart + boxRange.location, length: boxRange.length)
                let bulletGlobal = NSRange(location: lineStart + bulletRange.location, length: bulletRange.length)

                textStorage.addAttributes([
                    .foregroundColor: QuillEditorPalette.syntaxMuted,
                    .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                ], range: bulletGlobal)

                textStorage.addAttributes([
                    .foregroundColor: isChecked ? QuillEditorPalette.accent : QuillEditorPalette.secondaryText,
                    .font: NSFont.monospacedSystemFont(ofSize: 13, weight: isChecked ? .bold : .medium),
                ], range: boxGlobal)

                textStorage.addAttribute(.quillCheckboxRange, value: NSValue(range: boxGlobal), range: prefixGlobal)

                if contentRange.length > 0 {
                    let contentGlobal = NSRange(location: lineStart + contentRange.location, length: contentRange.length)
                    if isChecked {
                        textStorage.addAttributes([
                            .foregroundColor: QuillEditorPalette.completedTaskText,
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .strikethroughColor: QuillEditorPalette.completedTaskText,
                        ], range: contentGlobal)
                    }
                    styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                }

                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Bullet list
            if let match = bulletListRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let leadingSpaces = leadingSpaceCount(in: lineString)
                let indentPx = CGFloat(min(leadingSpaces / 2, 4)) * 16

                let listPara = NSMutableParagraphStyle()
                listPara.lineHeightMultiple = 1.38
                listPara.paragraphSpacing = 3.5
                listPara.firstLineHeadIndent = 6 + indentPx
                listPara.headIndent = 22 + indentPx

                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)
                textStorage.addAttributes([
                    .foregroundColor: QuillEditorPalette.listMarker,
                    .font: NSFont.systemFont(ofSize: bodyFontSize, weight: .bold),
                ], range: NSRange(location: lineStart + markerRange.location, length: markerRange.length))

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Numbered list
            if let match = numberedListRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let leadingSpaces = leadingSpaceCount(in: lineString)
                let indentPx = CGFloat(min(leadingSpaces / 2, 4)) * 16

                let listPara = NSMutableParagraphStyle()
                listPara.lineHeightMultiple = 1.38
                listPara.paragraphSpacing = 3.5
                listPara.firstLineHeadIndent = 6 + indentPx
                listPara.headIndent = 26 + indentPx

                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)
                textStorage.addAttributes([
                    .foregroundColor: QuillEditorPalette.listMarker,
                    .font: NSFont.monospacedDigitSystemFont(ofSize: bodyFontSize - 0.5, weight: .semibold),
                ], range: NSRange(location: lineStart + markerRange.location, length: markerRange.length))

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Normal paragraph
            styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: localFull)
            lineStart = NSMaxRange(lineRangeWithNewline)
        }

        // Style note-to-note wikilinks ([[Note Title]] and [[Note Title|Alias]]) outside code blocks & inline code.
        styleWikilinks(in: textStorage, fullText: fullText, resolveWikilink: resolveWikilink)

        // Apply muted italic highlight to any active live-dictation volatile preview tail.
        if let volatileRange,
           volatileRange.location != NSNotFound,
           volatileRange.length > 0,
           NSMaxRange(volatileRange) <= fullText.length {
            let volatileFont = fontWithTraits(.italicFontMask, from: baseBodyFont)
            textStorage.addAttributes([
                .font: volatileFont,
                .foregroundColor: QuillEditorPalette.volatileText,
            ], range: volatileRange)
        }
    }

    private static func styleInlineSpans(
        in textStorage: NSTextStorage,
        text: String,
        lineOffset: Int,
        baseFont: NSFont,
        subrange: NSRange
    ) {
        guard subrange.length > 0 else { return }

        // Fast-path: scan UTF-8 bytes once to skip regexes & font conversions when a line has no inline syntax markers.
        var hasBacktick = false
        var hasAsterisk = false
        var hasUnderscore = false
        var hasTilde = false
        var hasBracket = false
        for b in text.utf8 {
            switch b {
            case 0x60: hasBacktick = true   // `
            case 0x2A: hasAsterisk = true   // *
            case 0x5F: hasUnderscore = true // _
            case 0x7E: hasTilde = true      // ~
            case 0x5B: hasBracket = true    // [
            default: break
            }
        }
        guard hasBacktick || hasAsterisk || hasUnderscore || hasTilde || hasBracket else { return }

        // 1. Inline code spans (protect from bold/italic matching inside code)
        var protectedRanges: [NSRange] = []
        if hasBacktick {
            let codeMatches = inlineCodeRegex.matches(in: text, range: subrange)
            if !codeMatches.isEmpty {
                let codeFont = cachedMonoFont(size: max(12, baseFont.pointSize - 1.5))
                for match in codeMatches {
                    let openTick = match.range(at: 1)
                    let codeContent = match.range(at: 2)
                    let closeTick = match.range(at: 3)
                    protectedRanges.append(match.range)

                    let fullGlobal = NSRange(location: lineOffset + match.range.location, length: match.range.length)
                    let openGlobal = NSRange(location: lineOffset + openTick.location, length: openTick.length)
                    let closeGlobal = NSRange(location: lineOffset + closeTick.location, length: closeTick.length)
                    let codeGlobal = NSRange(location: lineOffset + codeContent.location, length: codeContent.length)

                    textStorage.addAttributes([
                        .font: codeFont,
                        .backgroundColor: QuillEditorPalette.inlineCodeBackground,
                    ], range: fullGlobal)
                    textStorage.addAttributes([.foregroundColor: QuillEditorPalette.bodyText], range: codeGlobal)
                    textStorage.addAttributes([.foregroundColor: QuillEditorPalette.syntaxMuted], range: openGlobal)
                    textStorage.addAttributes([.foregroundColor: QuillEditorPalette.syntaxMuted], range: closeGlobal)
                }
            }
        }

        func isProtected(_ range: NSRange) -> Bool {
            !protectedRanges.isEmpty && protectedRanges.contains { NSIntersectionRange($0, range).length > 0 }
        }

        // 2. Bold + Italic (***text***)
        if hasAsterisk {
            let matches = boldItalicRegex.matches(in: text, range: subrange)
            if !matches.isEmpty {
                let boldItalicFont = fontWithTraits([.boldFontMask, .italicFontMask], from: baseFont)
                for match in matches where !isProtected(match.range) {
                    applyDelimitedSpan(match: match, in: textStorage, lineOffset: lineOffset, contentAttributes: [.font: boldItalicFont])
                    protectedRanges.append(match.range)
                }
            }
        }

        // 3. Bold (**text** / __text__)
        if hasAsterisk || hasUnderscore {
            var cachedBold: NSFont?
            if hasAsterisk {
                for match in boldAsteriskRegex.matches(in: text, range: subrange) where !isProtected(match.range) {
                    let font = cachedBold ?? { let f = fontWithTraits(.boldFontMask, from: baseFont); cachedBold = f; return f }()
                    applyDelimitedSpan(match: match, in: textStorage, lineOffset: lineOffset, contentAttributes: [.font: font])
                }
            }
            if hasUnderscore {
                for match in boldUnderscoreRegex.matches(in: text, range: subrange) where !isProtected(match.range) {
                    let font = cachedBold ?? { let f = fontWithTraits(.boldFontMask, from: baseFont); cachedBold = f; return f }()
                    applyDelimitedSpan(match: match, in: textStorage, lineOffset: lineOffset, contentAttributes: [.font: font])
                }
            }
        }

        // 4. Italic (*text* / _text_)
        if hasAsterisk || hasUnderscore {
            var cachedItalic: NSFont?
            if hasAsterisk {
                for match in italicAsteriskRegex.matches(in: text, range: subrange) where !isProtected(match.range) {
                    let font = cachedItalic ?? { let f = fontWithTraits(.italicFontMask, from: baseFont); cachedItalic = f; return f }()
                    applyDelimitedSpan(match: match, in: textStorage, lineOffset: lineOffset, contentAttributes: [.font: font])
                }
            }
            if hasUnderscore {
                for match in italicUnderscoreRegex.matches(in: text, range: subrange) where !isProtected(match.range) {
                    let font = cachedItalic ?? { let f = fontWithTraits(.italicFontMask, from: baseFont); cachedItalic = f; return f }()
                    applyDelimitedSpan(match: match, in: textStorage, lineOffset: lineOffset, contentAttributes: [.font: font])
                }
            }
        }

        // 5. Strikethrough (~~text~~)
        if hasTilde {
            for match in strikethroughRegex.matches(in: text, range: subrange) where !isProtected(match.range) {
                applyDelimitedSpan(
                    match: match,
                    in: textStorage,
                    lineOffset: lineOffset,
                    contentAttributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: QuillEditorPalette.secondaryText,
                    ]
                )
            }
        }

        // 6. Links ([label](url))
        if hasBracket {
            let linkMatches = linkRegex.matches(in: text, range: subrange)
            if !linkMatches.isEmpty {
                let urlFont = NSFont.systemFont(ofSize: max(11.5, baseFont.pointSize - 2), weight: .regular)
                for match in linkMatches where !isProtected(match.range) {
                    let openBracket = NSRange(location: lineOffset + match.range(at: 1).location, length: match.range(at: 1).length)
                    let label = NSRange(location: lineOffset + match.range(at: 2).location, length: match.range(at: 2).length)
                    let urlTail = NSRange(location: lineOffset + match.range(at: 3).location, length: match.range(at: 3).length)
                    textStorage.addAttributes([.foregroundColor: QuillEditorPalette.syntaxMuted], range: openBracket)
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.wikilinkResolvedText,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: QuillEditorPalette.wikilinkResolvedUnderline,
                    ], range: label)
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.syntaxMuted,
                        .font: urlFont,
                    ], range: urlTail)
                }
            }
        }
    }

    private static var monoFontCache: [Int: NSFont] = [:]
    private static func cachedMonoFont(size: CGFloat) -> NSFont {
        let key = Int((size * 10).rounded())
        if let cached = monoFontCache[key] { return cached }
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        monoFontCache[key] = font
        return font
    }

    private static func styleWikilinks(
        in textStorage: NSTextStorage,
        fullText: NSString,
        resolveWikilink: (String) -> Bool
    ) {
        guard textStorage.string.contains("[[") else { return }
        let links = NoteLinkParser.extractLinks(in: textStorage.string)
        guard !links.isEmpty else { return }

        for link in links {
            let fullRange = link.utf16Range
            guard fullRange.location != NSNotFound,
                  fullRange.length >= 4,
                  NSMaxRange(fullRange) <= fullText.length else {
                continue
            }

            let isResolved = resolveWikilink(link.target)
            let openRange = NSRange(location: fullRange.location, length: 2)
            let closeRange = NSRange(location: NSMaxRange(fullRange) - 2, length: 2)
            let innerRange = NSRange(location: fullRange.location + 2, length: fullRange.length - 4)

            textStorage.addAttributes([
                .quillWikilinkTarget: link.target,
                .quillWikilinkRange: NSValue(range: fullRange),
                .quillWikilinkResolved: isResolved,
            ], range: fullRange)

            textStorage.addAttributes([
                .foregroundColor: QuillEditorPalette.syntaxMuted,
            ], range: openRange)
            textStorage.addAttributes([
                .foregroundColor: QuillEditorPalette.syntaxMuted,
            ], range: closeRange)

            let innerString = fullText.substring(with: innerRange) as NSString
            let pipeRange = innerString.range(of: "|")
            let displayRange: NSRange
            if pipeRange.location != NSNotFound {
                let aliasOffset = pipeRange.location + 1
                let aliasLength = innerRange.length - aliasOffset
                let aliasCandidate = aliasLength > 0
                    ? innerString.substring(with: NSRange(location: aliasOffset, length: aliasLength)).trimmingCharacters(in: .whitespaces)
                    : ""
                if !aliasCandidate.isEmpty {
                    let targetAndPipeRange = NSRange(location: innerRange.location, length: aliasOffset)
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.syntaxMuted,
                    ], range: targetAndPipeRange)
                    displayRange = NSRange(location: innerRange.location + aliasOffset, length: aliasLength)
                } else {
                    let pipeGlobal = NSRange(location: innerRange.location + pipeRange.location, length: innerRange.length - pipeRange.location)
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.syntaxMuted,
                    ], range: pipeGlobal)
                    displayRange = NSRange(location: innerRange.location, length: pipeRange.location)
                }
            } else {
                displayRange = innerRange
            }

            if displayRange.length > 0 {
                if isResolved {
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.wikilinkResolvedText,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: QuillEditorPalette.wikilinkResolvedUnderline,
                    ], range: displayRange)
                } else {
                    textStorage.addAttributes([
                        .foregroundColor: QuillEditorPalette.wikilinkUnresolvedText,
                        .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                        .underlineColor: QuillEditorPalette.wikilinkUnresolvedUnderline,
                    ], range: displayRange)
                }
            }
        }
    }

    private static func applyDelimitedSpan(
        match: NSTextCheckingResult,
        in textStorage: NSTextStorage,
        lineOffset: Int,
        contentAttributes: [NSAttributedString.Key: Any]
    ) {
        let openRange = NSRange(location: lineOffset + match.range(at: 1).location, length: match.range(at: 1).length)
        let contentRange = NSRange(location: lineOffset + match.range(at: 2).location, length: match.range(at: 2).length)
        let closeRange = NSRange(location: lineOffset + match.range(at: 3).location, length: match.range(at: 3).length)

        textStorage.addAttributes(contentAttributes, range: contentRange)
        textStorage.addAttributes([.foregroundColor: QuillEditorPalette.syntaxMuted], range: openRange)
        textStorage.addAttributes([.foregroundColor: QuillEditorPalette.syntaxMuted], range: closeRange)
    }

    private struct TraitFontKey: Hashable {
        let name: String
        let sizeTenths: Int
        let traitsRaw: UInt
    }

    private static var traitFontCache: [TraitFontKey: NSFont] = [:]

    private static func fontWithTraits(_ traits: NSFontTraitMask, from base: NSFont) -> NSFont {
        let key = TraitFontKey(name: base.fontName, sizeTenths: Int((base.pointSize * 10).rounded()), traitsRaw: traits.rawValue)
        if let cached = traitFontCache[key] { return cached }
        let converted = NSFontManager.shared.convert(base, toHaveTrait: traits)
        traitFontCache[key] = converted
        return converted
    }

    private static func leadingSpaceCount(in line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }
}

// MARK: - Inline Image Preview Card

@MainActor
private final class QuillInlineImagePreviewView: NSView {
    private let imageView = NSImageView()
    private let overlayBar = NSView()
    private let captionPill = NSView()
    private let captionLabel = NSTextField(labelWithString: "")
    private let missingContainer = NSView()
    private let missingLabel = NSTextField(labelWithString: "")
    private let missingIcon = NSImageView()
    private let removeMissingButton = NSButton()
    private let openButton = NSButton()
    private let revealButton = NSButton()
    private let deleteButton = NSButton()

    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private(set) var info: QuillStyledImageInfo

    var onOpen: ((QuillStyledImageInfo) -> Void)?
    var onReveal: ((QuillStyledImageInfo) -> Void)?
    var onDelete: ((QuillStyledImageInfo) -> Void)?

    override var isFlipped: Bool { true }

    init(info: QuillStyledImageInfo) {
        self.info = info
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        setupSubviews()
        apply(info: info)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSubviews() {
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 10
        imageView.layer?.masksToBounds = true
        addSubview(imageView)

        // Hover action pill (top-right)
        overlayBar.wantsLayer = true
        overlayBar.layer?.cornerRadius = 8
        overlayBar.layer?.borderWidth = 0.75
        overlayBar.alphaValue = 0

        configureIconButton(openButton, symbol: "arrow.up.left.and.arrow.down.right", tooltip: "Open Image", action: #selector(handleOpen))
        configureIconButton(revealButton, symbol: "folder", tooltip: "Reveal in Finder", action: #selector(handleReveal))
        configureIconButton(deleteButton, symbol: "trash", tooltip: "Remove & Move to Trash", action: #selector(handleDelete), destructive: true)

        overlayBar.addSubview(openButton)
        overlayBar.addSubview(revealButton)
        overlayBar.addSubview(deleteButton)
        addSubview(overlayBar)

        // Hover filename/size pill (bottom-left)
        captionPill.wantsLayer = true
        captionPill.layer?.cornerRadius = 6
        captionPill.layer?.borderWidth = 0.65
        captionPill.alphaValue = 0

        captionLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        captionLabel.lineBreakMode = .byTruncatingMiddle
        captionLabel.maximumNumberOfLines = 1
        captionPill.addSubview(captionLabel)
        addSubview(captionPill)

        // Missing file fallback
        missingContainer.wantsLayer = true
        missingContainer.layer?.cornerRadius = 10
        missingContainer.layer?.borderWidth = 1

        missingIcon.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: "Missing image")
        missingIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        missingContainer.addSubview(missingIcon)

        missingLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        missingLabel.lineBreakMode = .byTruncatingMiddle
        missingLabel.maximumNumberOfLines = 1
        missingContainer.addSubview(missingLabel)

        removeMissingButton.title = String(localized: "Remove", comment: "Button on a missing image card in Quill to remove its broken Markdown link.")
        removeMissingButton.bezelStyle = .rounded
        removeMissingButton.controlSize = .small
        removeMissingButton.font = .systemFont(ofSize: 11, weight: .medium)
        removeMissingButton.target = self
        removeMissingButton.action = #selector(handleDelete)
        missingContainer.addSubview(removeMissingButton)
        addSubview(missingContainer)

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleOpen))
        imageView.addGestureRecognizer(click)
    }

    private func configureIconButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        action: Selector,
        destructive: Bool = false
    ) {
        button.isBordered = false
        button.title = ""
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        button.contentTintColor = destructive ? QuillEditorPalette.imageDestructiveTint : QuillEditorPalette.bodyText
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.wantsLayer = true
    }

    func apply(info newInfo: QuillStyledImageInfo) {
        self.info = newInfo
        applyAppearanceColors()

        if newInfo.existsOnDisk {
            imageView.isHidden = false
            missingContainer.isHidden = true
            imageView.image = QuillImageCache.image(for: newInfo.fileURL)
            let name = newInfo.fileURL.lastPathComponent
            if let bytes = newInfo.fileSizeBytes {
                captionLabel.stringValue = "\(name) · \(NoteImages.formattedByteSize(bytes))"
            } else {
                captionLabel.stringValue = name
            }
        } else {
            imageView.isHidden = true
            imageView.image = nil
            overlayBar.alphaValue = 0
            captionPill.alphaValue = 0
            missingContainer.isHidden = false
            missingLabel.stringValue = String(
                localized: "Image not found: \(newInfo.fileURL.lastPathComponent)",
                comment: "Fallback label shown inside Quill when a referenced local image file is missing on disk."
            )
        }
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = QuillEditorPalette.imageCardFill.cgColor
            layer?.borderWidth = info.existsOnDisk ? 0.75 : 0
            layer?.borderColor = QuillEditorPalette.imageCardStroke.cgColor

            overlayBar.layer?.backgroundColor = QuillEditorPalette.imageActionPill.cgColor
            overlayBar.layer?.borderColor = QuillEditorPalette.imageActionStroke.cgColor

            captionPill.layer?.backgroundColor = QuillEditorPalette.imageActionPill.cgColor
            captionPill.layer?.borderColor = QuillEditorPalette.imageActionStroke.cgColor
            captionLabel.textColor = QuillEditorPalette.bodyText

            missingContainer.layer?.backgroundColor = QuillEditorPalette.imageCardFill.cgColor
            missingContainer.layer?.borderColor = QuillEditorPalette.imageCardStroke.cgColor
            missingIcon.contentTintColor = QuillEditorPalette.secondaryText
            missingLabel.textColor = QuillEditorPalette.secondaryText

            openButton.contentTintColor = QuillEditorPalette.bodyText
            revealButton.contentTintColor = QuillEditorPalette.bodyText
            deleteButton.contentTintColor = QuillEditorPalette.imageDestructiveTint
        }
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        missingContainer.frame = bounds

        // Overlay bar top-right
        let barW: CGFloat = 86
        let barH: CGFloat = 26
        overlayBar.frame = NSRect(x: max(6, bounds.width - barW - 8), y: 8, width: barW, height: barH)
        openButton.frame = NSRect(x: 4, y: 2, width: 24, height: 22)
        revealButton.frame = NSRect(x: 31, y: 2, width: 24, height: 22)
        deleteButton.frame = NSRect(x: 58, y: 2, width: 24, height: 22)

        // Caption pill bottom-left (only if wide enough)
        captionLabel.sizeToFit()
        let maxPillW = max(60, bounds.width - 16)
        let pillW = min(maxPillW, captionLabel.frame.width + 14)
        let pillH: CGFloat = 20
        let shouldShowCaption = bounds.width >= 150 && bounds.height >= 72
        captionPill.isHidden = !shouldShowCaption
        if shouldShowCaption {
            captionPill.frame = NSRect(x: 8, y: max(8, bounds.height - pillH - 8), width: pillW, height: pillH)
            captionLabel.frame = NSRect(x: 7, y: 2.5, width: max(20, pillW - 14), height: 15)
        }

        // Missing fallback row
        let midY = floor((bounds.height - 20) / 2)
        missingIcon.frame = NSRect(x: 12, y: midY + 1, width: 18, height: 18)
        removeMissingButton.sizeToFit()
        let btnW = max(62, removeMissingButton.frame.width)
        removeMissingButton.frame = NSRect(x: max(12, bounds.width - btnW - 10), y: floor((bounds.height - 22) / 2), width: btnW, height: 22)
        missingLabel.frame = NSRect(
            x: 36,
            y: midY + 2,
            width: max(40, removeMissingButton.frame.minX - 44),
            height: 17
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHoverChrome()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateHoverChrome()
    }

    private func updateHoverChrome() {
        guard info.existsOnDisk else { return }
        let targetAlpha: CGFloat = isHovered ? 1 : 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            overlayBar.animator().alphaValue = targetAlpha
            captionPill.animator().alphaValue = targetAlpha
        }
    }

    @objc private func handleOpen() {
        guard info.existsOnDisk else { return }
        onOpen?(info)
    }

    @objc private func handleReveal() {
        guard info.existsOnDisk else { return }
        onReveal?(info)
    }

    @objc private func handleDelete() {
        onDelete?(info)
    }
}

// MARK: - Custom AppKit NSTextView

final class QuillMarkdownTextView: NSTextView {
    var onFormattingShortcut: ((QuillFormattingAction) -> Void)?
    var onAppearanceChanged: (() -> Void)?
    var onWikilinkClick: ((String) -> Void)?
    var onEnsureInteractiveFocus: (() -> Void)?
    var onInsertImages: (([QuillPasteboardImage], Int?) -> Bool)?
    var onWidthChanged: ((CGFloat) -> Void)?
    var isWikilinkAutocompleteOpen: (() -> Bool)?
    var onWikilinkAutocompleteKey: ((QuillWikilinkAutocompleteKeyAction) -> Bool)?
    var placeholderText: String = String(
        localized: "Start writing, or click Dictate to speak directly into this note…",
        comment: "Placeholder shown inside an empty Quill Markdown note editor."
    )

    private var trackingAreaRef: NSTrackingArea?
    private var lastReportedWidth: CGFloat = 0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        insertionPointColor = QuillEditorPalette.accent
        selectedTextAttributes = [.backgroundColor: QuillEditorPalette.selectionTint]
        onAppearanceChanged?()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateEditorialInsets(forWidth: newSize.width)
        if abs(newSize.width - lastReportedWidth) > 2 {
            lastReportedWidth = newSize.width
            onWidthChanged?(newSize.width)
        }
    }

    // MARK: - Image Paste & Drag-and-Drop

    override func paste(_ sender: Any?) {
        if isEditable {
            let images = Self.extractImages(from: NSPasteboard.general, preferFilesOnlyWhenTextPresent: true)
            if !images.isEmpty, onInsertImages?(images, nil) == true {
                return
            }
        }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if isEditable, !Self.extractImages(from: sender.draggingPasteboard, preferFilesOnlyWhenTextPresent: true).isEmpty {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard isEditable else { return super.performDragOperation(sender) }
        let images = Self.extractImages(from: sender.draggingPasteboard, preferFilesOnlyWhenTextPresent: true)
        guard !images.isEmpty else {
            return super.performDragOperation(sender)
        }

        let dropCharIndex: Int?
        if let layoutManager, let textContainer {
            let viewPoint = convert(sender.draggingLocation, from: nil)
            let containerPoint = NSPoint(
                x: viewPoint.x - textContainerOrigin.x,
                y: viewPoint.y - textContainerOrigin.y
            )
            dropCharIndex = layoutManager.characterIndex(
                for: containerPoint,
                in: textContainer,
                fractionOfDistanceBetweenInsertionPoints: nil
            )
        } else {
            dropCharIndex = nil
        }

        if onInsertImages?(images, dropCharIndex) == true {
            return true
        }
        return super.performDragOperation(sender)
    }

    private static func extractImages(
        from pasteboard: NSPasteboard,
        preferFilesOnlyWhenTextPresent: Bool
    ) -> [QuillPasteboardImage] {
        // 1. Check image file URLs first (Finder copies both fileURL and filename string).
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            var fileImages: [QuillPasteboardImage] = []
            for url in urls {
                guard let image = loadImage(fromFileURL: url) else { continue }
                fileImages.append(image)
            }
            if !fileImages.isEmpty {
                return fileImages
            }
        }

        // 2. For raw clipboard image data (screenshots, Safari "Copy Image", Figma, etc.),
        // defer to normal text paste if there's rich/plain text alongside it (e.g. HTML copy).
        if preferFilesOnlyWhenTextPresent,
           let plainText = pasteboard.string(forType: .string),
           !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return []
        }

        let directTypes: [(NSPasteboard.PasteboardType, String, Bool)] = [
            (.png, "png", false),
            (NSPasteboard.PasteboardType("public.jpeg"), "jpg", false),
            (NSPasteboard.PasteboardType("com.compuserve.gif"), "gif", false),
            (NSPasteboard.PasteboardType("org.webmproject.webp"), "webp", false),
            (NSPasteboard.PasteboardType("public.heic"), "heic", false),
            (.tiff, "png", true),
        ]

        for (type, ext, convertToPNG) in directTypes {
            guard let rawData = pasteboard.data(forType: type), !rawData.isEmpty else { continue }
            if convertToPNG {
                if let rep = NSBitmapImageRep(data: rawData),
                   let png = rep.representation(using: .png, properties: [:]) {
                    return [QuillPasteboardImage(data: png, fileExtension: "png", altText: "", baseName: "image")]
                }
            } else {
                return [QuillPasteboardImage(data: rawData, fileExtension: ext, altText: "", baseName: "image")]
            }
        }

        return []
    }

    private static func loadImage(fromFileURL url: URL) -> QuillPasteboardImage? {
        let ext = url.pathExtension.lowercased()
        let isImage: Bool
        if let type = UTType(filenameExtension: ext) {
            isImage = type.conforms(to: .image)
        } else {
            isImage = NoteImages.supportedExtensions.contains(ext)
        }
        guard isImage else { return nil }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }

        let stem = url.deletingPathExtension().lastPathComponent
        if ext == "tiff" || ext == "tif" || ext == "bmp" {
            if let rep = NSBitmapImageRep(data: data),
               let png = rep.representation(using: .png, properties: [:]) {
                return QuillPasteboardImage(data: png, fileExtension: "png", altText: stem, baseName: stem)
            }
        }

        let targetExt = NoteImages.supportedExtensions.contains(ext) ? ext : "png"
        return QuillPasteboardImage(data: data, fileExtension: targetExt, altText: stem, baseName: stem)
    }

    func updateEditorialInsets(forWidth width: CGFloat) {
        let maxColumnWidth: CGFloat = 740
        let minPadding: CGFloat = 28
        let horizontal = max(minPadding, floor((width - maxColumnWidth) / 2))
        if abs(textContainerInset.width - horizontal) > 0.5 || abs(textContainerInset.height - 20) > 0.5 {
            textContainerInset = NSSize(width: horizontal, height: 20)
        }
    }

    // MARK: - Placeholder & Block Decorations

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            let origin = textContainerOrigin
            let padding = textContainer?.lineFragmentPadding ?? 5
            let attrs: [NSAttributedString.Key: Any] = [
                .font: QuillMarkdownStyler.baseBodyFont,
                .foregroundColor: QuillEditorPalette.placeholder,
                .paragraphStyle: QuillMarkdownStyler.baseParagraphStyle,
            ]
            let drawRect = NSRect(
                x: origin.x + padding,
                y: origin.y,
                width: max(0, bounds.width - (origin.x + padding) * 2),
                height: 44
            )
            (placeholderText as NSString).draw(in: drawRect, withAttributes: attrs)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return }

        let origin = textContainerOrigin
        let glyphRange = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        let columnLeft = origin.x + textContainer.lineFragmentPadding
        let columnWidth = max(40, textContainer.containerSize.width - textContainer.lineFragmentPadding * 2)

        // 1. Fenced code block cards
        textStorage.enumerateAttribute(.quillCodeBlock, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let blockGlyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let bounding = layoutManager.boundingRect(forGlyphRange: blockGlyphs, in: textContainer)
            guard !bounding.isEmpty else { return }
            let cardRect = NSRect(
                x: columnLeft - 4,
                y: origin.y + bounding.minY - 2,
                width: columnWidth + 8,
                height: bounding.height + 4
            )
            let path = NSBezierPath(roundedRect: cardRect, xRadius: 8, yRadius: 8)
            QuillEditorPalette.codeBlockFill.setFill()
            path.fill()
            QuillEditorPalette.codeBlockStroke.setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }

        // 2. Blockquote vertical ink/bone accent bars
        textStorage.enumerateAttribute(.quillBlockquote, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let quoteGlyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let bounding = layoutManager.boundingRect(forGlyphRange: quoteGlyphs, in: textContainer)
            guard !bounding.isEmpty else { return }
            let barRect = NSRect(
                x: columnLeft + 4,
                y: origin.y + bounding.minY + 2,
                width: 2.5,
                height: max(12, bounding.height - 6)
            )
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25)
            QuillEditorPalette.quoteBar.setFill()
            barPath.fill()
        }

        // 3. Horizontal rule hairlines
        textStorage.enumerateAttribute(.quillHorizontalRule, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let ruleGlyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let bounding = layoutManager.boundingRect(forGlyphRange: ruleGlyphs, in: textContainer)
            guard !bounding.isEmpty else { return }
            let y = floor(origin.y + bounding.midY) + 0.5
            let linePath = NSBezierPath()
            linePath.move(to: NSPoint(x: columnLeft, y: y))
            linePath.line(to: NSPoint(x: columnLeft + columnWidth, y: y))
            QuillEditorPalette.dividerRule.setStroke()
            linePath.lineWidth = 1
            linePath.stroke()
        }

        // 4. Wikilink pill backgrounds
        textStorage.enumerateAttribute(.quillWikilinkRange, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let isResolved = (textStorage.attribute(.quillWikilinkResolved, at: range.location, effectiveRange: nil) as? Bool) ?? false
            let linkGlyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: linkGlyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainer
            ) { rect, _ in
                guard !rect.isEmpty else { return }
                let pillRect = NSRect(
                    x: origin.x + rect.minX - 2,
                    y: origin.y + rect.minY + 1,
                    width: rect.width + 4,
                    height: max(12, rect.height - 2)
                )
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                (isResolved ? QuillEditorPalette.wikilinkResolvedFill : QuillEditorPalette.wikilinkUnresolvedFill).setFill()
                pillPath.fill()
                (isResolved ? QuillEditorPalette.wikilinkResolvedStroke : QuillEditorPalette.wikilinkUnresolvedStroke).setStroke()
                pillPath.lineWidth = 0.6
                pillPath.stroke()
            }
        }
    }

    // MARK: - Interactive Checkboxes & Wikilinks

    override func mouseMoved(with event: NSEvent) {
        if isEditable {
            if checkboxRange(atWindowPoint: event.locationInWindow) != nil {
                NSCursor.pointingHand.set()
                return
            }
            if !event.modifierFlags.contains(.option),
               wikilinkTarget(atWindowPoint: event.locationInWindow) != nil {
                NSCursor.pointingHand.set()
                return
            }
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        onEnsureInteractiveFocus?()
        if let window, !(window.isKeyWindow && NSApp.isActive) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }

        if isEditable, event.clickCount == 1, let boxRange = checkboxRange(atWindowPoint: event.locationInWindow) {
            toggleCheckbox(at: boxRange)
            return
        }

        let wikilinkCandidate: (target: String, downPoint: NSPoint)?
        if isEditable,
           event.clickCount == 1,
           !event.modifierFlags.contains(.option),
           !event.modifierFlags.contains(.shift),
           let target = wikilinkTarget(atWindowPoint: event.locationInWindow) {
            wikilinkCandidate = (target, event.locationInWindow)
        } else {
            wikilinkCandidate = nil
        }

        super.mouseDown(with: event)

        if let candidate = wikilinkCandidate, selectedRange().length == 0 {
            let upPoint = window?.mouseLocationOutsideOfEventStream ?? candidate.downPoint
            let distance = hypot(upPoint.x - candidate.downPoint.x, upPoint.y - candidate.downPoint.y)
            if distance <= 5.0 {
                onWikilinkClick?(candidate.target)
                return
            }
        }

        if isEditable, let window {
            if window.firstResponder !== self {
                window.makeFirstResponder(self)
            } else if window.isKeyWindow, NSApp.isActive, NSTextInputContext.current !== inputContext {
                // Re-arm AppKit's input context if it ever detached while this text view remained first responder.
                window.makeFirstResponder(nil)
                window.makeFirstResponder(self)
            }
        }
    }

    private func wikilinkTarget(atWindowPoint windowPoint: NSPoint) -> String? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let viewPoint = convert(windowPoint, from: nil)
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < textStorage.length else { return nil }

        let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard containerPoint.x >= glyphRect.minX - 2,
              containerPoint.x <= glyphRect.maxX + 2,
              containerPoint.y >= glyphRect.minY - 2,
              containerPoint.y <= glyphRect.maxY + 2 else {
            return nil
        }

        return textStorage.attribute(.quillWikilinkTarget, at: charIndex, effectiveRange: nil) as? String
    }

    private func checkboxRange(atWindowPoint windowPoint: NSPoint) -> NSRange? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let viewPoint = convert(windowPoint, from: nil)
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < textStorage.length else { return nil }

        // Ensure pointer actually landed near the line (not empty space far to the right).
        let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard containerPoint.x >= glyphRect.minX - 6,
              containerPoint.x <= glyphRect.maxX + 8,
              containerPoint.y >= glyphRect.minY - 4,
              containerPoint.y <= glyphRect.maxY + 4 else {
            return nil
        }

        if let value = textStorage.attribute(.quillCheckboxRange, at: charIndex, effectiveRange: nil) as? NSValue {
            let boxRange = value.rangeValue
            if boxRange.location != NSNotFound && NSMaxRange(boxRange) <= textStorage.length {
                return boxRange
            }
        }
        return nil
    }

    private func toggleCheckbox(at boxRange: NSRange) {
        let nsText = string as NSString
        guard NSMaxRange(boxRange) <= nsText.length else { return }
        let current = nsText.substring(with: boxRange)
        let replacement = (current.lowercased() == "[x]") ? "[ ]" : "[x]"
        let savedSelection = selectedRange()

        if shouldChangeText(in: boxRange, replacementString: replacement) {
            textStorage?.replaceCharacters(in: boxRange, with: replacement)
            didChangeText()
            undoManager?.setActionName(String(localized: "Toggle Task", comment: "Undo action name when toggling a Markdown checklist item in Quill."))
            let clamped = NSRange(
                location: min(savedSelection.location, (string as NSString).length),
                length: min(savedSelection.length, max(0, (string as NSString).length - min(savedSelection.location, (string as NSString).length)))
            )
            setSelectedRange(clamped)
        }
    }

    // MARK: - Smart List Continuation, Indentation & Autocomplete Keys

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.dismiss) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func moveDown(_ sender: Any?) {
        if isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.moveDown) == true {
            return
        }
        super.moveDown(sender)
    }

    override func moveUp(_ sender: Any?) {
        if isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.moveUp) == true {
            return
        }
        super.moveUp(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.dismiss) == true {
            return
        }
        super.cancelOperation(sender)
    }

    override func insertNewline(_ sender: Any?) {
        if isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.commit) == true {
            return
        }
        let sel = selectedRange()
        guard sel.length == 0 else {
            super.insertNewline(sender)
            return
        }

        let nsText = string as NSString
        let lineRange = nsText.lineRange(for: NSRange(location: sel.location, length: 0))
        let lineRaw = nsText.substring(with: lineRange)
        let lineContent = lineRaw.hasSuffix("\n") ? String(lineRaw.dropLast()) : lineRaw
        let lineEnd = lineRange.location + (lineContent as NSString).length

        // Only auto-continue when caret is at or past the end of the line's prefix.
        if let continuation = Self.listContinuation(forLine: lineContent) {
            let prefixEnd = lineRange.location + continuation.prefixUTF16Length
            if sel.location >= prefixEnd {
                if continuation.isEmptyItem && sel.location == lineEnd {
                    // Second Enter on an empty list item cleanly exits the list.
                    let removeRange = NSRange(location: lineRange.location, length: (lineContent as NSString).length)
                    if shouldChangeText(in: removeRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: removeRange, with: "")
                        didChangeText()
                        setSelectedRange(NSRange(location: lineRange.location, length: 0))
                    }
                    return
                } else {
                    let insertion = "\n" + continuation.nextPrefix
                    if shouldChangeText(in: sel, replacementString: insertion) {
                        textStorage?.replaceCharacters(in: sel, with: insertion)
                        didChangeText()
                        setSelectedRange(NSRange(location: sel.location + (insertion as NSString).length, length: 0))
                    }
                    return
                }
            }
        }

        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if isWikilinkAutocompleteOpen?() == true,
           onWikilinkAutocompleteKey?(.commit) == true {
            return
        }
        if adjustListIndent(delta: 2) { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if adjustListIndent(delta: -2) { return }
        super.insertBacktab(sender)
    }

    private func adjustListIndent(delta: Int) -> Bool {
        let nsText = string as NSString
        let sel = selectedRange()
        let lineRange = nsText.lineRange(for: sel)
        let block = nsText.substring(with: lineRange)
        let lines = block.components(separatedBy: "\n")
        let hasTrailingNewline = block.hasSuffix("\n")
        let workingLines = hasTrailingNewline ? Array(lines.dropLast()) : lines

        let isListBlock = workingLines.contains { line in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            return trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ")
                || trimmed.range(of: #"^\d+\.\s"#, options: .regularExpression) != nil
        }
        guard isListBlock else { return false }

        var transformed: [String] = []
        var firstLineDelta = 0
        for (idx, line) in workingLines.enumerated() {
            if delta > 0 {
                transformed.append("  " + line)
                if idx == 0 { firstLineDelta = 2 }
            } else {
                if line.hasPrefix("  ") {
                    transformed.append(String(line.dropFirst(2)))
                    if idx == 0 { firstLineDelta = -2 }
                } else if line.hasPrefix("\t") || line.hasPrefix(" ") {
                    transformed.append(String(line.dropFirst(1)))
                    if idx == 0 { firstLineDelta = -1 }
                } else {
                    transformed.append(line)
                }
            }
        }

        let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        guard replacement != block else { return true }

        if shouldChangeText(in: lineRange, replacementString: replacement) {
            textStorage?.replaceCharacters(in: lineRange, with: replacement)
            didChangeText()
            if sel.length == 0 {
                let newLoc = max(lineRange.location, sel.location + firstLineDelta)
                setSelectedRange(NSRange(location: min(newLoc, (string as NSString).length), length: 0))
            } else {
                setSelectedRange(NSRange(location: lineRange.location, length: (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)))
            }
        }
        return true
    }

    private struct ListContinuation {
        let nextPrefix: String
        let prefixUTF16Length: Int
        let isEmptyItem: Bool
    }

    private static let continuationChecklist = try! NSRegularExpression(pattern: "^(\\s*)([-*+])\\s+\\[[ xX]\\]\\s+(.*)$")
    private static let continuationBullet = try! NSRegularExpression(pattern: "^(\\s*)([-*+])\\s+(.*)$")
    private static let continuationNumbered = try! NSRegularExpression(pattern: "^(\\s*)(\\d+)\\.\\s+(.*)$")
    private static let continuationQuote = try! NSRegularExpression(pattern: "^(\\s*>\\s?)(.*)$")

    private static func listContinuation(forLine line: String) -> ListContinuation? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let m = continuationChecklist.firstMatch(in: line, range: range) {
            let indent = ns.substring(with: m.range(at: 1))
            let marker = ns.substring(with: m.range(at: 2))
            let body = ns.substring(with: m.range(at: 3))
            let prefixLen = m.range(at: 3).location
            return ListContinuation(
                nextPrefix: "\(indent)\(marker) [ ] ",
                prefixUTF16Length: prefixLen,
                isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
            )
        }
        if let m = continuationBullet.firstMatch(in: line, range: range) {
            let indent = ns.substring(with: m.range(at: 1))
            let marker = ns.substring(with: m.range(at: 2))
            let body = ns.substring(with: m.range(at: 3))
            let prefixLen = m.range(at: 3).location
            return ListContinuation(
                nextPrefix: "\(indent)\(marker) ",
                prefixUTF16Length: prefixLen,
                isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
            )
        }
        if let m = continuationNumbered.firstMatch(in: line, range: range) {
            let indent = ns.substring(with: m.range(at: 1))
            let number = Int(ns.substring(with: m.range(at: 2))) ?? 1
            let body = ns.substring(with: m.range(at: 3))
            let prefixLen = m.range(at: 3).location
            return ListContinuation(
                nextPrefix: "\(indent)\(number + 1). ",
                prefixUTF16Length: prefixLen,
                isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
            )
        }
        if let m = continuationQuote.firstMatch(in: line, range: range) {
            let prefix = ns.substring(with: m.range(at: 1))
            let body = ns.substring(with: m.range(at: 2))
            return ListContinuation(
                nextPrefix: prefix.hasSuffix(" ") ? prefix : "\(prefix) ",
                prefixUTF16Length: m.range(at: 2).location,
                isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
            )
        }
        return nil
    }

    // MARK: - Formatting Keyboard Shortcuts

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isEditable, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command {
            switch key {
            case "b":
                onFormattingShortcut?(.bold)
                return true
            case "i":
                onFormattingShortcut?(.italic)
                return true
            case "e":
                onFormattingShortcut?(.inlineCode)
                return true
            case "k":
                onFormattingShortcut?(.wikilink)
                return true
            default:
                break
            }
        } else if flags == [.command, .shift] {
            switch key {
            case "x":
                onFormattingShortcut?(.checklist)
                return true
            case "7":
                onFormattingShortcut?(.numberedList)
                return true
            case "8":
                onFormattingShortcut?(.bulletList)
                return true
            case ".":
                onFormattingShortcut?(.blockquote)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - SwiftUI NSViewRepresentable Wrapper

struct QuillMarkdownEditor: NSViewRepresentable {
    let noteID: UUID
    let text: String
    let reloadToken: UUID
    let isDictating: Bool
    let wikilinkResolutionSignature: Set<String>
    let controller: QuillController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(size: NSSize(width: 740, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let textView = QuillMarkdownTextView(frame: .zero, textContainer: textContainer)
        textView.delegate = context.coordinator
        textView.setAccessibilityIdentifier("quill-markdown-editor")
        textView.isEditable = !isDictating
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.insertionPointColor = QuillEditorPalette.accent
        textView.selectedTextAttributes = [.backgroundColor: QuillEditorPalette.selectionTint]
        textView.typingAttributes = QuillMarkdownStyler.baseTypingAttributes
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 28, height: 20)
        textView.registerForDraggedTypes([.fileURL, .png, .tiff])

        textView.onFormattingShortcut = { [weak coordinator = context.coordinator] action in
            coordinator?.applyFormatting(action)
        }
        textView.onAppearanceChanged = { [weak coordinator = context.coordinator] in
            coordinator?.restyleTextStorage()
        }
        textView.onWikilinkClick = { [weak coordinator = context.coordinator] target in
            coordinator?.handleWikilinkClick(target)
        }
        textView.onEnsureInteractiveFocus = { [weak coordinator = context.coordinator] in
            coordinator?.ensureInteractiveState()
        }
        textView.onInsertImages = { [weak coordinator = context.coordinator] images, dropCharIndex in
            coordinator?.insertImages(images, atCharacterIndex: dropCharIndex) ?? false
        }
        textView.onWidthChanged = { [weak coordinator = context.coordinator] _ in
            coordinator?.handleEditorWidthChanged()
        }
        textView.isWikilinkAutocompleteOpen = { [weak coordinator = context.coordinator] in
            coordinator?.controller?.wikilinkAutocomplete != nil
        }
        textView.onWikilinkAutocompleteKey = { [weak coordinator = context.coordinator] action in
            coordinator?.handleWikilinkAutocompleteKey(action) ?? false
        }

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true

        context.coordinator.attach(textView: textView, scrollView: scrollView)
        context.coordinator.updateWikilinkSignature(wikilinkResolutionSignature, restyleIfChanged: false)
        context.coordinator.loadDocumentText(text, noteID: noteID, reloadToken: reloadToken)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.controller = controller
        if controller.editorBridge !== context.coordinator {
            controller.editorBridge = context.coordinator
        }
        context.coordinator.syncMinimumEditorHeight()
        context.coordinator.setEditingLocked(isDictating)

        // Only replace the buffer when switching notes or when an explicit reload/tidy/undo occurred.
        // Never overwrite during user typing or debounced auto-save so cursor and scroll stay rock-solid.
        if context.coordinator.loadedNoteID != noteID || context.coordinator.loadedReloadToken != reloadToken {
            context.coordinator.updateWikilinkSignature(wikilinkResolutionSignature, restyleIfChanged: false)
            context.coordinator.loadDocumentText(text, noteID: noteID, reloadToken: reloadToken)
        } else {
            context.coordinator.updateWikilinkSignature(wikilinkResolutionSignature, restyleIfChanged: true)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    // MARK: - Coordinator & QuillEditorBridge

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, QuillEditorBridge {
        weak var controller: QuillController?
        weak var textView: QuillMarkdownTextView?
        weak var scrollView: NSScrollView?
        private(set) var loadedNoteID: UUID?
        private(set) var loadedReloadToken: UUID?

        private var isProgrammaticUpdate = false
        private var liveSession: LiveDictationSession?
        private var didAbandonLiveSession = false
        private var lastWikilinkSignature: Set<String> = []
        private var imagePreviewViews: [String: QuillInlineImagePreviewView] = [:]
        private var lastStyledContentWidth: CGFloat = 680
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?

        private struct LiveDictationSession {
            let anchorLocation: Int
            let leadingPrefix: String
            let savedSelectionRange: NSRange
            let savedReplacedText: String
            var insertedUTF16Length: Int
            var hasRemovedSavedSelection: Bool
            var volatileRange: NSRange?
        }

        init(controller: QuillController) {
            self.controller = controller
            super.init()
        }

        func attach(textView: QuillMarkdownTextView, scrollView: NSScrollView) {
            self.textView = textView
            self.scrollView = scrollView
            controller?.editorBridge = self
            if let existing = boundsObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = frameObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.controller?.wikilinkAutocomplete != nil else { return }
                    self.updateWikilinkAutocompleteState()
                }
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMinimumEditorHeight()
                }
            }
            syncMinimumEditorHeight()
        }

        func detach() {
            if let existing = boundsObserver {
                NotificationCenter.default.removeObserver(existing)
                boundsObserver = nil
            }
            if let existing = frameObserver {
                NotificationCenter.default.removeObserver(existing)
                frameObserver = nil
            }
            if controller?.editorBridge === self {
                controller?.editorBridge = nil
            }
            controller?.dismissWikilinkAutocomplete()
            for view in imagePreviewViews.values {
                view.removeFromSuperview()
            }
            imagePreviewViews.removeAll()
            textView = nil
            scrollView = nil
            liveSession = nil
            didAbandonLiveSession = false
        }

        func syncMinimumEditorHeight() {
            guard let textView, let scrollView else { return }
            let viewportHeight = max(0, floor(scrollView.contentSize.height))
            if abs(textView.minSize.height - viewportHeight) > 0.5 {
                textView.minSize = NSSize(width: 0, height: viewportHeight)
                if textView.frame.height < viewportHeight {
                    var frame = textView.frame
                    frame.size.height = viewportHeight
                    textView.frame = frame
                }
            }
        }

        func ensureInteractiveState() {
            guard let textView else { return }
            let isDictating = controller?.isDictating ?? false
            if !isDictating {
                if !textView.isEditable {
                    DiagnosticLog.log(.app, "quill editor self-healed stuck non-editable state on click")
                    textView.isEditable = true
                }
                if liveSession != nil {
                    liveSession = nil
                    didAbandonLiveSession = false
                }
            }
        }

        private func withoutUndoRegistration(on textView: NSTextView, _ body: () -> Void) {
            let undoManager = textView.undoManager
            let didDisable: Bool
            if let undoManager, undoManager.isUndoRegistrationEnabled {
                undoManager.disableUndoRegistration()
                didDisable = true
            } else {
                didDisable = false
            }
            defer {
                if didDisable, let undoManager, !undoManager.isUndoRegistrationEnabled {
                    undoManager.enableUndoRegistration()
                }
            }
            body()
        }

        private func restoreInputContextAfterUnlock(in textView: QuillMarkdownTextView) {
            guard textView.isEditable, let window = textView.window else { return }
            if window.firstResponder === textView {
                if window.isKeyWindow, NSApp.isActive, NSTextInputContext.current !== textView.inputContext {
                    window.makeFirstResponder(nil)
                    window.makeFirstResponder(textView)
                }
            } else if window.isKeyWindow, NSApp.isActive, window.firstResponder === window {
                // Clicking header Dictate/Stop swaps the SwiftUI button view and can leave the
                // window itself as first responder; hand typing focus straight back to the editor.
                window.makeFirstResponder(textView)
            }
        }

        func updateWikilinkSignature(_ signature: Set<String>, restyleIfChanged: Bool) {
            guard signature != lastWikilinkSignature else { return }
            lastWikilinkSignature = signature
            if restyleIfChanged {
                restyleTextStorage()
            }
        }

        func setEditingLocked(_ locked: Bool) {
            guard let textView else { return }
            let desiredEditable = !locked
            let wasEditable = textView.isEditable
            if wasEditable != desiredEditable {
                textView.isEditable = desiredEditable
                if !wasEditable && desiredEditable {
                    restoreInputContextAfterUnlock(in: textView)
                }
            }
        }

        func loadDocumentText(_ newText: String, noteID: UUID, reloadToken: UUID) {
            guard let textView else { return }
            let switchingNote = loadedNoteID != noteID
            loadedNoteID = noteID
            loadedReloadToken = reloadToken
            liveSession = nil
            didAbandonLiveSession = false

            let savedSelection = textView.selectedRange()
            let savedScrollPoint = textView.enclosingScrollView?.contentView.bounds.origin

            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }

            if switchingNote {
                textView.undoManager?.removeAllActions()
            }

            withoutUndoRegistration(on: textView) {
                textView.string = newText
                restyleTextStorage()
            }

            if switchingNote {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                textView.scrollToBeginningOfDocument(nil)
            } else {
                let maxLen = (newText as NSString).length
                let loc = min(savedSelection.location, maxLen)
                let len = min(savedSelection.length, max(0, maxLen - loc))
                textView.setSelectedRange(NSRange(location: loc, length: len))
                if let savedScrollPoint {
                    textView.scroll(savedScrollPoint)
                }
            }
            textView.isEditable = !(controller?.isDictating ?? false)
            syncMinimumEditorHeight()
            controller?.updateSelectionLength(textView.selectedRange().length)
        }

        func handleEditorWidthChanged() {
            guard let textView, let textContainer = textView.textContainer else { return }
            let width = max(180, textContainer.containerSize.width - textContainer.lineFragmentPadding * 2)
            if abs(width - lastStyledContentWidth) > 8, !imagePreviewViews.isEmpty {
                restyleTextStorage()
            } else {
                syncInlineImagePreviews()
            }
        }

        func insertImages(_ images: [QuillPasteboardImage], atCharacterIndex dropCharIndex: Int?) -> Bool {
            guard let textView, let controller, !images.isEmpty else { return false }
            var markdownLinks: [String] = []
            markdownLinks.reserveCapacity(images.count)

            for image in images {
                if let md = controller.importImageAsset(
                    data: image.data,
                    fileExtension: image.fileExtension,
                    altText: image.altText,
                    baseName: image.baseName
                ) {
                    markdownLinks.append(md)
                }
            }
            guard !markdownLinks.isEmpty else { return false }

            let ns = textView.string as NSString
            let targetRange: NSRange
            if let dropCharIndex {
                let clamped = min(max(0, dropCharIndex), ns.length)
                targetRange = NSRange(location: clamped, length: 0)
            } else {
                targetRange = textView.selectedRange()
            }

            let needsLeadingNewline = targetRange.location > 0 && ns.character(at: targetRange.location - 1) != 10
            let afterPos = NSMaxRange(targetRange)
            let needsTrailingNewline = afterPos >= ns.length || ns.character(at: afterPos) != 10

            let prefix = needsLeadingNewline ? "\n" : ""
            let suffix = needsTrailingNewline ? "\n" : ""
            let insertion = prefix + markdownLinks.joined(separator: "\n\n") + suffix
            let newCaret = targetRange.location + (insertion as NSString).length

            textView.window?.makeFirstResponder(textView)
            replaceUndoably(
                in: targetRange,
                with: insertion,
                actionName: images.count == 1
                    ? String(localized: "Paste Image", comment: "Undo action name when pasting an image into a Quill note.")
                    : String(localized: "Paste Images", comment: "Undo action name when pasting multiple images into a Quill note."),
                newSelection: NSRange(location: newCaret, length: 0)
            )
            return true
        }

        private func syncInlineImagePreviews() {
            guard let textView,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer,
                  let storage = textView.textStorage else {
                return
            }

            var activeInfos: [QuillStyledImageInfo] = []
            if storage.length > 0 {
                storage.enumerateAttribute(.quillImagePreview, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
                    if let info = value as? QuillStyledImageInfo {
                        activeInfos.append(info)
                    }
                }
            }

            var activeIDs = Set<String>()
            activeIDs.reserveCapacity(activeInfos.count)
            let origin = textView.textContainerOrigin

            if !activeInfos.isEmpty {
                layoutManager.ensureLayout(for: textContainer)
            }

            for info in activeInfos {
                activeIDs.insert(info.id)
                guard NSMaxRange(info.lineRange) <= storage.length else { continue }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: info.lineRange, actualCharacterRange: nil)
                guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { continue }
                let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                let frame = NSRect(
                    x: floor(origin.x + textContainer.lineFragmentPadding),
                    y: floor(origin.y + lineRect.maxY + 6),
                    width: info.previewSize.width,
                    height: info.previewSize.height
                )

                let previewView: QuillInlineImagePreviewView
                if let existing = imagePreviewViews[info.id] {
                    previewView = existing
                    previewView.apply(info: info)
                } else {
                    previewView = QuillInlineImagePreviewView(info: info)
                    previewView.onOpen = { [weak self] item in
                        NSWorkspace.shared.open(item.fileURL)
                        _ = self
                    }
                    previewView.onReveal = { [weak self] item in
                        self?.controller?.revealImageURL(item.fileURL)
                    }
                    previewView.onDelete = { [weak self] item in
                        guard let self, let controller = self.controller else { return }
                        let asset = NoteImageAsset(
                            reference: item.reference,
                            relativePath: item.relativePath,
                            fileURL: item.fileURL,
                            fileSizeBytes: item.fileSizeBytes,
                            existsOnDisk: item.existsOnDisk
                        )
                        controller.removeImageAsset(asset, deleteFromDisk: true)
                    }
                    textView.addSubview(previewView)
                    imagePreviewViews[info.id] = previewView
                }

                if previewView.frame != frame {
                    previewView.frame = frame
                }
            }

            for (id, view) in imagePreviewViews where !activeIDs.contains(id) {
                view.removeFromSuperview()
                imagePreviewViews.removeValue(forKey: id)
            }
        }

        func restyleTextStorage() {
            guard let textView, let storage = textView.textStorage else { return }
            if textView.hasMarkedText() { return }
            let lookup = controller.map { NoteLinkIndex.ResolutionLookup(notes: $0.notes) }
            let containerWidth = textView.textContainer.map { max(180, $0.containerSize.width - $0.lineFragmentPadding * 2) } ?? 680
            lastStyledContentWidth = containerWidth
            let notesDir = controller?.store.directory
            withoutUndoRegistration(on: textView) {
                QuillMarkdownStyler.style(
                    textStorage: storage,
                    volatileRange: liveSession?.volatileRange,
                    availableContentWidth: containerWidth,
                    notesDirectory: notesDir,
                    resolveWikilink: { target in
                        lookup?.resolve(target: target) != nil
                    }
                )
                textView.typingAttributes = Self.typingAttributesForCurrentCaret(in: textView, storage: storage)
            }
            syncInlineImagePreviews()
            textView.needsDisplay = true
        }

        private static func typingAttributesForCurrentCaret(
            in textView: QuillMarkdownTextView,
            storage: NSTextStorage
        ) -> [NSAttributedString.Key: Any] {
            let ns = storage.string as NSString
            guard ns.length > 0 else { return QuillMarkdownStyler.baseTypingAttributes }
            let caret = min(max(0, textView.selectedRange().location), ns.length)
            let lineRange = ns.lineRange(for: NSRange(location: min(caret, ns.length - 1), length: 0))
            // Keep heading font metrics while typing inside a Markdown heading line.
            if caret > lineRange.location {
                let linePrefix = ns.substring(with: NSRange(location: lineRange.location, length: min(8, lineRange.length)))
                if linePrefix.range(of: #"^#{1,6}\s"#, options: .regularExpression) != nil {
                    let probe = min(caret - 1, ns.length - 1)
                    if let headingFont = storage.attribute(.font, at: probe, effectiveRange: nil) as? NSFont,
                       headingFont.pointSize > QuillMarkdownStyler.bodyFontSize {
                        var attrs = QuillMarkdownStyler.baseTypingAttributes
                        attrs[.font] = headingFont
                        if let para = storage.attribute(.paragraphStyle, at: probe, effectiveRange: nil) {
                            attrs[.paragraphStyle] = para
                        }
                        if let kern = storage.attribute(.kern, at: probe, effectiveRange: nil) {
                            attrs[.kern] = kern
                        }
                        return attrs
                    }
                }
            }
            return QuillMarkdownStyler.baseTypingAttributes
        }

        // MARK: - NSTextViewDelegate

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            if liveSession != nil {
                // Defensive safety guard: if an unexpected non-programmatic edit mutates the buffer
                // during live dictation, abandon the live session so stale UTF-16 ranges never corrupt text.
                liveSession = nil
                didAbandonLiveSession = true
            }
            let currentText = textView.string
            restyleTextStorage()
            controller?.updateBody(currentText)
            controller?.updateSelectionLength(textView.selectedRange().length)
            updateWikilinkAutocompleteState()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            controller?.updateSelectionLength(textView.selectedRange().length)
            updateWikilinkAutocompleteState()
        }

        func textDidEndEditing(_ notification: Notification) {
            controller?.dismissWikilinkAutocomplete()
        }

        // MARK: - Wikilink Click & Live `[[` Autocomplete

        func handleWikilinkClick(_ target: String) {
            controller?.openWikilink(target: target)
        }

        func handleWikilinkAutocompleteKey(_ action: QuillWikilinkAutocompleteKeyAction) -> Bool {
            guard let controller, controller.wikilinkAutocomplete != nil else { return false }
            switch action {
            case .moveDown:
                controller.moveWikilinkSelection(delta: 1)
                return true
            case .moveUp:
                controller.moveWikilinkSelection(delta: -1)
                return true
            case .commit:
                if controller.commitSelectedWikilinkAutocomplete() {
                    return true
                }
                controller.dismissWikilinkAutocomplete()
                return false
            case .dismiss:
                controller.dismissWikilinkAutocomplete()
                return true
            }
        }

        func insertWikilinkCompletion(target: String, replacing range: NSRange) {
            guard let textView else { return }
            let ns = textView.string as NSString
            guard range.location != NSNotFound,
                  range.location >= 0,
                  NSMaxRange(range) <= ns.length else {
                controller?.dismissWikilinkAutocomplete()
                return
            }
            let replacement = "[[\(target)]]"
            let newCaret = range.location + (replacement as NSString).length
            textView.window?.makeFirstResponder(textView)
            replaceUndoably(
                in: range,
                with: replacement,
                actionName: String(localized: "Insert Note Link", comment: "Undo action name when inserting a wikilink in Quill."),
                newSelection: NSRange(location: newCaret, length: 0)
            )
            controller?.dismissWikilinkAutocomplete()
        }

        private func updateWikilinkAutocompleteState() {
            guard let textView,
                  let scrollView,
                  let controller,
                  textView.isEditable,
                  liveSession == nil,
                  !controller.isDictating,
                  !controller.isTidyingMarkdown,
                  textView.window?.firstResponder === textView else {
                controller?.dismissWikilinkAutocomplete()
                return
            }

            let sel = textView.selectedRange()
            guard sel.length == 0 else {
                controller.dismissWikilinkAutocomplete()
                return
            }

            guard let match = Self.activeWikilinkTrigger(in: textView.string, caretUTF16: sel.location) else {
                controller.dismissWikilinkAutocomplete()
                return
            }

            guard let caretRect = anchorRectInScrollView(forUTF16Index: match.triggerRange.location, in: textView, scrollView: scrollView) else {
                controller.dismissWikilinkAutocomplete()
                return
            }

            // Dismiss cleanly if the caret has been scrolled completely out of the visible viewport.
            if caretRect.maxY < 0 || caretRect.minY > scrollView.bounds.height {
                controller.dismissWikilinkAutocomplete()
                return
            }

            controller.updateWikilinkAutocomplete(
                triggerRange: match.triggerRange,
                query: match.query,
                caretRect: caretRect
            )
        }

        private func anchorRectInScrollView(
            forUTF16Index charIndex: Int,
            in textView: QuillMarkdownTextView,
            scrollView: NSScrollView
        ) -> CGRect? {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return nil }
            let nsLen = (textView.string as NSString).length
            let rectInContainer: NSRect
            if nsLen == 0 {
                rectInContainer = NSRect(x: textContainer.lineFragmentPadding, y: 0, width: 2, height: 20)
            } else {
                let safeIdx = min(max(0, charIndex), max(0, nsLen - 1))
                let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: safeIdx, length: 1), actualCharacterRange: nil)
                let bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                rectInContainer = bounding.isEmpty ? layoutManager.extraLineFragmentRect : bounding
            }
            let rectInTextView = NSRect(
                x: textView.textContainerOrigin.x + rectInContainer.minX,
                y: textView.textContainerOrigin.y + rectInContainer.minY,
                width: max(2, rectInContainer.width),
                height: max(18, rectInContainer.height)
            )
            var converted = scrollView.convert(rectInTextView, from: textView)
            if !scrollView.isFlipped {
                converted.origin.y = scrollView.bounds.height - converted.maxY
            }
            return converted
        }

        private static func activeWikilinkTrigger(
            in text: String,
            caretUTF16: Int
        ) -> (triggerRange: NSRange, query: String)? {
            let ns = text as NSString
            guard caretUTF16 >= 2, caretUTF16 <= ns.length else { return nil }

            let currentLineRange = ns.lineRange(for: NSRange(location: caretUTF16, length: 0))
            let prefixLen = caretUTF16 - currentLineRange.location
            guard prefixLen >= 2 else { return nil }

            // Fast-path: check current line for an open `[[` FIRST before scanning preceding lines for code fences.
            var idx = caretUTF16 - 1
            var openGlobal: Int?
            var backtickCount = 0
            while idx >= currentLineRange.location {
                let ch = ns.character(at: idx)
                if ch == 0x60 { // '`'
                    backtickCount += 1
                } else if openGlobal == nil {
                    if ch == 0x5D || ch == 0x7C || ch == 0x0A || ch == 0x0D { // ']', '|', '\n', '\r'
                        return nil
                    }
                    if ch == 0x5B { // '['
                        if idx > currentLineRange.location && ns.character(at: idx - 1) == 0x5B {
                            openGlobal = idx - 1
                            idx -= 1
                        } else {
                            return nil
                        }
                    }
                }
                idx -= 1
            }

            guard let openGlobal, backtickCount % 2 == 0 else { return nil }

            // If there's already a closing `]]` ahead on the same line before another `[`, don't hijack editing.
            let lineEnd = NSMaxRange(currentLineRange)
            var forward = caretUTF16
            while forward < lineEnd {
                let ch = ns.character(at: forward)
                if ch == 0x0A || ch == 0x0D || ch == 0x5B { break }
                if ch == 0x5D && forward + 1 < lineEnd && ns.character(at: forward + 1) == 0x5D {
                    return nil
                }
                forward += 1
            }

            // Only now verify the caret isn't inside a fenced code block (``` or ~~~).
            var inFence = false
            var fenceChar: UInt16 = 0
            var scanLineStart = 0
            while scanLineStart < currentLineRange.location {
                let lr = ns.lineRange(for: NSRange(location: scanLineStart, length: 0))
                let line = ns.substring(with: lr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inFence {
                    if line.hasPrefix("```") {
                        let rest = line.dropFirst(3)
                        if !rest.contains("`") {
                            inFence = true
                            fenceChar = 0x60
                        }
                    } else if line.hasPrefix("~~~") {
                        inFence = true
                        fenceChar = 0x7E
                    }
                } else {
                    if fenceChar == 0x60 && line.hasPrefix("```") {
                        inFence = false
                    } else if fenceChar == 0x7E && line.hasPrefix("~~~") {
                        inFence = false
                    }
                }
                scanLineStart = NSMaxRange(lr)
            }
            guard !inFence else { return nil }

            let queryStart = openGlobal + 2
            let queryLen = caretUTF16 - queryStart
            let query = queryLen > 0 ? ns.substring(with: NSRange(location: queryStart, length: queryLen)) : ""
            return (NSRange(location: openGlobal, length: caretUTF16 - openGlobal), query)
        }

        // MARK: - QuillEditorBridge

        func focusEditor(moveToEnd: Bool) {
            guard let textView else { return }
            textView.window?.makeFirstResponder(textView)
            if moveToEnd {
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
                textView.scrollRangeToVisible(NSRange(location: end, length: 0))
            }
        }

        func selectedTextAndRange() -> (text: String, range: NSRange)? {
            guard let textView else { return nil }
            let range = textView.selectedRange()
            guard range.location != NSNotFound, range.length > 0 else { return nil }
            let ns = textView.string as NSString
            guard NSMaxRange(range) <= ns.length else { return nil }
            return (ns.substring(with: range), range)
        }

        func applyUndoableReplacement(_ replacement: String, in range: NSRange?, actionName: String) {
            guard let textView else { return }
            let ns = textView.string as NSString
            let targetRange: NSRange
            if let range, range.location != NSNotFound, NSMaxRange(range) <= ns.length {
                targetRange = range
            } else {
                targetRange = NSRange(location: 0, length: ns.length)
            }

            let savedScrollPoint = textView.enclosingScrollView?.contentView.bounds.origin
            let isFullReplace = targetRange.location == 0 && targetRange.length == ns.length

            if textView.shouldChangeText(in: targetRange, replacementString: replacement) {
                isProgrammaticUpdate = true
                defer { isProgrammaticUpdate = false }
                textView.textStorage?.replaceCharacters(in: targetRange, with: replacement)
                restyleTextStorage()
                textView.didChangeText()
                textView.undoManager?.setActionName(actionName)

                let newLength = (replacement as NSString).length
                if isFullReplace {
                    let clampedCaret = min(textView.selectedRange().location, newLength)
                    textView.setSelectedRange(NSRange(location: clampedCaret, length: 0))
                    if let savedScrollPoint {
                        textView.scroll(savedScrollPoint)
                    }
                } else {
                    textView.setSelectedRange(NSRange(location: targetRange.location, length: newLength))
                    textView.scrollRangeToVisible(NSRange(location: targetRange.location, length: newLength))
                }
                controller?.updateBody(textView.string, clearUndoTidyBanner: false)
                controller?.updateSelectionLength(textView.selectedRange().length)
            }
        }

        // MARK: - Formatting Toolbar Actions

        func applyFormatting(_ action: QuillFormattingAction) {
            guard let textView,
                  textView.isEditable,
                  liveSession == nil,
                  !(controller?.isDictating ?? false),
                  !(controller?.isTidyingMarkdown ?? false) else { return }
            textView.window?.makeFirstResponder(textView)

            switch action {
            case .bold:
                toggleInlineWrap(marker: "**", actionName: String(localized: "Bold", comment: "Undo action name for bold formatting in Quill."))
            case .italic:
                toggleInlineWrap(marker: "*", actionName: String(localized: "Italic", comment: "Undo action name for italic formatting in Quill."))
            case .strikethrough:
                toggleInlineWrap(marker: "~~", actionName: String(localized: "Strikethrough", comment: "Undo action name for strikethrough formatting in Quill."))
            case .inlineCode:
                toggleInlineWrap(marker: "`", actionName: String(localized: "Inline Code", comment: "Undo action name for inline code formatting in Quill."))
            case .codeBlock:
                insertOrWrapCodeBlock()
            case .headingCycle:
                cycleHeadingPrefix()
            case .bulletList:
                toggleLinePrefix(kind: .bullet)
            case .numberedList:
                toggleLinePrefix(kind: .numbered)
            case .checklist:
                toggleLinePrefix(kind: .checklist)
            case .blockquote:
                toggleLinePrefix(kind: .blockquote)
            case .divider:
                insertHorizontalRule()
            case .wikilink:
                insertOrTriggerWikilink()
            }
        }

        private func insertOrTriggerWikilink() {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()

            if sel.length > 0 {
                let selected = ns.substring(with: sel)
                let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSingleLine = !selected.contains("\n") && !selected.contains("\r")
                if isSingleLine && !trimmed.isEmpty {
                    if selected.hasPrefix("[[") && selected.hasSuffix("]]") && selected.count >= 4 {
                        let unwrapped = String(selected.dropFirst(2).dropLast(2))
                        replaceUndoably(
                            in: sel,
                            with: unwrapped,
                            actionName: String(localized: "Remove Note Link", comment: "Undo action name when unwrapping a wikilink in Quill."),
                            newSelection: NSRange(location: sel.location, length: (unwrapped as NSString).length)
                        )
                        return
                    }
                    let wrapped = "[[\(selected)]]"
                    let newCaret = sel.location + (wrapped as NSString).length
                    replaceUndoably(
                        in: sel,
                        with: wrapped,
                        actionName: String(localized: "Insert Note Link", comment: "Undo action name when wrapping selected text in a wikilink in Quill."),
                        newSelection: NSRange(location: newCaret, length: 0)
                    )
                    return
                }
            }

            let insertion = "[["
            let newCaret = sel.location + 2
            replaceUndoably(
                in: sel,
                with: insertion,
                actionName: String(localized: "Insert Note Link", comment: "Undo action name when opening a wikilink picker in Quill."),
                newSelection: NSRange(location: newCaret, length: 0)
            )
            updateWikilinkAutocompleteState()
        }

        private func toggleInlineWrap(marker: String, actionName: String) {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()
            let markerLen = (marker as NSString).length

            // Check if selection is already surrounded by `marker` (either inside or outside selection).
            if sel.length > 0 {
                let selected = ns.substring(with: sel)
                if selected.hasPrefix(marker), selected.hasSuffix(marker), selected.count >= marker.count * 2 {
                    let unwrapped = String(selected.dropFirst(marker.count).dropLast(marker.count))
                    replaceUndoably(in: sel, with: unwrapped, actionName: actionName, newSelection: NSRange(location: sel.location, length: (unwrapped as NSString).length))
                    return
                }
                if sel.location >= markerLen && NSMaxRange(sel) + markerLen <= ns.length {
                    let before = ns.substring(with: NSRange(location: sel.location - markerLen, length: markerLen))
                    let after = ns.substring(with: NSRange(location: NSMaxRange(sel), length: markerLen))
                    if before == marker && after == marker {
                        let expanded = NSRange(location: sel.location - markerLen, length: sel.length + markerLen * 2)
                        replaceUndoably(in: expanded, with: selected, actionName: actionName, newSelection: NSRange(location: expanded.location, length: sel.length))
                        return
                    }
                }
                let wrapped = marker + selected + marker
                replaceUndoably(in: sel, with: wrapped, actionName: actionName, newSelection: NSRange(location: sel.location + markerLen, length: sel.length))
            } else {
                let emptyPair = marker + marker
                replaceUndoably(in: sel, with: emptyPair, actionName: actionName, newSelection: NSRange(location: sel.location + markerLen, length: 0))
            }
        }

        private func insertOrWrapCodeBlock() {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()
            let selected = ns.substring(with: sel)
            let needsLeadingNewline = sel.location > 0 && ns.character(at: sel.location - 1) != 10
            let lead = needsLeadingNewline ? "\n" : ""
            let replacement = "\(lead)```\n\(selected)\n```\n"
            let caretOffset = (lead as NSString).length + 4 + (selected as NSString).length
            replaceUndoably(
                in: sel,
                with: replacement,
                actionName: String(localized: "Code Block", comment: "Undo action name for inserting a code block in Quill."),
                newSelection: NSRange(location: sel.location + caretOffset, length: 0)
            )
        }

        private func cycleHeadingPrefix() {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()
            let lineRange = ns.lineRange(for: sel)
            let block = ns.substring(with: lineRange)
            let hasTrailingNewline = block.hasSuffix("\n")
            let rawLines = block.components(separatedBy: "\n")
            let lines = hasTrailingNewline ? Array(rawLines.dropLast()) : rawLines

            let transformed = lines.map { line -> String in
                if line.hasPrefix("### ") { return String(line.dropFirst(4)) }
                if line.hasPrefix("## ") { return "### " + String(line.dropFirst(3)) }
                if line.hasPrefix("# ") { return "## " + String(line.dropFirst(2)) }
                if let range = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                    return String(line[range.upperBound...])
                }
                return "# " + line
            }

            let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
            let endLoc = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
            replaceUndoably(
                in: lineRange,
                with: replacement,
                actionName: String(localized: "Heading", comment: "Undo action name for cycling heading level in Quill."),
                newSelection: NSRange(location: endLoc, length: 0)
            )
        }

        private enum LinePrefixKind {
            case bullet, numbered, checklist, blockquote

            var actionName: String {
                switch self {
                case .bullet: String(localized: "Bullet List", comment: "Undo action name for toggling a bullet list in Quill.")
                case .numbered: String(localized: "Numbered List", comment: "Undo action name for toggling a numbered list in Quill.")
                case .checklist: String(localized: "Checklist", comment: "Undo action name for toggling a task checklist in Quill.")
                case .blockquote: String(localized: "Blockquote", comment: "Undo action name for toggling a blockquote in Quill.")
                }
            }
        }

        private func toggleLinePrefix(kind: LinePrefixKind) {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()
            let lineRange = ns.lineRange(for: sel)
            let block = ns.substring(with: lineRange)
            let hasTrailingNewline = block.hasSuffix("\n")
            let rawLines = block.components(separatedBy: "\n")
            let lines = hasTrailingNewline ? Array(rawLines.dropLast()) : rawLines

            let nonEmptyLines = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let allMatch: Bool = !nonEmptyLines.isEmpty && nonEmptyLines.allSatisfy { line in
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                switch kind {
                case .bullet:
                    return (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ")) && !trimmed.hasPrefix("- [ ] ") && !trimmed.hasPrefix("- [x] ") && !trimmed.hasPrefix("- [X] ")
                case .numbered:
                    return trimmed.range(of: #"^\d+\.\s"#, options: .regularExpression) != nil
                case .checklist:
                    return trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
                case .blockquote:
                    return trimmed.hasPrefix("> ")
                }
            }

            var numberIndex = 1
            let transformed = lines.map { line -> String in
                let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                let stripped = stripExistingListPrefix(String(line.dropFirst(indent.count)))
                if allMatch {
                    return indent + stripped
                }
                switch kind {
                case .bullet:
                    return "\(indent)- \(stripped)"
                case .numbered:
                    defer { numberIndex += 1 }
                    return "\(indent)\(numberIndex). \(stripped)"
                case .checklist:
                    return "\(indent)- [ ] \(stripped)"
                case .blockquote:
                    return "\(indent)> \(stripped)"
                }
            }

            let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
            let endLoc = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
            replaceUndoably(
                in: lineRange,
                with: replacement,
                actionName: kind.actionName,
                newSelection: NSRange(location: endLoc, length: 0)
            )
        }

        private func stripExistingListPrefix(_ text: String) -> String {
            let patterns = [
                #"^[-*+]\s+\[[ xX]\]\s+"#,
                #"^[-*+]\s+"#,
                #"^\d+\.\s+"#,
                #"^>\s?"#,
            ]
            for pattern in patterns {
                if let range = text.range(of: pattern, options: .regularExpression) {
                    return String(text[range.upperBound...])
                }
            }
            return text
        }

        private func insertHorizontalRule() {
            guard let textView else { return }
            let ns = textView.string as NSString
            let sel = textView.selectedRange()
            let needsLeadingNewline = sel.location > 0 && ns.character(at: sel.location - 1) != 10
            let insertion = (needsLeadingNewline ? "\n" : "") + "---\n"
            replaceUndoably(
                in: sel,
                with: insertion,
                actionName: String(localized: "Insert Divider", comment: "Undo action name for inserting a horizontal divider in Quill."),
                newSelection: NSRange(location: sel.location + (insertion as NSString).length, length: 0)
            )
        }

        private func replaceUndoably(
            in range: NSRange,
            with replacement: String,
            actionName: String,
            newSelection: NSRange
        ) {
            guard let textView else { return }
            if textView.shouldChangeText(in: range, replacementString: replacement) {
                isProgrammaticUpdate = true
                defer { isProgrammaticUpdate = false }
                textView.textStorage?.replaceCharacters(in: range, with: replacement)
                restyleTextStorage()
                textView.didChangeText()
                textView.undoManager?.setActionName(actionName)
                let maxLen = (textView.string as NSString).length
                let safeLoc = min(newSelection.location, maxLen)
                let safeLen = min(newSelection.length, max(0, maxLen - safeLoc))
                textView.setSelectedRange(NSRange(location: safeLoc, length: safeLen))
                textView.scrollRangeToVisible(NSRange(location: safeLoc, length: safeLen))
                controller?.updateBody(textView.string)
                controller?.updateSelectionLength(safeLen)
            }
        }

        // MARK: - Live Voice Dictation Insertion

        func beginLiveDictationSession() {
            guard let textView else { return }
            didAbandonLiveSession = false
            let ns = textView.string as NSString
            let hasFocus = textView.window?.firstResponder === textView
            let sel = hasFocus ? textView.selectedRange() : NSRange(location: ns.length, length: 0)
            let clampedLoc = min(max(0, sel.location), ns.length)
            let clampedLen = min(max(0, sel.length), max(0, ns.length - clampedLoc))
            let safeSel = NSRange(location: clampedLoc, length: clampedLen)
            let replacedText = clampedLen > 0 ? ns.substring(with: safeSel) : ""

            let leadingPrefix = Self.computeLeadingSpace(in: ns, beforeLocation: safeSel.location)
            liveSession = LiveDictationSession(
                anchorLocation: safeSel.location,
                leadingPrefix: leadingPrefix,
                savedSelectionRange: safeSel,
                savedReplacedText: replacedText,
                insertedUTF16Length: 0,
                hasRemovedSavedSelection: false,
                volatileRange: nil
            )
            textView.isEditable = false
            if !hasFocus {
                textView.setSelectedRange(safeSel)
                textView.scrollRangeToVisible(safeSel)
            }
        }

        func applyLiveDictationUpdate(_ update: LiveTranscriptUpdate) {
            guard let textView else { return }
            if liveSession == nil {
                guard !didAbandonLiveSession else { return }
                beginLiveDictationSession()
            }
            guard var session = liveSession else { return }

            let committed = update.committed.trimmingCharacters(in: .whitespacesAndNewlines)
            var volatile = update.volatile.trimmingCharacters(in: .whitespacesAndNewlines)
            if committed.isEmpty && volatile.isEmpty {
                volatile = update.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let joinedText: String
            let volatileUTF16Offset: Int
            let volatileUTF16Length: Int

            if !committed.isEmpty && !volatile.isEmpty {
                joinedText = committed + " " + volatile
                volatileUTF16Offset = (committed as NSString).length + 1
                volatileUTF16Length = (volatile as NSString).length
            } else if !committed.isEmpty {
                joinedText = committed
                volatileUTF16Offset = 0
                volatileUTF16Length = 0
            } else {
                joinedText = volatile
                volatileUTF16Offset = 0
                volatileUTF16Length = (volatile as NSString).length
            }

            let displayString = joinedText.isEmpty ? "" : (session.leadingPrefix + joinedText)
            let prefixLen = joinedText.isEmpty ? 0 : (session.leadingPrefix as NSString).length

            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }

            withoutUndoRegistration(on: textView) {
                let ns = textView.string as NSString
                let replaceRange: NSRange
                if !session.hasRemovedSavedSelection {
                    replaceRange = NSRange(
                        location: min(session.anchorLocation, ns.length),
                        length: min(session.savedSelectionRange.length, max(0, ns.length - min(session.anchorLocation, ns.length)))
                    )
                    session.hasRemovedSavedSelection = true
                } else {
                    let start = min(session.anchorLocation, ns.length)
                    let len = min(session.insertedUTF16Length, max(0, ns.length - start))
                    replaceRange = NSRange(location: start, length: len)
                }

                textView.textStorage?.replaceCharacters(in: replaceRange, with: displayString)
                let newInsertedLen = (displayString as NSString).length
                session.insertedUTF16Length = newInsertedLen
                if volatileUTF16Length > 0 {
                    session.volatileRange = NSRange(
                        location: replaceRange.location + prefixLen + volatileUTF16Offset,
                        length: volatileUTF16Length
                    )
                } else {
                    session.volatileRange = nil
                }
                liveSession = session

                restyleTextStorage()

                let caretLoc = min(replaceRange.location + newInsertedLen, (textView.string as NSString).length)
                textView.setSelectedRange(NSRange(location: caretLoc, length: 0))
                textView.scrollRangeToVisible(NSRange(location: caretLoc, length: 0))
            }
        }

        func commitLiveDictation(_ finalText: String) -> NSRange? {
            guard let textView else { return nil }
            didAbandonLiveSession = false
            textView.isEditable = true
            let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)

            guard let session = liveSession else {
                guard !trimmed.isEmpty else {
                    restoreInputContextAfterUnlock(in: textView)
                    return nil
                }
                let ns = textView.string as NSString
                let sel = textView.selectedRange()
                let prefix = Self.computeLeadingSpace(in: ns, beforeLocation: sel.location)
                let insertion = prefix + trimmed
                let insertedTextRange = NSRange(
                    location: sel.location + (prefix as NSString).length,
                    length: (trimmed as NSString).length
                )
                replaceUndoably(
                    in: sel,
                    with: insertion,
                    actionName: String(localized: "Dictate", comment: "Undo action name for voice dictation inserted into a Quill note."),
                    newSelection: NSRange(location: sel.location + (insertion as NSString).length, length: 0)
                )
                restoreInputContextAfterUnlock(in: textView)
                return insertedTextRange
            }

            // First restore the pre-dictation buffer without recording undo, so the final commit
            // becomes a single clean atomic Undo action.
            restorePreDictationBuffer(in: textView, session: session)
            liveSession = nil

            guard !trimmed.isEmpty else {
                restyleTextStorage()
                restoreInputContextAfterUnlock(in: textView)
                return nil
            }

            let ns = textView.string as NSString
            let safeLoc = min(session.savedSelectionRange.location, ns.length)
            let safeLen = min(session.savedSelectionRange.length, max(0, ns.length - safeLoc))
            let targetRange = NSRange(location: safeLoc, length: safeLen)
            let insertion = session.leadingPrefix + trimmed
            let textRange = NSRange(
                location: safeLoc + (session.leadingPrefix as NSString).length,
                length: (trimmed as NSString).length
            )

            replaceUndoably(
                in: targetRange,
                with: insertion,
                actionName: String(localized: "Dictate", comment: "Undo action name for voice dictation inserted into a Quill note."),
                newSelection: NSRange(location: safeLoc + (insertion as NSString).length, length: 0)
            )
            restoreInputContextAfterUnlock(in: textView)
            return textRange
        }

        func cancelLiveDictation() {
            didAbandonLiveSession = false
            guard let textView else {
                liveSession = nil
                return
            }
            textView.isEditable = true
            guard let session = liveSession else {
                restoreInputContextAfterUnlock(in: textView)
                return
            }
            restorePreDictationBuffer(in: textView, session: session)
            liveSession = nil
            restyleTextStorage()
            controller?.updateSelectionLength(textView.selectedRange().length)
            restoreInputContextAfterUnlock(in: textView)
        }

        private func restorePreDictationBuffer(in textView: QuillMarkdownTextView, session: LiveDictationSession) {
            guard session.hasRemovedSavedSelection else { return }
            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }
            withoutUndoRegistration(on: textView) {
                let ns = textView.string as NSString
                let start = min(session.anchorLocation, ns.length)
                let len = min(session.insertedUTF16Length, max(0, ns.length - start))
                textView.textStorage?.replaceCharacters(in: NSRange(location: start, length: len), with: session.savedReplacedText)
                let restoredMax = (textView.string as NSString).length
                let selLoc = min(session.savedSelectionRange.location, restoredMax)
                let selLen = min(session.savedSelectionRange.length, max(0, restoredMax - selLoc))
                textView.setSelectedRange(NSRange(location: selLoc, length: selLen))
            }
        }

        private static func computeLeadingSpace(in text: NSString, beforeLocation location: Int) -> String {
            guard location > 0, location <= text.length else { return "" }
            let codeUnit = text.character(at: location - 1)
            guard let scalar = UnicodeScalar(codeUnit) else { return " " }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return ""
            }
            let noSpaceAfter: Set<UnicodeScalar> = ["(", "[", "{", "\"", "'", "“", "‘", "/", "-"]
            if noSpaceAfter.contains(scalar) {
                return ""
            }
            return " "
        }
    }
}
