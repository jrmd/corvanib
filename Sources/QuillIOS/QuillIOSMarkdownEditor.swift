import CorvanibCore
import SwiftUI
import UIKit

// MARK: - Custom Text Attributes

private extension NSAttributedString.Key {
    static let quillCodeBlock = NSAttributedString.Key("com.corvanib.quill.ios.codeBlock")
    static let quillBlockquote = NSAttributedString.Key("com.corvanib.quill.ios.blockquote")
    static let quillHorizontalRule = NSAttributedString.Key("com.corvanib.quill.ios.horizontalRule")
    static let quillCheckboxRange = NSAttributedString.Key("com.corvanib.quill.ios.checkboxRange")
    static let quillWikilinkTarget = NSAttributedString.Key("com.corvanib.quill.ios.wikilinkTarget")
    static let quillWikilinkRange = NSAttributedString.Key("com.corvanib.quill.ios.wikilinkRange")
    static let quillWikilinkResolved = NSAttributedString.Key("com.corvanib.quill.ios.wikilinkResolved")
}

// MARK: - Adaptive Editor Palette

private enum QuillIOSEditorPalette {
    static func adaptive(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }

    static let bodyText = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 1),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    static let secondaryText = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.62),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.62)
    )
    static let completedTaskText = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.48),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.48)
    )
    static let syntaxMuted = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.32),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.32)
    )
    static let placeholder = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.30),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.32)
    )
    static let accent = adaptive(
        light: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 1),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 1)
    )
    static let listMarker = adaptive(
        light: UIColor(red: 0.110, green: 0.106, blue: 0.129, alpha: 0.65),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.65)
    )
    static let volatileText = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.58),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.58)
    )
    static let inlineCodeBackground = adaptive(
        light: UIColor.black.withAlphaComponent(0.06),
        dark: UIColor.white.withAlphaComponent(0.085)
    )
    static let codeBlockFill = adaptive(
        light: UIColor.black.withAlphaComponent(0.045),
        dark: UIColor.white.withAlphaComponent(0.065)
    )
    static let codeBlockStroke = adaptive(
        light: UIColor.black.withAlphaComponent(0.085),
        dark: UIColor.white.withAlphaComponent(0.10)
    )
    static let quoteBar = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.28),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.28)
    )
    static let dividerRule = adaptive(
        light: UIColor.black.withAlphaComponent(0.15),
        dark: UIColor.white.withAlphaComponent(0.18)
    )
    static let wikilinkResolvedFill = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.10),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.10)
    )
    static let wikilinkResolvedStroke = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.18),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.20)
    )
    static let wikilinkResolvedUnderline = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.48),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.50)
    )
    static let wikilinkUnresolvedText = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.56),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.56)
    )
    static let wikilinkUnresolvedFill = adaptive(
        light: UIColor.black.withAlphaComponent(0.045),
        dark: UIColor.white.withAlphaComponent(0.055)
    )
    static let wikilinkUnresolvedStroke = adaptive(
        light: UIColor.black.withAlphaComponent(0.10),
        dark: UIColor.white.withAlphaComponent(0.11)
    )
    static let wikilinkUnresolvedUnderline = adaptive(
        light: UIColor(red: 0.086, green: 0.086, blue: 0.102, alpha: 0.34),
        dark: UIColor(red: 0.949, green: 0.933, blue: 0.914, alpha: 0.34)
    )
}

// MARK: - Inline Rich WYSIWYG Markdown Styler

@MainActor
private enum QuillIOSMarkdownStyler {
    static let bodyFontSize: CGFloat = 16.0

    static let baseBodyFont: UIFont = .systemFont(ofSize: bodyFontSize, weight: .regular)

    static let baseParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        // Use `lineSpacing` rather than `lineHeightMultiple` so TextKit 1 does not add
        // extra leading above line 1 (which shifts typed text below the placeholder and
        // stretches the caret well above the glyphs).
        style.lineSpacing = 6.5
        style.paragraphSpacing = 6
        return style
    }()

    static let baseTypingAttributes: [NSAttributedString.Key: Any] = [
        .font: baseBodyFont,
        .foregroundColor: QuillIOSEditorPalette.bodyText,
        .paragraphStyle: baseParagraphStyle,
        .kern: 0.0,
    ]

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
    private static let linkRegex = try! NSRegularExpression(pattern: "(\\[)([^\\]\\n]+)(\\]\\([^\\)\\n]+\\))")

    static func style(
        textStorage: NSTextStorage,
        volatileRange: NSRange? = nil,
        resolveWikilink: (String) -> Bool = { _ in false }
    ) {
        let fullText = textStorage.string as NSString
        let fullRange = NSRange(location: 0, length: fullText.length)
        guard fullRange.length > 0 else { return }

        textStorage.beginEditing()
        defer { textStorage.endEditing() }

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
                codePara.lineSpacing = 4.5
                codePara.paragraphSpacing = 2
                codePara.firstLineHeadIndent = 14
                codePara.headIndent = 14
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: QuillIOSEditorPalette.syntaxMuted,
                    .paragraphStyle: codePara,
                    .quillCodeBlock: true,
                ], range: lineRangeWithNewline)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            if inCodeBlock {
                let codePara = NSMutableParagraphStyle()
                codePara.lineSpacing = 4.5
                codePara.paragraphSpacing = 1.5
                codePara.firstLineHeadIndent = 14
                codePara.headIndent = 14
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                    .foregroundColor: QuillIOSEditorPalette.bodyText,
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
                rulePara.lineSpacing = 3
                rulePara.paragraphSpacingBefore = 6
                rulePara.paragraphSpacing = 6
                textStorage.addAttributes([
                    .foregroundColor: QuillIOSEditorPalette.syntaxMuted.withAlphaComponent(0.22),
                    .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .paragraphStyle: rulePara,
                    .quillHorizontalRule: true,
                ], range: lineRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Headings (# .. ######)
            if let match = headingRegex.firstMatch(in: lineString, range: localFull) {
                let hashesRange = match.range(at: 1)
                let spaceRange = match.range(at: 2)
                let textRange = match.range(at: 3)
                let level = hashesRange.length

                let (size, weight, tracking, beforeSpacing, afterSpacing): (CGFloat, UIFont.Weight, CGFloat, CGFloat, CGFloat) = switch level {
                case 1: (24, .bold, -0.45, 10, 6)
                case 2: (20, .semibold, -0.30, 8, 4)
                case 3: (17.5, .semibold, -0.15, 6, 3)
                default: (16, .semibold, -0.05, 4, 2)
                }

                let headingFont = UIFont.systemFont(ofSize: size, weight: weight)
                let markerFont = UIFont.systemFont(ofSize: max(13, size * 0.72), weight: .medium)
                let headingPara = NSMutableParagraphStyle()
                headingPara.lineSpacing = 4.5
                headingPara.paragraphSpacingBefore = lineStart == 0 ? 2 : beforeSpacing
                headingPara.paragraphSpacing = afterSpacing

                let markerGlobal = NSRange(location: lineStart + hashesRange.location, length: hashesRange.length + spaceRange.length)

                textStorage.addAttributes([
                    .paragraphStyle: headingPara,
                    .font: headingFont,
                    .kern: tracking,
                    .foregroundColor: QuillIOSEditorPalette.bodyText,
                ], range: lineRange)

                textStorage.addAttributes([
                    .font: markerFont,
                    .foregroundColor: QuillIOSEditorPalette.syntaxMuted,
                    .kern: 0.0,
                ], range: markerGlobal)

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: headingFont, subrange: textRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Blockquote
            if let match = blockquoteRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let quotePara = NSMutableParagraphStyle()
                quotePara.lineSpacing = 6.5
                quotePara.paragraphSpacing = 4
                quotePara.firstLineHeadIndent = 16
                quotePara.headIndent = 16

                let italicFont = fontWithTraits(.traitItalic, from: baseBodyFont)
                textStorage.addAttributes([
                    .paragraphStyle: quotePara,
                    .font: italicFont,
                    .foregroundColor: QuillIOSEditorPalette.secondaryText,
                    .quillBlockquote: true,
                ], range: lineRangeWithNewline)

                let markerGlobal = NSRange(location: lineStart + markerRange.location, length: markerRange.length)
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: QuillIOSEditorPalette.syntaxMuted,
                ], range: markerGlobal)

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: italicFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Checklist (- [ ] / - [x])
            if let match = checklistRegex.firstMatch(in: lineString, range: localFull) {
                let dashRange = match.range(at: 1)
                let boxRange = match.range(at: 2)
                let stateRange = match.range(at: 3)
                let trailingSpaceRange = match.range(at: 4)
                let contentRange = match.range(at: 5)

                let isChecked = (lineString as NSString).substring(with: stateRange).lowercased() == "x"
                let indentCount = lineString.prefix { $0 == " " || $0 == "\t" }.count
                let extraIndent = CGFloat(indentCount) * 7

                let listPara = NSMutableParagraphStyle()
                listPara.lineSpacing = 6.5
                listPara.paragraphSpacing = 4
                listPara.firstLineHeadIndent = 4 + extraIndent
                listPara.headIndent = 30 + extraIndent

                let dashGlobal = NSRange(location: lineStart + dashRange.location, length: dashRange.length)
                let boxGlobal = NSRange(location: lineStart + boxRange.location, length: boxRange.length)
                let hitGlobal = NSRange(
                    location: lineStart + dashRange.location,
                    length: dashRange.length + boxRange.length + trailingSpaceRange.length
                )
                let contentGlobal = NSRange(location: lineStart + contentRange.location, length: contentRange.length)

                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                    .foregroundColor: QuillIOSEditorPalette.syntaxMuted,
                ], range: dashGlobal)
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 14.5, weight: .semibold),
                    .foregroundColor: isChecked ? QuillIOSEditorPalette.accent : QuillIOSEditorPalette.secondaryText,
                ], range: boxGlobal)
                textStorage.addAttribute(.quillCheckboxRange, value: NSValue(range: boxGlobal), range: hitGlobal)

                if isChecked && contentGlobal.length > 0 {
                    textStorage.addAttributes([
                        .foregroundColor: QuillIOSEditorPalette.completedTaskText,
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .strikethroughColor: QuillIOSEditorPalette.completedTaskText,
                    ], range: contentGlobal)
                }

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Bullet list
            if let match = bulletListRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let indentCount = lineString.prefix { $0 == " " || $0 == "\t" }.count
                let extraIndent = CGFloat(indentCount) * 7

                let listPara = NSMutableParagraphStyle()
                listPara.lineSpacing = 6.5
                listPara.paragraphSpacing = 4
                listPara.firstLineHeadIndent = 4 + extraIndent
                listPara.headIndent = 20 + extraIndent

                let markerGlobal = NSRange(location: lineStart + markerRange.location, length: markerRange.length)
                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)
                textStorage.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .semibold),
                    .foregroundColor: QuillIOSEditorPalette.listMarker,
                ], range: markerGlobal)

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            // Numbered list
            if let match = numberedListRegex.firstMatch(in: lineString, range: localFull) {
                let markerRange = match.range(at: 1)
                let contentRange = match.range(at: 2)
                let indentCount = lineString.prefix { $0 == " " || $0 == "\t" }.count
                let extraIndent = CGFloat(indentCount) * 7

                let listPara = NSMutableParagraphStyle()
                listPara.lineSpacing = 6.5
                listPara.paragraphSpacing = 4
                listPara.firstLineHeadIndent = 4 + extraIndent
                listPara.headIndent = 24 + extraIndent

                let markerGlobal = NSRange(location: lineStart + markerRange.location, length: markerRange.length)
                textStorage.addAttributes([.paragraphStyle: listPara], range: lineRange)
                textStorage.addAttributes([
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                    .foregroundColor: QuillIOSEditorPalette.listMarker,
                ], range: markerGlobal)

                styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: contentRange)
                lineStart = NSMaxRange(lineRangeWithNewline)
                continue
            }

            styleInlineSpans(in: textStorage, text: lineString, lineOffset: lineStart, baseFont: baseBodyFont, subrange: localFull)
            lineStart = NSMaxRange(lineRangeWithNewline)
        }

        // Wikilinks across non-code spans
        styleWikilinks(in: textStorage, resolveWikilink: resolveWikilink)

        // Live streaming volatile tail
        if let volatileRange,
           volatileRange.location != NSNotFound,
           volatileRange.length > 0,
           NSMaxRange(volatileRange) <= fullText.length {
            let volatileFont = fontWithTraits(.traitItalic, from: baseBodyFont)
            textStorage.addAttributes([
                .foregroundColor: QuillIOSEditorPalette.volatileText,
                .font: volatileFont,
            ], range: volatileRange)
        }
    }

    private static func styleWikilinks(
        in storage: NSTextStorage,
        resolveWikilink: (String) -> Bool
    ) {
        guard storage.string.contains("[[") else { return }
        let links = NoteLinkParser.extractLinks(in: storage.string)
        guard !links.isEmpty else { return }
        let fullNS = storage.string as NSString

        for link in links {
            let globalRange = link.utf16Range
            guard globalRange.location != NSNotFound,
                  globalRange.length >= 4,
                  NSMaxRange(globalRange) <= fullNS.length else { continue }

            let isResolved = resolveWikilink(link.target)
            let baseFont = (storage.attribute(.font, at: globalRange.location, effectiveRange: nil) as? UIFont) ?? baseBodyFont
            let displayFont = fontWithTraits(.traitBold, from: baseFont)
            let syntaxFont = UIFont.systemFont(ofSize: max(11.5, baseFont.pointSize * 0.78), weight: .regular)

            let openBracketRange = NSRange(location: globalRange.location, length: 2)
            let closeBracketRange = NSRange(location: NSMaxRange(globalRange) - 2, length: 2)
            let innerRange = NSRange(location: globalRange.location + 2, length: globalRange.length - 4)
            let innerString = fullNS.substring(with: innerRange) as NSString
            let pipeIndex = innerString.range(of: "|")

            let pillTextColor = isResolved ? QuillIOSEditorPalette.accent : QuillIOSEditorPalette.wikilinkUnresolvedText
            let underlineColor = isResolved ? QuillIOSEditorPalette.wikilinkResolvedUnderline : QuillIOSEditorPalette.wikilinkUnresolvedUnderline
            let underlineStyle: Int = isResolved
                ? NSUnderlineStyle.single.rawValue
                : (NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue)

            storage.addAttributes([
                .quillWikilinkTarget: link.target,
                .quillWikilinkRange: NSValue(range: globalRange),
                .quillWikilinkResolved: isResolved,
            ], range: globalRange)

            let syntaxColor = QuillIOSEditorPalette.syntaxMuted

            storage.addAttributes([.font: syntaxFont, .foregroundColor: syntaxColor], range: openBracketRange)
            storage.addAttributes([.font: syntaxFont, .foregroundColor: syntaxColor], range: closeBracketRange)

            if pipeIndex.location != NSNotFound {
                let targetAndPipeRange = NSRange(location: innerRange.location, length: pipeIndex.location + 1)
                let aliasRange = NSRange(
                    location: innerRange.location + pipeIndex.location + 1,
                    length: max(0, innerRange.length - (pipeIndex.location + 1))
                )
                storage.addAttributes([.font: syntaxFont, .foregroundColor: syntaxColor], range: targetAndPipeRange)
                if aliasRange.length > 0 {
                    storage.addAttributes([
                        .font: displayFont,
                        .foregroundColor: pillTextColor,
                        .underlineStyle: underlineStyle,
                        .underlineColor: underlineColor,
                    ], range: aliasRange)
                }
            } else if innerRange.length > 0 {
                storage.addAttributes([
                    .font: displayFont,
                    .foregroundColor: pillTextColor,
                    .underlineStyle: underlineStyle,
                    .underlineColor: underlineColor,
                ], range: innerRange)
            }
        }
    }

    private static func styleInlineSpans(
        in storage: NSTextStorage,
        text: String,
        lineOffset: Int,
        baseFont: UIFont,
        subrange: NSRange
    ) {
        guard subrange.length > 0 else { return }

        var hasBacktick = false
        var hasAsterisk = false
        var hasUnderscore = false
        var hasTilde = false
        var hasBracket = false
        for b in text.utf8 {
            switch b {
            case 0x60: hasBacktick = true
            case 0x2A: hasAsterisk = true
            case 0x5F: hasUnderscore = true
            case 0x7E: hasTilde = true
            case 0x5B: hasBracket = true
            default: break
            }
        }
        guard hasBacktick || hasAsterisk || hasUnderscore || hasTilde || hasBracket else { return }

        var codeRanges: [NSRange] = []
        if hasBacktick {
            let codeMatches = inlineCodeRegex.matches(in: text, range: subrange)
            if !codeMatches.isEmpty {
                let codeFont = cachedMonoFont(size: max(13, baseFont.pointSize - 1.5))
                for match in codeMatches {
                    let full = match.range
                    let openTick = match.range(at: 1)
                    let codeContent = match.range(at: 2)
                    let closeTick = match.range(at: 3)
                    codeRanges.append(full)

                    let openGlobal = NSRange(location: lineOffset + openTick.location, length: openTick.length)
                    let contentGlobal = NSRange(location: lineOffset + codeContent.location, length: codeContent.length)
                    let closeGlobal = NSRange(location: lineOffset + closeTick.location, length: closeTick.length)
                    let fullGlobal = NSRange(location: lineOffset + full.location, length: full.length)

                    storage.addAttributes([.backgroundColor: QuillIOSEditorPalette.inlineCodeBackground], range: fullGlobal)
                    storage.addAttributes([.font: codeFont, .foregroundColor: QuillIOSEditorPalette.syntaxMuted], range: openGlobal)
                    storage.addAttributes([.font: codeFont, .foregroundColor: QuillIOSEditorPalette.bodyText], range: contentGlobal)
                    storage.addAttributes([.font: codeFont, .foregroundColor: QuillIOSEditorPalette.syntaxMuted], range: closeGlobal)
                }
            }
        }

        func overlapsCode(_ range: NSRange) -> Bool {
            !codeRanges.isEmpty && codeRanges.contains { NSIntersectionRange($0, range).length > 0 }
        }

        if hasAsterisk {
            let matches = boldItalicRegex.matches(in: text, range: subrange)
            if !matches.isEmpty {
                let boldItalicFont = fontWithTraits([.traitBold, .traitItalic], from: baseFont)
                for match in matches where !overlapsCode(match.range) {
                    applyDelimitedStyle(in: storage, lineOffset: lineOffset, match: match, contentFont: boldItalicFont)
                }
            }
        }

        if hasAsterisk || hasUnderscore {
            var cachedBold: UIFont?
            if hasAsterisk {
                for match in boldAsteriskRegex.matches(in: text, range: subrange) where !overlapsCode(match.range) {
                    let font = cachedBold ?? { let f = fontWithTraits(.traitBold, from: baseFont); cachedBold = f; return f }()
                    applyDelimitedStyle(in: storage, lineOffset: lineOffset, match: match, contentFont: font)
                }
            }
            if hasUnderscore {
                for match in boldUnderscoreRegex.matches(in: text, range: subrange) where !overlapsCode(match.range) {
                    let font = cachedBold ?? { let f = fontWithTraits(.traitBold, from: baseFont); cachedBold = f; return f }()
                    applyDelimitedStyle(in: storage, lineOffset: lineOffset, match: match, contentFont: font)
                }
            }
        }

        if hasAsterisk || hasUnderscore {
            var cachedItalic: UIFont?
            if hasAsterisk {
                for match in italicAsteriskRegex.matches(in: text, range: subrange) where !overlapsCode(match.range) {
                    let font = cachedItalic ?? { let f = fontWithTraits(.traitItalic, from: baseFont); cachedItalic = f; return f }()
                    applyDelimitedStyle(in: storage, lineOffset: lineOffset, match: match, contentFont: font)
                }
            }
            if hasUnderscore {
                for match in italicUnderscoreRegex.matches(in: text, range: subrange) where !overlapsCode(match.range) {
                    let font = cachedItalic ?? { let f = fontWithTraits(.traitItalic, from: baseFont); cachedItalic = f; return f }()
                    applyDelimitedStyle(in: storage, lineOffset: lineOffset, match: match, contentFont: font)
                }
            }
        }

        if hasTilde {
            for match in strikethroughRegex.matches(in: text, range: subrange) where !overlapsCode(match.range) {
                let openGlobal = NSRange(location: lineOffset + match.range(at: 1).location, length: match.range(at: 1).length)
                let contentGlobal = NSRange(location: lineOffset + match.range(at: 2).location, length: match.range(at: 2).length)
                let closeGlobal = NSRange(location: lineOffset + match.range(at: 3).location, length: match.range(at: 3).length)
                storage.addAttribute(.foregroundColor, value: QuillIOSEditorPalette.syntaxMuted, range: openGlobal)
                storage.addAttribute(.foregroundColor, value: QuillIOSEditorPalette.syntaxMuted, range: closeGlobal)
                storage.addAttributes([
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: QuillIOSEditorPalette.secondaryText,
                ], range: contentGlobal)
            }
        }

        if hasBracket {
            let linkMatches = linkRegex.matches(in: text, range: subrange)
            if !linkMatches.isEmpty {
                let urlFont = UIFont.systemFont(ofSize: max(12, baseFont.pointSize - 2), weight: .regular)
                for match in linkMatches where !overlapsCode(match.range) {
                    let openGlobal = NSRange(location: lineOffset + match.range(at: 1).location, length: match.range(at: 1).length)
                    let labelGlobal = NSRange(location: lineOffset + match.range(at: 2).location, length: match.range(at: 2).length)
                    let urlGlobal = NSRange(location: lineOffset + match.range(at: 3).location, length: match.range(at: 3).length)
                    storage.addAttribute(.foregroundColor, value: QuillIOSEditorPalette.syntaxMuted, range: openGlobal)
                    storage.addAttributes([
                        .foregroundColor: QuillIOSEditorPalette.accent,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: QuillIOSEditorPalette.wikilinkResolvedUnderline,
                    ], range: labelGlobal)
                    storage.addAttributes([
                        .foregroundColor: QuillIOSEditorPalette.syntaxMuted,
                        .font: urlFont,
                    ], range: urlGlobal)
                }
            }
        }
    }

    private static var monoFontCache: [Int: UIFont] = [:]
    private static func cachedMonoFont(size: CGFloat) -> UIFont {
        let key = Int((size * 10).rounded())
        if let cached = monoFontCache[key] { return cached }
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        monoFontCache[key] = font
        return font
    }

    private struct TraitFontKey: Hashable {
        let name: String
        let sizeTenths: Int
        let traitsRaw: UInt32
    }

    private static var traitFontCache: [TraitFontKey: UIFont] = [:]

    private static func applyDelimitedStyle(
        in storage: NSTextStorage,
        lineOffset: Int,
        match: NSTextCheckingResult,
        contentFont: UIFont
    ) {
        let openGlobal = NSRange(location: lineOffset + match.range(at: 1).location, length: match.range(at: 1).length)
        let contentGlobal = NSRange(location: lineOffset + match.range(at: 2).location, length: match.range(at: 2).length)
        let closeGlobal = NSRange(location: lineOffset + match.range(at: 3).location, length: match.range(at: 3).length)
        storage.addAttribute(.foregroundColor, value: QuillIOSEditorPalette.syntaxMuted, range: openGlobal)
        storage.addAttribute(.foregroundColor, value: QuillIOSEditorPalette.syntaxMuted, range: closeGlobal)
        storage.addAttribute(.font, value: contentFont, range: contentGlobal)
    }

    private static func fontWithTraits(_ traits: UIFontDescriptor.SymbolicTraits, from base: UIFont) -> UIFont {
        let key = TraitFontKey(name: base.fontName, sizeTenths: Int((base.pointSize * 10).rounded()), traitsRaw: traits.rawValue)
        if let cached = traitFontCache[key] { return cached }
        let combined = base.fontDescriptor.symbolicTraits.union(traits)
        let resolved: UIFont
        if let descriptor = base.fontDescriptor.withSymbolicTraits(combined) {
            resolved = UIFont(descriptor: descriptor, size: base.pointSize)
        } else {
            resolved = base
        }
        traitFontCache[key] = resolved
        return resolved
    }
}

// MARK: - Custom Layout Manager for Code Blocks, Blockquotes, Rules & Wikilink Pills

private final class QuillIOSLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage,
              let container = textContainers.first,
              let ctx = UIGraphicsGetCurrentContext() else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        let containerWidth = container.size.width

        // 1. Code block rounded cards
        storage.enumerateAttribute(.quillCodeBlock, in: charRange, options: []) { value, range, _ in
            guard (value as? Bool) == true else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var blockRect = CGRect.null
            enumerateLineFragments(forGlyphRange: gRange) { rect, _, _, _, _ in
                blockRect = blockRect.union(rect)
            }
            guard !blockRect.isNull else { return }
            let cardRect = CGRect(
                x: origin.x + 2,
                y: origin.y + blockRect.minY - 2,
                width: max(40, containerWidth - 4),
                height: blockRect.height + 4
            )
            let path = UIBezierPath(roundedRect: cardRect, cornerRadius: 8)
            ctx.saveGState()
            QuillIOSEditorPalette.codeBlockFill.setFill()
            path.fill()
            QuillIOSEditorPalette.codeBlockStroke.setStroke()
            path.lineWidth = 0.8
            path.stroke()
            ctx.restoreGState()
        }

        // 2. Blockquote neutral ink/bone hairline bar
        storage.enumerateAttribute(.quillBlockquote, in: charRange, options: []) { value, range, _ in
            guard (value as? Bool) == true else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: gRange) { rect, _, _, _, _ in
                let barRect = CGRect(
                    x: origin.x + 4,
                    y: origin.y + rect.minY + 2,
                    width: 3,
                    height: max(4, rect.height - 4)
                )
                let barPath = UIBezierPath(roundedRect: barRect, cornerRadius: 1.5)
                QuillIOSEditorPalette.quoteBar.setFill()
                barPath.fill()
            }
        }

        // 3. Horizontal rule
        storage.enumerateAttribute(.quillHorizontalRule, in: charRange, options: []) { value, range, _ in
            guard (value as? Bool) == true else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: gRange) { rect, _, _, _, _ in
                let y = origin.y + rect.midY
                let lineRect = CGRect(x: origin.x + 4, y: y, width: max(40, containerWidth - 8), height: 1)
                QuillIOSEditorPalette.dividerRule.setFill()
                UIRectFill(lineRect)
            }
        }

        // 4. Wikilink resolved / subtle unresolved pills
        storage.enumerateAttribute(.quillWikilinkTarget, in: charRange, options: []) { value, range, _ in
            guard value is String else { return }
            let isResolved = (storage.attribute(.quillWikilinkResolved, at: range.location, effectiveRange: nil) as? Bool) ?? false
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let fillColor = isResolved ? QuillIOSEditorPalette.wikilinkResolvedFill : QuillIOSEditorPalette.wikilinkUnresolvedFill
            let strokeColor = isResolved ? QuillIOSEditorPalette.wikilinkResolvedStroke : QuillIOSEditorPalette.wikilinkUnresolvedStroke

            enumerateEnclosingRects(forGlyphRange: gRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                let pillRect = CGRect(
                    x: origin.x + rect.minX - 3,
                    y: origin.y + rect.minY + 0.5,
                    width: rect.width + 6,
                    height: max(16, rect.height - 1)
                )
                let path = UIBezierPath(roundedRect: pillRect, cornerRadius: 6)
                ctx.saveGState()
                fillColor.setFill()
                path.fill()
                strokeColor.setStroke()
                path.lineWidth = 0.75
                path.stroke()
                ctx.restoreGState()
            }
        }
    }
}

// MARK: - Custom Interactive UITextView

private final class QuillIOSMarkdownTextView: UITextView, UIGestureRecognizerDelegate {
    var onWikilinkTap: ((String) -> Void)?
    var onCheckboxToggle: ((NSRange) -> Void)?

    private let placeholderLabel = UILabel()
    private lazy var interactiveTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleInteractiveTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = true
        return tap
    }()

    static func makeTextKit1TextView() -> QuillIOSMarkdownTextView {
        let storage = NSTextStorage()
        let layoutManager = QuillIOSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        return QuillIOSMarkdownTextView(frame: .zero, textContainer: container)
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .clear
        tintColor = QuillIOSEditorPalette.accent
        font = QuillIOSMarkdownStyler.baseBodyFont
        typingAttributes = QuillIOSMarkdownStyler.baseTypingAttributes
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        autocapitalizationType = .sentences
        autocorrectionType = .yes
        smartQuotesType = .no
        smartDashesType = .no
        textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 96, right: 16)
        textContainer.lineFragmentPadding = 4

        placeholderLabel.attributedText = NSAttributedString(
            string: "Start writing, or tap the mic to dictate…",
            attributes: [
                .font: QuillIOSMarkdownStyler.baseBodyFont,
                .foregroundColor: QuillIOSEditorPalette.placeholder,
                .paragraphStyle: QuillIOSMarkdownStyler.baseParagraphStyle,
                .kern: 0.0,
            ]
        )
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: textContainerInset.top),
            placeholderLabel.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: textContainerInset.left + textContainer.lineFragmentPadding),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor, constant: -(textContainerInset.right + textContainer.lineFragmentPadding)),
        ])

        addGestureRecognizer(interactiveTapRecognizer)
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        var rect = super.caretRect(for: position)
        guard !rect.isNull, !rect.isInfinite else { return rect }

        let baseFont = QuillIOSMarkdownStyler.baseBodyFont
        let topInset = textContainerInset.top
        let storageLength = textStorage.length

        // 1. Empty document: align caret directly to topInset and base body font height.
        guard storageLength > 0 else {
            rect.origin.y = topInset - 1
            rect.size.height = ceil(baseFont.lineHeight) + 2
            return rect
        }

        let charOffset = offset(from: beginningOfDocument, to: position)
        guard charOffset >= 0, charOffset <= storageLength else { return rect }
        let nsText = textStorage.string as NSString

        // 2. Trailing empty line after a final newline (extraLineFragment):
        // TextKit 1 inherits the previous paragraph's `paragraphSpacingBefore` (e.g. from a heading)
        // onto `extraLineFragmentRect` and shifts `extraLineFragmentUsedRect.minY` down by it,
        // even though newly typed body text will render at `extraLineFragmentRect.minY`.
        if charOffset == storageLength && nsText.character(at: storageLength - 1) == 0x0A {
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: max(0, storageLength - 1), length: 1))
            let extraRect = layoutManager.extraLineFragmentRect
            if extraRect.height > 0 {
                rect.origin.y = topInset + extraRect.minY - 1
                rect.size.height = ceil(baseFont.lineHeight) + 2
            }
            return rect
        }

        // 3. Any position inside existing text:
        // Scope layout strictly around the caret rather than forcing synchronous full-document layout.
        let localStart = max(0, min(charOffset - 1, storageLength - 1))
        let localLen = min(storageLength - localStart, 2)
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: localStart, length: max(1, localLen)))
        let totalGlyphs = layoutManager.numberOfGlyphs
        guard totalGlyphs > 0 else { return rect }

        let candidateGlyph: Int
        if charOffset == 0 {
            candidateGlyph = 0
        } else if charOffset >= storageLength {
            candidateGlyph = min(layoutManager.glyphIndexForCharacter(at: storageLength - 1), totalGlyphs - 1)
        } else {
            let prevChar = nsText.character(at: charOffset - 1)
            let nextGlyph = min(layoutManager.glyphIndexForCharacter(at: charOffset), totalGlyphs - 1)
            if prevChar == 0x0A || prevChar == 0x0D {
                candidateGlyph = nextGlyph
            } else {
                let prevGlyph = min(layoutManager.glyphIndexForCharacter(at: charOffset - 1), totalGlyphs - 1)
                let nextUsed = layoutManager.lineFragmentUsedRect(forGlyphAt: nextGlyph, effectiveRange: nil)
                let prevUsed = layoutManager.lineFragmentUsedRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                if abs(nextUsed.minY - prevUsed.minY) > 0.5 {
                    let caretYInContainer = rect.minY - topInset
                    let distToNext = abs(caretYInContainer - nextUsed.minY)
                    let distToPrev = abs(caretYInContainer - prevUsed.minY)
                    candidateGlyph = distToNext <= distToPrev ? nextGlyph : prevGlyph
                } else {
                    candidateGlyph = nextGlyph
                }
            }
        }

        var lineGlyphRange = NSRange(location: 0, length: 0)
        let usedRect = layoutManager.lineFragmentUsedRect(forGlyphAt: candidateGlyph, effectiveRange: &lineGlyphRange)
        let lineCharRange = layoutManager.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
        guard lineCharRange.length > 0, NSMaxRange(lineCharRange) <= storageLength else { return rect }

        // Measure the tallest font actually rendered on this line (excluding a trailing newline
        // when the line has visible characters, so body-styled `\n` never skews a heading line).
        var measureRange = lineCharRange
        if measureRange.length > 1 {
            let lastChar = nsText.character(at: NSMaxRange(measureRange) - 1)
            if lastChar == 0x0A || lastChar == 0x0D {
                measureRange.length -= 1
            }
        }
        var maxLineHeight: CGFloat = 0
        textStorage.enumerateAttribute(.font, in: measureRange, options: []) { value, _, _ in
            if let font = value as? UIFont {
                maxLineHeight = max(maxLineHeight, font.lineHeight)
            }
        }
        if maxLineHeight <= 0 {
            maxLineHeight = baseFont.lineHeight
        }

        // `usedRect.minY` skips `paragraphSpacingBefore` (so headings align cleanly), while
        // `maxLineHeight` excludes `lineSpacing` and `paragraphSpacing` (which TextKit 1 bakes
        // into `lineFragmentRect` / `lineFragmentUsedRect` on every paragraph-ending line).
        rect.origin.y = topInset + usedRect.minY - 1
        rect.size.height = ceil(maxLineHeight) + 2
        return rect
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !text.isEmpty
    }

    // Only intercept taps that directly hit an interactive checkbox or wikilink.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === interactiveTapRecognizer {
            guard isEditable else { return false }
            let pt = gestureRecognizer.location(in: self)
            return checkboxRange(at: pt) != nil || wikilinkTarget(at: pt) != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // Ensure our interactive checkbox/wikilink tap wins cleanly over UITextView's built-in
    // single-tap cursor/keyboard recognizer without delaying normal text taps (since
    // `gestureRecognizerShouldBegin` fails `interactiveTapRecognizer` immediately off-target).
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === interactiveTapRecognizer,
              otherGestureRecognizer !== interactiveTapRecognizer,
              otherGestureRecognizer.view?.isDescendant(of: self) == true else {
            return false
        }
        if let otherTap = otherGestureRecognizer as? UITapGestureRecognizer {
            return otherTap.numberOfTapsRequired == 1 && otherTap.numberOfTouchesRequired == 1
        }
        let className = NSStringFromClass(type(of: otherGestureRecognizer))
        return className.contains("SingleTap") || className.contains("MultiTap") || className.contains("TextTap")
    }

    @objc private func handleInteractiveTap(_ recognizer: UITapGestureRecognizer) {
        guard isEditable else { return }
        let pt = recognizer.location(in: self)
        if let boxRange = checkboxRange(at: pt) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onCheckboxToggle?(boxRange)
            return
        }
        if let target = wikilinkTarget(at: pt) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onWikilinkTap?(target)
        }
    }

    private func characterIndex(at point: CGPoint, xPad: CGFloat, yPad: CGFloat) -> Int? {
        guard textStorage.length > 0 else { return nil }
        let containerPoint = CGPoint(
            x: point.x - textContainerInset.left,
            y: point.y - textContainerInset.top
        )
        var fraction: CGFloat = 0
        let charIdx = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIdx < textStorage.length else { return nil }
        let glyphIdx = layoutManager.glyphIndexForCharacter(at: charIdx)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: textContainer)
        guard containerPoint.x >= glyphRect.minX - xPad,
              containerPoint.x <= glyphRect.maxX + xPad,
              containerPoint.y >= glyphRect.minY - yPad,
              containerPoint.y <= glyphRect.maxY + yPad else {
            return nil
        }
        return charIdx
    }

    private func checkboxRange(at point: CGPoint) -> NSRange? {
        guard let charIdx = characterIndex(at: point, xPad: 12, yPad: 8) else { return nil }
        if let value = textStorage.attribute(.quillCheckboxRange, at: charIdx, effectiveRange: nil) as? NSValue {
            let boxRange = value.rangeValue
            if boxRange.location != NSNotFound && NSMaxRange(boxRange) <= textStorage.length {
                return boxRange
            }
        }
        return nil
    }

    private func wikilinkTarget(at point: CGPoint) -> String? {
        guard let charIdx = characterIndex(at: point, xPad: 6, yPad: 6) else { return nil }
        return textStorage.attribute(.quillWikilinkTarget, at: charIdx, effectiveRange: nil) as? String
    }
}

// MARK: - Keyboard Formatting Accessory Toolbar

private final class QuillIOSFormattingAccessoryView: UIInputView {
    private let onAction: (QuillIOSFormattingAction) -> Void
    private let onDismiss: () -> Void

    private struct ToolItem {
        let action: QuillIOSFormattingAction
        let symbol: String
        let label: String
    }

    private static let items: [ToolItem] = [
        ToolItem(action: .headingCycle, symbol: "textformat.size", label: "Heading"),
        ToolItem(action: .bold, symbol: "bold", label: "Bold"),
        ToolItem(action: .italic, symbol: "italic", label: "Italic"),
        ToolItem(action: .strikethrough, symbol: "strikethrough", label: "Strikethrough"),
        ToolItem(action: .inlineCode, symbol: "chevron.left.forwardslash.chevron.right", label: "Inline Code"),
        ToolItem(action: .bulletList, symbol: "list.bullet", label: "Bullet List"),
        ToolItem(action: .numberedList, symbol: "list.number", label: "Numbered List"),
        ToolItem(action: .checklist, symbol: "checklist", label: "Checklist"),
        ToolItem(action: .blockquote, symbol: "text.quote", label: "Blockquote"),
        ToolItem(action: .divider, symbol: "minus", label: "Divider"),
        ToolItem(action: .wikilink, symbol: "link", label: "Link Note"),
    ]

    init(onAction: @escaping (QuillIOSFormattingAction) -> Void, onDismiss: @escaping () -> Void) {
        self.onAction = onAction
        self.onDismiss = onDismiss
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 46), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        let topBorder = UIView()
        topBorder.backgroundColor = QuillTheme.uiHairline
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBorder)

        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 4
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        for (index, item) in Self.items.enumerated() {
            let button = UIButton(type: .system)
            button.tag = index
            button.setImage(UIImage(systemName: item.symbol, withConfiguration: symbolConfig), for: .normal)
            button.tintColor = QuillIOSEditorPalette.bodyText
            button.accessibilityLabel = item.label
            button.layer.cornerRadius = 8
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 38),
                button.heightAnchor.constraint(equalToConstant: 34),
            ])
            button.addTarget(self, action: #selector(handleToolButton(_:)), for: .touchUpInside)
            stack.addArrangedSubview(button)
        }

        let divider = UIView()
        divider.backgroundColor = QuillTheme.uiHairline
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        let dismissButton = UIButton(type: .system)
        dismissButton.setImage(
            UIImage(systemName: "keyboard.chevron.compact.down", withConfiguration: symbolConfig),
            for: .normal
        )
        dismissButton.tintColor = QuillIOSEditorPalette.secondaryText
        dismissButton.accessibilityLabel = "Dismiss Keyboard"
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.addTarget(self, action: #selector(handleDismiss), for: .touchUpInside)
        addSubview(dismissButton)

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.5),

            dismissButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.widthAnchor.constraint(equalToConstant: 40),
            dismissButton.heightAnchor.constraint(equalToConstant: 36),

            divider.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -4),
            divider.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.widthAnchor.constraint(equalToConstant: 0.5),
            divider.heightAnchor.constraint(equalToConstant: 22),

            scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 6),
            scrollView.trailingAnchor.constraint(equalTo: divider.leadingAnchor, constant: -6),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),
        ])
    }

    @objc private func handleToolButton(_ sender: UIButton) {
        guard sender.tag >= 0 && sender.tag < Self.items.count else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onAction(Self.items[sender.tag].action)
    }

    @objc private func handleDismiss() {
        onDismiss()
    }
}

// MARK: - SwiftUI UIViewRepresentable Wrapper

struct QuillIOSMarkdownEditor: UIViewRepresentable {
    let noteID: UUID
    let text: String
    let reloadToken: UUID
    let isDictating: Bool
    let wikilinkResolutionSignature: Set<String>
    let controller: QuillIOSController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = QuillIOSMarkdownTextView.makeTextKit1TextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        coordinator.textView = textView

        textView.onWikilinkTap = { [weak coordinator] target in
            coordinator?.handleWikilinkTap(target)
        }
        textView.onCheckboxToggle = { [weak coordinator] boxRange in
            coordinator?.toggleCheckbox(at: boxRange)
        }

        let accessory = QuillIOSFormattingAccessoryView(
            onAction: { [weak coordinator] action in
                coordinator?.applyFormatting(action)
            },
            onDismiss: { [weak textView] in
                textView?.resignFirstResponder()
            }
        )
        textView.inputAccessoryView = accessory

        controller.editorBridge = coordinator
        coordinator.loadBuffer(text, noteID: noteID, reloadToken: reloadToken, resetScroll: true)
        coordinator.lastWikilinkResolutionSignature = wikilinkResolutionSignature
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.controller = controller
        controller.editorBridge = coordinator

        let needsReload = coordinator.loadedNoteID != noteID || coordinator.loadedReloadToken != reloadToken
        if needsReload {
            let noteChanged = coordinator.loadedNoteID != noteID
            coordinator.loadBuffer(text, noteID: noteID, reloadToken: reloadToken, resetScroll: noteChanged)
            coordinator.lastWikilinkResolutionSignature = wikilinkResolutionSignature
        } else if coordinator.lastWikilinkResolutionSignature != wikilinkResolutionSignature {
            coordinator.lastWikilinkResolutionSignature = wikilinkResolutionSignature
            coordinator.restyleTextStorage()
        }

        let shouldBeEditable = !isDictating
        if uiView.isEditable != shouldBeEditable {
            uiView.isEditable = shouldBeEditable
        }
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        if coordinator.controller?.editorBridge === coordinator {
            coordinator.controller?.editorBridge = nil
        }
        coordinator.controller?.dismissWikilinkAutocomplete()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, QuillIOSEditorBridge {
        private struct LiveDictationSession {
            let anchorLocation: Int
            let leadingPrefix: String
            let savedSelectionRange: NSRange
            let savedReplacedText: String
            var insertedUTF16Length: Int
            var hasRemovedSavedSelection: Bool
            var volatileRange: NSRange?
        }

        private struct ListContinuation {
            let nextPrefix: String
            let prefixUTF16Length: Int
            let isEmptyItem: Bool
        }

        private enum LinePrefixKind {
            case bullet
            case numbered
            case checklist
            case blockquote
        }

        private static let continuationChecklist = try! NSRegularExpression(pattern: "^(\\s*)([-*+])\\s+\\[[ xX]\\]\\s+(.*)$")
        private static let continuationBullet = try! NSRegularExpression(pattern: "^(\\s*)([-*+])\\s+(.*)$")
        private static let continuationNumbered = try! NSRegularExpression(pattern: "^(\\s*)(\\d+)\\.\\s+(.*)$")
        private static let continuationQuote = try! NSRegularExpression(pattern: "^(\\s*>\\s?)(.*)$")

        weak var controller: QuillIOSController?
        fileprivate weak var textView: QuillIOSMarkdownTextView?
        var loadedNoteID: UUID?
        var loadedReloadToken: UUID?
        var lastWikilinkResolutionSignature: Set<String> = []

        private var isProgrammaticUpdate = false
        private var liveSession: LiveDictationSession?
        private var didAbandonLiveSession = false

        init(controller: QuillIOSController) {
            self.controller = controller
        }

        // MARK: - Buffer Loading & Styling

        private func withoutUndoRegistration(on textView: UITextView, _ body: () -> Void) {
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

        func loadBuffer(_ newText: String, noteID: UUID, reloadToken: UUID, resetScroll: Bool) {
            guard let textView else { return }
            loadedNoteID = noteID
            loadedReloadToken = reloadToken
            liveSession = nil
            didAbandonLiveSession = false

            let savedSelection = textView.selectedRange
            let savedOffset = textView.contentOffset

            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }
            withoutUndoRegistration(on: textView) {
                textView.text = newText
                restyleTextStorage()
                textView.updatePlaceholderVisibility()
            }

            if resetScroll {
                textView.undoManager?.removeAllActions()
                textView.selectedRange = NSRange(location: 0, length: 0)
                textView.setContentOffset(.zero, animated: false)
            } else {
                let maxLen = (textView.text as NSString).length
                let loc = min(savedSelection.location, maxLen)
                let len = min(savedSelection.length, max(0, maxLen - loc))
                textView.selectedRange = NSRange(location: loc, length: len)
                textView.setContentOffset(savedOffset, animated: false)
            }

            textView.isEditable = !(controller?.isDictating ?? false)
            controller?.updateSelectionLength(textView.selectedRange.length)
        }

        func restyleTextStorage() {
            guard let textView else { return }
            let storage = textView.textStorage
            let lookup = controller.map { NoteLinkIndex.ResolutionLookup(notes: $0.notes) }
            let savedRange = textView.selectedRange
            let markedRange = textView.markedTextRange

            // Do not disturb active IME marked text composition.
            if markedRange != nil { return }

            withoutUndoRegistration(on: textView) {
                QuillIOSMarkdownStyler.style(
                    textStorage: storage,
                    volatileRange: liveSession?.volatileRange,
                    resolveWikilink: { target in
                        lookup?.resolve(target: target) != nil
                    }
                )
                textView.typingAttributes = QuillIOSMarkdownStyler.baseTypingAttributes
                if textView.selectedRange != savedRange {
                    let maxLen = (textView.text as NSString).length
                    let loc = min(savedRange.location, maxLen)
                    let len = min(savedRange.length, max(0, maxLen - loc))
                    textView.selectedRange = NSRange(location: loc, length: len)
                }
            }
            textView.setNeedsDisplay()
        }

        // MARK: - UITextViewDelegate

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", range.length == 0 else { return true }
            let nsText = (textView.text ?? "") as NSString
            guard range.location <= nsText.length else { return true }

            let lineRange = nsText.lineRange(for: NSRange(location: range.location, length: 0))
            let lineRaw = nsText.substring(with: lineRange)
            let lineContent = lineRaw.hasSuffix("\n") ? String(lineRaw.dropLast()) : lineRaw
            let lineEnd = lineRange.location + (lineContent as NSString).length

            guard let continuation = Self.listContinuation(forLine: lineContent) else { return true }
            let prefixEnd = lineRange.location + continuation.prefixUTF16Length
            guard range.location >= prefixEnd else { return true }

            if continuation.isEmptyItem && range.location == lineEnd {
                // Second Return on an empty list item exits the list cleanly.
                let removeRange = NSRange(location: lineRange.location, length: (lineContent as NSString).length)
                replaceUndoably(
                    in: removeRange,
                    with: "",
                    actionName: "Exit List",
                    newSelection: NSRange(location: lineRange.location, length: 0)
                )
                return false
            }

            let insertion = "\n" + continuation.nextPrefix
            replaceUndoably(
                in: range,
                with: insertion,
                actionName: "Continue List",
                newSelection: NSRange(location: range.location + (insertion as NSString).length, length: 0)
            )
            return false
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isProgrammaticUpdate else { return }
            if liveSession != nil {
                liveSession = nil
                didAbandonLiveSession = true
            }
            (textView as? QuillIOSMarkdownTextView)?.updatePlaceholderVisibility()
            restyleTextStorage()
            controller?.updateBody(textView.text ?? "")
            controller?.updateSelectionLength(textView.selectedRange.length)
            updateWikilinkAutocompleteState()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isProgrammaticUpdate else { return }
            controller?.updateSelectionLength(textView.selectedRange.length)
            updateWikilinkAutocompleteState()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            controller?.dismissWikilinkAutocomplete()
        }

        // MARK: - Interactive Checkboxes & Wikilinks

        func handleWikilinkTap(_ target: String) {
            controller?.openWikilink(target: target)
        }

        func toggleCheckbox(at boxRange: NSRange) {
            guard let textView else { return }
            let nsText = (textView.text ?? "") as NSString
            guard NSMaxRange(boxRange) <= nsText.length else { return }
            let current = nsText.substring(with: boxRange)
            let replacement = (current.lowercased() == "[x]") ? "[ ]" : "[x]"
            let savedSelection = textView.selectedRange
            replaceUndoably(
                in: boxRange,
                with: replacement,
                actionName: "Toggle Task",
                newSelection: savedSelection
            )
        }

        // MARK: - Live `[[` Wikilink Autocomplete

        private func updateWikilinkAutocompleteState() {
            guard let textView,
                  let controller,
                  textView.isEditable,
                  textView.isFirstResponder,
                  liveSession == nil,
                  !controller.isDictating,
                  !controller.isTidyingMarkdown else {
                controller?.dismissWikilinkAutocomplete()
                return
            }

            let sel = textView.selectedRange
            guard sel.length == 0 else {
                controller.dismissWikilinkAutocomplete()
                return
            }

            guard let match = Self.activeWikilinkTrigger(in: textView.text ?? "", caretUTF16: sel.location) else {
                controller.dismissWikilinkAutocomplete()
                return
            }

            controller.updateWikilinkAutocomplete(triggerRange: match.triggerRange, query: match.query)
        }

        func insertWikilinkCompletion(target: String, replacing range: NSRange) {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            guard range.location != NSNotFound,
                  range.location >= 0,
                  NSMaxRange(range) <= ns.length else {
                controller?.dismissWikilinkAutocomplete()
                return
            }
            let replacement = "[[\(target)]]"
            let newCaret = range.location + (replacement as NSString).length
            replaceUndoably(
                in: range,
                with: replacement,
                actionName: "Insert Note Link",
                newSelection: NSRange(location: newCaret, length: 0)
            )
            controller?.dismissWikilinkAutocomplete()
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
                if ch == 0x60 {
                    backtickCount += 1
                } else if openGlobal == nil {
                    if ch == 0x5D || ch == 0x7C || ch == 0x0A || ch == 0x0D {
                        return nil
                    }
                    if ch == 0x5B {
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

        // MARK: - QuillIOSEditorBridge

        func focusEditor(moveToEnd: Bool) {
            guard let textView else { return }
            textView.becomeFirstResponder()
            if moveToEnd {
                let end = (textView.text as NSString).length
                textView.selectedRange = NSRange(location: end, length: 0)
                textView.scrollRangeToVisible(NSRange(location: end, length: 0))
            }
        }

        func dismissKeyboard() {
            textView?.resignFirstResponder()
        }

        func selectedTextAndRange() -> (text: String, range: NSRange)? {
            guard let textView else { return nil }
            let range = textView.selectedRange
            guard range.location != NSNotFound, range.length > 0 else { return nil }
            let ns = (textView.text ?? "") as NSString
            guard NSMaxRange(range) <= ns.length else { return nil }
            return (ns.substring(with: range), range)
        }

        func applyUndoableReplacement(_ replacement: String, in range: NSRange?, actionName: String) {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let targetRange: NSRange
            if let range, range.location != NSNotFound, NSMaxRange(range) <= ns.length {
                targetRange = range
            } else {
                targetRange = NSRange(location: 0, length: ns.length)
            }
            let isFullReplace = targetRange.location == 0 && targetRange.length == ns.length
            let newLen = (replacement as NSString).length
            let nextSelection = isFullReplace
                ? NSRange(location: min(textView.selectedRange.location, newLen), length: 0)
                : NSRange(location: targetRange.location, length: newLen)

            replaceUndoably(
                in: targetRange,
                with: replacement,
                actionName: actionName,
                newSelection: nextSelection,
                clearUndoTidyBanner: false
            )
        }

        // MARK: - Formatting Actions

        func applyFormatting(_ action: QuillIOSFormattingAction) {
            guard let textView,
                  textView.isEditable,
                  liveSession == nil,
                  !(controller?.isDictating ?? false),
                  !(controller?.isTidyingMarkdown ?? false) else { return }

            switch action {
            case .bold:
                toggleInlineWrap(marker: "**", actionName: "Bold")
            case .italic:
                toggleInlineWrap(marker: "*", actionName: "Italic")
            case .strikethrough:
                toggleInlineWrap(marker: "~~", actionName: "Strikethrough")
            case .inlineCode:
                toggleInlineWrap(marker: "`", actionName: "Inline Code")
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
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange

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
                            actionName: "Remove Note Link",
                            newSelection: NSRange(location: sel.location, length: (unwrapped as NSString).length)
                        )
                        return
                    }
                    let wrapped = "[[\(selected)]]"
                    replaceUndoably(
                        in: sel,
                        with: wrapped,
                        actionName: "Insert Note Link",
                        newSelection: NSRange(location: sel.location + (wrapped as NSString).length, length: 0)
                    )
                    return
                }
            }

            replaceUndoably(
                in: sel,
                with: "[[",
                actionName: "Insert Note Link",
                newSelection: NSRange(location: sel.location + 2, length: 0)
            )
            updateWikilinkAutocompleteState()
        }

        private func toggleInlineWrap(marker: String, actionName: String) {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange
            let mLen = (marker as NSString).length

            if sel.length == 0 {
                let insertion = marker + marker
                replaceUndoably(
                    in: sel,
                    with: insertion,
                    actionName: actionName,
                    newSelection: NSRange(location: sel.location + mLen, length: 0)
                )
                return
            }

            let selected = ns.substring(with: sel)
            if selected.hasPrefix(marker) && selected.hasSuffix(marker) && selected.count >= marker.count * 2 {
                let unwrapped = String(selected.dropFirst(marker.count).dropLast(marker.count))
                replaceUndoably(
                    in: sel,
                    with: unwrapped,
                    actionName: actionName,
                    newSelection: NSRange(location: sel.location, length: (unwrapped as NSString).length)
                )
                return
            }

            if sel.location >= mLen && NSMaxRange(sel) + mLen <= ns.length {
                let before = ns.substring(with: NSRange(location: sel.location - mLen, length: mLen))
                let after = ns.substring(with: NSRange(location: NSMaxRange(sel), length: mLen))
                if before == marker && after == marker {
                    let expanded = NSRange(location: sel.location - mLen, length: sel.length + mLen * 2)
                    replaceUndoably(
                        in: expanded,
                        with: selected,
                        actionName: actionName,
                        newSelection: NSRange(location: expanded.location, length: (selected as NSString).length)
                    )
                    return
                }
            }

            let wrapped = marker + selected + marker
            replaceUndoably(
                in: sel,
                with: wrapped,
                actionName: actionName,
                newSelection: NSRange(location: sel.location + mLen, length: (selected as NSString).length)
            )
        }

        private func insertOrWrapCodeBlock() {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange
            let selected = ns.substring(with: sel)
            let needsLeadingNewline = sel.location > 0 && ns.character(at: sel.location - 1) != 10
            let prefix = needsLeadingNewline ? "\n```\n" : "```\n"
            let suffix = "\n```\n"
            let insertion = prefix + selected + suffix
            let caretLoc = sel.location + (prefix as NSString).length + (selected as NSString).length
            replaceUndoably(
                in: sel,
                with: insertion,
                actionName: "Code Block",
                newSelection: NSRange(location: caretLoc, length: 0)
            )
        }

        private func cycleHeadingPrefix() {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange
            let lineRange = ns.lineRange(for: sel)
            let rawLine = ns.substring(with: lineRange)
            let hasNewline = rawLine.hasSuffix("\n")
            let content = hasNewline ? String(rawLine.dropLast()) : rawLine

            let updated: String
            if content.hasPrefix("### ") {
                updated = String(content.dropFirst(4))
            } else if content.hasPrefix("## ") {
                updated = "### " + String(content.dropFirst(3))
            } else if content.hasPrefix("# ") {
                updated = "## " + String(content.dropFirst(2))
            } else {
                updated = "# " + content
            }

            let replacement = updated + (hasNewline ? "\n" : "")
            let delta = (updated as NSString).length - (content as NSString).length
            let newLoc = max(lineRange.location, sel.location + delta)
            replaceUndoably(
                in: lineRange,
                with: replacement,
                actionName: "Heading",
                newSelection: NSRange(location: newLoc, length: 0)
            )
        }

        private func toggleLinePrefix(kind: LinePrefixKind) {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange
            let lineRange = ns.lineRange(for: sel)
            let block = ns.substring(with: lineRange)
            let hasTrailingNewline = block.hasSuffix("\n")
            let rawLines = block.components(separatedBy: "\n")
            let lines = hasTrailingNewline ? Array(rawLines.dropLast()) : rawLines

            func stripKnownPrefix(_ line: String) -> String {
                let patterns = [
                    #"^\s*[-*+]\s+\[[ xX]\]\s+"#,
                    #"^\s*[-*+]\s+"#,
                    #"^\s*\d+\.\s+"#,
                    #"^\s*>\s?"#,
                ]
                for pattern in patterns {
                    if let range = line.range(of: pattern, options: .regularExpression) {
                        return String(line[range.upperBound...])
                    }
                }
                return line
            }

            func matchesKind(_ line: String) -> Bool {
                switch kind {
                case .checklist: return line.range(of: #"^\s*[-*+]\s+\[[ xX]\]\s+"#, options: .regularExpression) != nil
                case .bullet: return line.range(of: #"^\s*[-*+]\s+(?!\[[ xX]\])"#, options: .regularExpression) != nil
                case .numbered: return line.range(of: #"^\s*\d+\.\s+"#, options: .regularExpression) != nil
                case .blockquote: return line.range(of: #"^\s*>\s?"#, options: .regularExpression) != nil
                }
            }

            let allMatch = !lines.isEmpty && lines.allSatisfy(matchesKind)
            var resultLines: [String] = []
            for (idx, line) in lines.enumerated() {
                let stripped = stripKnownPrefix(line)
                if allMatch {
                    resultLines.append(stripped)
                } else {
                    switch kind {
                    case .bullet: resultLines.append("- " + stripped)
                    case .numbered: resultLines.append("\(idx + 1). " + stripped)
                    case .checklist: resultLines.append("- [ ] " + stripped)
                    case .blockquote: resultLines.append("> " + stripped)
                    }
                }
            }

            let replacement = resultLines.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
            let finalEnd = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
            replaceUndoably(
                in: lineRange,
                with: replacement,
                actionName: "Format List",
                newSelection: NSRange(location: max(lineRange.location, finalEnd), length: 0)
            )
        }

        private func insertHorizontalRule() {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let sel = textView.selectedRange
            let prefix = (sel.location > 0 && ns.character(at: sel.location - 1) != 10) ? "\n\n---\n\n" : "---\n\n"
            replaceUndoably(
                in: sel,
                with: prefix,
                actionName: "Insert Divider",
                newSelection: NSRange(location: sel.location + (prefix as NSString).length, length: 0)
            )
        }

        // MARK: - Live Streaming Voice Dictation

        func beginLiveDictationSession() {
            guard let textView else { return }
            didAbandonLiveSession = false
            let ns = (textView.text ?? "") as NSString
            let hasFocus = textView.isFirstResponder
            let sel = hasFocus ? textView.selectedRange : NSRange(location: ns.length, length: 0)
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
                textView.selectedRange = safeSel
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
                let ns = (textView.text ?? "") as NSString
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

                textView.textStorage.replaceCharacters(in: replaceRange, with: displayString)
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

                textView.updatePlaceholderVisibility()
                restyleTextStorage()

                let caretLoc = min(replaceRange.location + newInsertedLen, (textView.text as NSString).length)
                textView.selectedRange = NSRange(location: caretLoc, length: 0)
                textView.scrollRangeToVisible(NSRange(location: caretLoc, length: 0))
            }
        }

        func commitLiveDictation(_ finalText: String) -> NSRange? {
            guard let textView else { return nil }
            didAbandonLiveSession = false
            textView.isEditable = true
            let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)

            guard let session = liveSession else {
                guard !trimmed.isEmpty else { return nil }
                let ns = (textView.text ?? "") as NSString
                let sel = textView.selectedRange
                let prefix = Self.computeLeadingSpace(in: ns, beforeLocation: sel.location)
                let insertion = prefix + trimmed
                let insertedTextRange = NSRange(
                    location: sel.location + (prefix as NSString).length,
                    length: (trimmed as NSString).length
                )
                replaceUndoably(
                    in: sel,
                    with: insertion,
                    actionName: "Dictate",
                    newSelection: NSRange(location: sel.location + (insertion as NSString).length, length: 0)
                )
                return insertedTextRange
            }

            restorePreDictationBuffer(in: textView, session: session)
            liveSession = nil

            guard !trimmed.isEmpty else {
                textView.updatePlaceholderVisibility()
                restyleTextStorage()
                return nil
            }

            let ns = (textView.text ?? "") as NSString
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
                actionName: "Dictate",
                newSelection: NSRange(location: safeLoc + (insertion as NSString).length, length: 0)
            )
            return textRange
        }

        func cancelLiveDictation() {
            didAbandonLiveSession = false
            guard let textView else {
                liveSession = nil
                return
            }
            textView.isEditable = true
            guard let session = liveSession else { return }
            restorePreDictationBuffer(in: textView, session: session)
            liveSession = nil
            textView.updatePlaceholderVisibility()
            restyleTextStorage()
            controller?.updateSelectionLength(textView.selectedRange.length)
        }

        private func restorePreDictationBuffer(in textView: QuillIOSMarkdownTextView, session: LiveDictationSession) {
            guard session.hasRemovedSavedSelection else { return }
            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }
            withoutUndoRegistration(on: textView) {
                let ns = (textView.text ?? "") as NSString
                let start = min(session.anchorLocation, ns.length)
                let len = min(session.insertedUTF16Length, max(0, ns.length - start))
                textView.textStorage.replaceCharacters(in: NSRange(location: start, length: len), with: session.savedReplacedText)
                let restoredMax = (textView.text as NSString).length
                let selLoc = min(session.savedSelectionRange.location, restoredMax)
                let selLen = min(session.savedSelectionRange.length, max(0, restoredMax - selLoc))
                textView.selectedRange = NSRange(location: selLoc, length: selLen)
            }
        }

        // MARK: - Undoable Replacement Helper

        private func replaceUndoably(
            in range: NSRange,
            with replacement: String,
            actionName: String,
            newSelection: NSRange,
            clearUndoTidyBanner: Bool = true
        ) {
            guard let textView else { return }
            let ns = (textView.text ?? "") as NSString
            let safeLoc = min(max(0, range.location), ns.length)
            let safeLen = min(max(0, range.length), max(0, ns.length - safeLoc))
            let safeRange = NSRange(location: safeLoc, length: safeLen)

            isProgrammaticUpdate = true
            if let startPos = textView.position(from: textView.beginningOfDocument, offset: safeRange.location),
               let endPos = textView.position(from: startPos, offset: safeRange.length),
               let uiRange = textView.textRange(from: startPos, to: endPos) {
                textView.replace(uiRange, withText: replacement)
            } else {
                textView.textStorage.replaceCharacters(in: safeRange, with: replacement)
            }
            textView.undoManager?.setActionName(actionName)
            textView.updatePlaceholderVisibility()
            restyleTextStorage()

            let maxLen = (textView.text as NSString).length
            let selLoc = min(max(0, newSelection.location), maxLen)
            let selLen = min(max(0, newSelection.length), max(0, maxLen - selLoc))
            textView.selectedRange = NSRange(location: selLoc, length: selLen)
            textView.scrollRangeToVisible(textView.selectedRange)
            isProgrammaticUpdate = false

            controller?.updateBody(textView.text ?? "", clearUndoTidyBanner: clearUndoTidyBanner)
            controller?.updateSelectionLength(textView.selectedRange.length)
            updateWikilinkAutocompleteState()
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

        private static func listContinuation(forLine line: String) -> ListContinuation? {
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)

            if let m = continuationChecklist.firstMatch(in: line, range: range) {
                let indent = ns.substring(with: m.range(at: 1))
                let marker = ns.substring(with: m.range(at: 2))
                let body = ns.substring(with: m.range(at: 3))
                return ListContinuation(
                    nextPrefix: "\(indent)\(marker) [ ] ",
                    prefixUTF16Length: m.range(at: 3).location,
                    isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
            if let m = continuationBullet.firstMatch(in: line, range: range) {
                let indent = ns.substring(with: m.range(at: 1))
                let marker = ns.substring(with: m.range(at: 2))
                let body = ns.substring(with: m.range(at: 3))
                return ListContinuation(
                    nextPrefix: "\(indent)\(marker) ",
                    prefixUTF16Length: m.range(at: 3).location,
                    isEmptyItem: body.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
            if let m = continuationNumbered.firstMatch(in: line, range: range) {
                let indent = ns.substring(with: m.range(at: 1))
                let number = Int(ns.substring(with: m.range(at: 2))) ?? 1
                let body = ns.substring(with: m.range(at: 3))
                return ListContinuation(
                    nextPrefix: "\(indent)\(number + 1). ",
                    prefixUTF16Length: m.range(at: 3).location,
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
    }
}
