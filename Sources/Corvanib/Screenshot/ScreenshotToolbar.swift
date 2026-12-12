import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Talon Studio Design Tokens (Adaptive Light & Dark Liquid Glass)

enum TalonUI {
    /// Whisper-subtle veil over `NSGlassEffectView` so desktop wallpaper refracts warmly while
    /// screenshots and annotations retain studio-grade contrast in both Light and Dark mode.
    static let stageBackdropTint = Color(
        light: Color(red: 0.969, green: 0.961, blue: 0.949).opacity(0.30),
        dark: Color.black.opacity(0.18)
    )

    /// Clean, non-dithered adaptive surface for the top header bar so title, brand mark, and
    /// toolbar actions maintain strong contrast over any desktop wallpaper in Light and Dark mode.
    static let headerBackdrop = Color(
        light: Color(red: 0.976, green: 0.970, blue: 0.960).opacity(0.78),
        dark: Color(red: 0.082, green: 0.082, blue: 0.098).opacity(0.74)
    )

    static let headerButtonFill = Color(
        light: Color.white.opacity(0.74),
        dark: Color.white.opacity(0.10)
    )

    static let headerButtonHover = Color(
        light: Color.white.opacity(0.94),
        dark: Color.white.opacity(0.17)
    )

    static let headerButtonStroke = Color(
        light: Color.black.opacity(0.14),
        dark: Color.white.opacity(0.18)
    )

    static let text = OB.text
    static let secondaryText = OB.secondary
    static let tertiaryText = OB.tertiary
    static let primaryForeground = OB.primaryForeground
    static let primaryGradient = OB.primaryGradient

    static let cardFill = OB.cardFill
    static let hairline = OB.cardStroke
    static let hairlineStrong = Color(
        light: Color.black.opacity(0.14),
        dark: Color.white.opacity(0.18)
    )
    static let surfaceHover = Color(
        light: Color.black.opacity(0.075),
        dark: Color.white.opacity(0.12)
    )
    static let surfaceRecessed = Color(
        light: Color.black.opacity(0.06),
        dark: Color.white.opacity(0.08)
    )

    static let amberFill = Color(
        light: Color.corvanibAmber.opacity(0.16),
        dark: Color.corvanibAmber.opacity(0.18)
    )
    static let amberFillHover = Color(
        light: Color.corvanibAmber.opacity(0.24),
        dark: Color.corvanibAmber.opacity(0.28)
    )
    static let amberStroke = Color(
        light: Color.corvanibAmber.opacity(0.45),
        dark: Color.corvanibAmber.opacity(0.48)
    )
    static let amberText = OB.amberText

    static let crimson = MurderUI.crimson
    static let selectionAccent = Color.corvanibAmber
}

// MARK: - Top Studio Header Bar

struct TalonTopBar: View {
    @ObservedObject var state: ScreenshotEditorState
    let onSaveAs: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                brandCluster

                Spacer(minLength: 16)

                actionsCluster
            }
            // Unified NSToolbar centers traffic lights at y=26pt with zoom button ending at x=79pt.
            // A 94pt leading inset aligns the brand mark cleanly alongside the traffic lights on one centerline.
            .padding(.leading, 94)
            .padding(.trailing, 16)
            .frame(height: 52)
            .background(TalonUI.headerBackdrop)

            Rectangle()
                .fill(TalonUI.hairlineStrong.opacity(0.90))
                .frame(height: 1)
        }
    }

    private var brandCluster: some View {
        HStack(spacing: 8) {
            PixelTalonIcon(size: 24)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)

            Text(String(localized: "Talon", comment: "Brand title shown in the Talon screenshot editor header bar."))
                .font(.system(size: 14.5, weight: .bold))
                .tracking(-0.3)
                .foregroundStyle(TalonUI.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var actionsCluster: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                undoRedoCluster

                pinButton

                saveSplitButton

                copyButton

                copyAndCloseButton
            }
        }
        .layoutPriority(1)
    }

    private var undoRedoCluster: some View {
        HStack(spacing: 2) {
            HeaderIconButton(
                systemImage: "arrow.uturn.backward",
                isEnabled: state.canUndo,
                tooltip: String(localized: "Undo (⌘Z)", comment: "Tooltip for Undo annotation button.")
            ) {
                state.undo()
            }

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(width: 1, height: 14)

            HeaderIconButton(
                systemImage: "arrow.uturn.forward",
                isEnabled: state.canRedo,
                tooltip: String(localized: "Redo (⇧⌘Z)", comment: "Tooltip for Redo annotation button.")
            ) {
                state.redo()
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 30)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.headerButtonFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.headerButtonStroke, lineWidth: 0.85))
        .clipShape(Capsule())
        .contentShape(Capsule())
    }

    private var pinButton: some View {
        TalonGlassActionButton(
            title: String(localized: "Pin", comment: "Toggle button to float the Talon window above other windows."),
            systemImage: state.isPinned ? "pin.fill" : "pin",
            isHighlighted: state.isPinned,
            tooltip: state.isPinned
                ? String(localized: "Unpin window", comment: "Tooltip to stop floating the screenshot editor above other windows.")
                : String(localized: "Pin on top", comment: "Tooltip to float the screenshot editor above other windows.")
        ) {
            state.isPinned.toggle()
        }
    }

    private var saveSplitButton: some View {
        TalonSaveSplitControl(
            onQuickSave: { state.saveQuick() },
            onSaveAs: onSaveAs
        )
    }

    private var copyButton: some View {
        TalonGlassActionButton(
            title: String(localized: "Copy", comment: "Copy annotated screenshot to clipboard button."),
            systemImage: "doc.on.doc",
            isHighlighted: false,
            tooltip: String(localized: "Copy PNG (⌘C)", comment: "Tooltip for copying the screenshot to clipboard.")
        ) {
            state.copyToClipboard()
        }
    }

    private var copyAndCloseButton: some View {
        Button {
            if state.selectedTool == .crop && state.draftCropRect != nil {
                state.applyCrop()
            }
            state.copyAndClose()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                Text(String(localized: "Copy & Close", comment: "Primary button that copies the screenshot and closes the editor."))
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text("⌘↵")
                    .font(.system(size: 11, weight: .medium))
                    .opacity(0.72)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(TalonPrimaryCapsuleStyle())
        .fixedSize(horizontal: true, vertical: false)
        .help(String(localized: "Copy & Close (⌘↵)", comment: "Tooltip for copying the screenshot and closing the editor."))
    }
}

// MARK: - Header Button Subcomponents

private struct TalonPrimaryCapsuleStyle: ButtonStyle {
    var height: CGFloat = 30
    var horizontalPadding: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(TalonUI.primaryForeground)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background {
                Capsule()
                    .fill(TalonUI.primaryGradient)
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                            .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    )
            }
            .shadow(color: .black.opacity(0.26), radius: 8, y: 3)
            .contentShape(Capsule())
            .brightness(configuration.isPressed ? -0.05 : 0)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct HeaderIconButton: View {
    let systemImage: String
    let isEnabled: Bool
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TalonUI.text)
                .frame(width: 28, height: 24)
                .background {
                    if isHovered && isEnabled {
                        Capsule()
                            .fill(TalonUI.surfaceHover)
                    }
                }
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.34)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
    }
}

private struct TalonGlassActionButton: View {
    let title: String
    let systemImage: String
    let isHighlighted: Bool
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5.5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(isHighlighted ? TalonUI.amberText : TalonUI.text)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .glassEffect(
                isHighlighted
                    ? .regular.tint(Color.corvanibAmber.opacity(0.24)).interactive()
                    : .regular.interactive(),
                in: .capsule
            )
            .background(
                isHighlighted
                    ? (isHovered ? TalonUI.amberFillHover : TalonUI.amberFill)
                    : (isHovered ? TalonUI.headerButtonHover : TalonUI.headerButtonFill),
                in: .capsule
            )
            .overlay(
                Capsule()
                    .strokeBorder(isHighlighted ? TalonUI.amberStroke : TalonUI.headerButtonStroke, lineWidth: 0.85)
            )
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
    }
}

private struct TalonSaveSplitControl: View {
    let onQuickSave: () -> Void
    let onSaveAs: () -> Void

    @State private var isSaveHovered = false
    @State private var isMenuHovered = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onQuickSave) {
                HStack(spacing: 5.5) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(String(localized: "Save", comment: "Quick-save screenshot PNG button."))
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(TalonUI.text)
                .padding(.leading, 9)
                .padding(.trailing, 7)
                .frame(height: 24)
                .background {
                    if isSaveHovered {
                        Capsule().fill(TalonUI.surfaceHover)
                    }
                }
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .onHover { isSaveHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isSaveHovered)
            .help(String(localized: "Save PNG (⌘S)", comment: "Tooltip for saving the screenshot directly to the screenshots folder."))

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(width: 1, height: 14)

            Menu {
                Button(String(localized: "Save (⌘S)", comment: "Menu item to save screenshot to default folder.")) {
                    onQuickSave()
                }
                Button(String(localized: "Save As… (⇧⌘S)", comment: "Menu item to open Save As panel for screenshot.")) {
                    onSaveAs()
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(TalonUI.secondaryText)
                    .frame(width: 22, height: 24)
                    .background {
                        if isMenuHovered {
                            Capsule().fill(TalonUI.surfaceHover)
                        }
                    }
                    .clipShape(Capsule())
                    .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover { isMenuHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isMenuHovered)
            .help(String(localized: "Save options (⇧⌘S for Save As…)", comment: "Tooltip for Save menu chevron."))
        }
        .padding(.horizontal, 3)
        .frame(height: 30)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.headerButtonFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.headerButtonStroke, lineWidth: 0.85))
        .clipShape(Capsule())
        .contentShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Floating Bottom Tool Dock & Contextual Inspector Pill

struct TalonBottomDock: View {
    @ObservedObject var state: ScreenshotEditorState
    @Environment(\.colorScheme) private var colorScheme

    private static let toolGroups: [[AnnotationTool]] = [
        [.select],
        [.arrow, .rectangle, .ellipse, .freehand, .highlighter],
        [.text, .voiceCallout],
        [.blur, .spotlight, .crop],
    ]

    private var showsStyleInspector: Bool {
        if state.editingTextItemID != nil {
            return true
        }
        switch state.selectedTool {
        case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .text, .voiceCallout, .spotlight:
            return true
        case .select:
            guard let selected = state.selectedItem else { return false }
            if case .blur = selected.kind { return false }
            return true
        case .blur, .crop:
            return false
        }
    }

    private var showsTypographyControls: Bool {
        if state.editingTextItemID != nil {
            return true
        }
        switch state.selectedTool {
        case .text, .voiceCallout:
            return true
        case .select:
            guard let selected = state.selectedItem else { return false }
            switch selected.kind {
            case .text, .callout: return true
            default: return false
            }
        default:
            return false
        }
    }

    private var showsStrokePicker: Bool {
        if showsTypographyControls {
            return false
        }
        switch state.selectedTool {
        case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .spotlight:
            return true
        case .select:
            guard let selected = state.selectedItem else { return false }
            switch selected.kind {
            case .text, .callout, .blur: return false
            default: return true
            }
        case .text, .voiceCallout, .blur, .crop:
            return false
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                contextualInspectorPill

                toolDockBar
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: state.selectedTool)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: state.selectedItemID)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: state.editingTextItemID)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: state.voicePhase)
    }

    // MARK: - Contextual Inspector Pill

    @ViewBuilder
    private var contextualInspectorPill: some View {
        if state.selectedTool == .crop {
            cropInspectorPill
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if state.voicePhase.isRecording {
            recordingStatusPill
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if showsStyleInspector {
            styleInspectorPill
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var styleInspectorPill: some View {
        HStack(spacing: 10) {
            colorSwatches

            if showsTypographyControls {
                Rectangle()
                    .fill(TalonUI.hairline)
                    .frame(width: 1, height: 18)

                HStack(spacing: 6) {
                    fontFamilyPicker
                    fontSizePicker
                }
            } else if showsStrokePicker {
                Rectangle()
                    .fill(TalonUI.hairline)
                    .frame(width: 1, height: 18)

                strokeWidthPicker
            }

            if state.selectedTool == .voiceCallout && state.editingTextItemID == nil {
                Rectangle()
                    .fill(TalonUI.hairline)
                    .frame(width: 1, height: 18)

                voiceCalloutHint
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.9))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 16, y: 6)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var cropInspectorPill: some View {
        let size = (state.draftCropRect ?? state.document.contentBounds).size
        return HStack(spacing: 8) {
            Image(systemName: "crop")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(TalonUI.amberText)

            Text("\(Int(size.width.rounded())) × \(Int(size.height.rounded()))")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(TalonUI.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 2)

            if state.document.cropRect != nil {
                Button {
                    state.resetCrop()
                } label: {
                    Text(String(localized: "Reset", comment: "Button to clear an existing non-destructive crop."))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TalonUI.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .background(TalonUI.cardFill, in: .capsule)
                        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                state.cancelCrop()
            } label: {
                Text(String(localized: "Cancel", comment: "Cancel crop mode button."))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TalonUI.secondaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .background(TalonUI.cardFill, in: .capsule)
                    .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button {
                state.applyCrop()
            } label: {
                Text(String(localized: "Apply Crop", comment: "Confirm crop button."))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TalonPrimaryCapsuleStyle(height: 26, horizontalPadding: 12))
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .glassEffect(.regular.tint(Color.corvanibAmber.opacity(0.14)), in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.amberStroke, lineWidth: 0.9))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.40 : 0.14), radius: 18, y: 6)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var recordingStatusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(TalonUI.crimson)
                .frame(width: 8, height: 8)
                .shadow(color: TalonUI.crimson.opacity(0.65), radius: 4)
            Text(String(localized: "Listening… click or press Space to stop", comment: "Dock hint shown while recording a voice annotation."))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TalonUI.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .glassEffect(.regular.tint(TalonUI.crimson.opacity(0.18)), in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.crimson.opacity(0.50), lineWidth: 1))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 16, y: 6)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var voiceCalloutHint: some View {
        HStack(spacing: 5) {
            Image(systemName: "mic.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(TalonUI.amberText)
            let shortcut = state.dictationShortcutLabel
            Text(
                shortcut.isEmpty
                    ? String(localized: "Click to drop callout", comment: "Compact hint when Voice Callout tool is active.")
                    : String(localized: "Click or press \(shortcut)", comment: "Compact hint showing dictation hotkey when Voice Callout tool is active.")
            )
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(TalonUI.secondaryText)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var colorSwatches: some View {
        HStack(spacing: 6) {
            ForEach(AnnotationColor.presets, id: \.self) { color in
                ColorSwatchButton(
                    color: color,
                    isSelected: state.selectedColor == color
                ) {
                    state.selectColor(color)
                }
            }
        }
    }

    private var fontFamilyPicker: some View {
        Menu {
            ForEach(AnnotationFont.allCases) { font in
                Toggle(isOn: Binding(
                    get: { state.selectedFont == font },
                    set: { if $0 { state.selectFont(font) } }
                )) {
                    Text(font.displayName)
                        .font(Font(font.makeCTFont(size: 13)))
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(state.selectedFont.displayName)
                    .font(Font(state.selectedFont.makeCTFont(size: 12)))
                    .foregroundStyle(TalonUI.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(TalonUI.secondaryText)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(TalonUI.surfaceRecessed, in: Capsule())
            .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .help(String(localized: "Font family", comment: "Tooltip for annotation font family menu in Talon toolbar."))
        .accessibilityLabel(String(localized: "Font family: \(state.selectedFont.displayName)", comment: "Accessibility label for annotation font family menu."))
    }

    private var fontSizePicker: some View {
        let currentSize = Int(state.selectedFontSize.rounded())
        let canDecrease = state.selectedFontSize > AnnotationFont.minFontSize
        let canIncrease = state.selectedFontSize < AnnotationFont.maxFontSize

        return HStack(spacing: 1) {
            FontSizeStepButton(
                systemImage: "minus",
                isEnabled: canDecrease,
                tooltip: String(localized: "Decrease font size", comment: "Tooltip for decreasing annotation font size.")
            ) {
                state.stepFontSize(by: -2)
            }

            Menu {
                ForEach(AnnotationFont.fontSizePresets, id: \.self) { preset in
                    Toggle(isOn: Binding(
                        get: { abs(state.selectedFontSize - preset) < 0.5 },
                        set: { if $0 { state.selectFontSize(preset) } }
                    )) {
                        Text("\(Int(preset)) pt")
                    }
                }
            } label: {
                Text("\(currentSize)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(TalonUI.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 26, minHeight: 22)
                    .contentShape(Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help(String(localized: "Font size presets", comment: "Tooltip for annotation font size presets menu."))
            .accessibilityLabel(String(localized: "Font size \(currentSize) points", comment: "Accessibility label for annotation font size menu."))

            FontSizeStepButton(
                systemImage: "plus",
                isEnabled: canIncrease,
                tooltip: String(localized: "Increase font size", comment: "Tooltip for increasing annotation font size.")
            ) {
                state.stepFontSize(by: 2)
            }
        }
        .padding(2)
        .frame(height: 26)
        .background(TalonUI.surfaceRecessed, in: Capsule())
        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
        .clipShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private var strokeWidthPicker: some View {
        let activePreset = StrokeWidthPreset.nearest(to: state.strokeWidth)
        return HStack(spacing: 3) {
            ForEach(StrokeWidthPreset.allCases) { preset in
                let isSelected = activePreset == preset
                Button {
                    state.selectStrokeWidth(preset)
                } label: {
                    Circle()
                        .fill(isSelected ? TalonUI.primaryForeground : TalonUI.text.opacity(0.76))
                        .frame(width: preset.dotDiameter, height: preset.dotDiameter)
                        .frame(width: 24, height: 24)
                        .background {
                            if isSelected {
                                Circle().fill(TalonUI.primaryGradient)
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(preset.label)
                .accessibilityLabel(preset.label)
            }
        }
        .padding(2)
        .background(TalonUI.surfaceRecessed, in: Capsule())
        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
    }

    // MARK: - Main Floating Tool Dock

    private var toolDockBar: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.toolGroups.enumerated()), id: \.offset) { groupIndex, group in
                if groupIndex > 0 {
                    Rectangle()
                        .fill(TalonUI.hairline)
                        .frame(width: 1, height: 20)
                        .padding(.horizontal, 5)
                }
                ForEach(group) { tool in
                    TalonToolButton(
                        tool: tool,
                        isSelected: state.selectedTool == tool,
                        isVoiceActive: tool == .voiceCallout && state.voicePhase.isActive
                    ) {
                        state.selectTool(tool)
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(
            Capsule()
                .strokeBorder(TalonUI.hairline, lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.44 : 0.15), radius: 22, y: 8)
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Color Swatch & Tool Dock Buttons

private struct FontSizeStepButton: View {
    let systemImage: String
    let isEnabled: Bool
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(TalonUI.text)
                .frame(width: 22, height: 22)
                .background {
                    if isHovered && isEnabled {
                        Circle().fill(TalonUI.surfaceHover)
                    }
                }
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.34)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }
}

private struct ColorSwatchButton: View {
    let color: AnnotationColor
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color.swiftUIColor)
                    .frame(width: 17, height: 17)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                color.luminance > 0.78 ? Color.black.opacity(0.28) : Color.white.opacity(0.26),
                                lineWidth: 0.8
                            )
                    )
                    .scaleEffect(isHovered && !isSelected ? 1.12 : 1.0)

                if isSelected {
                    Circle()
                        .strokeBorder(TalonUI.text, lineWidth: 2)
                        .frame(width: 23, height: 23)
                }
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(color.displayName)
        .accessibilityLabel(color.displayName)
    }
}

private struct TalonToolButton: View {
    let tool: AnnotationTool
    let isSelected: Bool
    let isVoiceActive: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var isVoiceCallout: Bool { tool == .voiceCallout }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: tool.symbolName)
                    .font(.system(size: 13.5, weight: isSelected || isVoiceCallout ? .semibold : .medium))
                if isVoiceCallout {
                    Text(String(localized: "Voice", comment: "Compact toolbar label for the signature Voice Callout tool."))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, isVoiceCallout ? 11 : 0)
            .frame(minWidth: isVoiceCallout ? 74 : 34, minHeight: 32)
            .modifier(ToolCapsuleGlassModifier(
                isSelected: isSelected,
                isVoiceCallout: isVoiceCallout,
                isVoiceActive: isVoiceActive,
                isHovered: isHovered
            ))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isSelected)
        .help("\(tool.displayName) (\(tool.shortcutKey))")
        .accessibilityLabel("\(tool.displayName), shortcut \(tool.shortcutKey)")
    }

    private var foregroundColor: Color {
        if isVoiceActive {
            return .white
        }
        if isSelected {
            return isVoiceCallout ? TalonUI.text : TalonUI.primaryForeground
        }
        if isVoiceCallout {
            return TalonUI.amberText
        }
        return isHovered ? TalonUI.text : TalonUI.text.opacity(0.78)
    }
}

private struct ToolCapsuleGlassModifier: ViewModifier {
    let isSelected: Bool
    let isVoiceCallout: Bool
    let isVoiceActive: Bool
    let isHovered: Bool

    func body(content: Content) -> some View {
        if isVoiceActive {
            content
                .glassEffect(.regular.tint(TalonUI.crimson.opacity(0.70)).interactive(), in: .capsule)
                .background(TalonUI.crimson.opacity(0.88), in: .capsule)
                .shadow(color: TalonUI.crimson.opacity(0.40), radius: 8, y: 2)
        } else if isSelected {
            if isVoiceCallout {
                content
                    .glassEffect(.regular.tint(Color.corvanibAmber.opacity(0.32)).interactive(), in: .capsule)
                    .background(Color.corvanibAmber.opacity(0.24), in: .capsule)
                    .overlay(Capsule().strokeBorder(Color.corvanibAmber.opacity(0.70), lineWidth: 1))
            } else {
                content
                    .glassEffect(.regular.tint(Color.corvanibAccent.opacity(0.24)).interactive(), in: .capsule)
                    .background(TalonUI.primaryGradient, in: .capsule)
                    .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
            }
        } else if isVoiceCallout {
            content
                .glassEffect(.regular.tint(Color.corvanibAccent.opacity(0.24)).interactive(), in: .capsule)
                .background(isHovered ? TalonUI.amberFillHover : TalonUI.amberFill, in: .capsule)
                .overlay(Capsule().strokeBorder(TalonUI.amberStroke, lineWidth: 0.85))
        } else if isHovered {
            content
                .background(TalonUI.surfaceHover, in: .capsule)
        } else {
            content
        }
    }
}

// MARK: - Tool & Color Metadata

extension AnnotationTool {
    var symbolName: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .freehand: "pencil.tip"
        case .highlighter: "highlighter"
        case .text: "character.textbox"
        case .voiceCallout: "mic.fill"
        case .blur: "checkerboard.rectangle"
        case .spotlight: "sun.max"
        case .crop: "crop"
        }
    }

    var displayName: String {
        switch self {
        case .select: String(localized: "Select", comment: "Screenshot annotation Select tool.")
        case .arrow: String(localized: "Arrow", comment: "Screenshot annotation Arrow tool.")
        case .rectangle: String(localized: "Rectangle", comment: "Screenshot annotation Rectangle tool.")
        case .ellipse: String(localized: "Ellipse", comment: "Screenshot annotation Ellipse tool.")
        case .freehand: String(localized: "Pen", comment: "Screenshot annotation Pen tool.")
        case .highlighter: String(localized: "Highlighter", comment: "Screenshot annotation Highlighter tool.")
        case .text: String(localized: "Text", comment: "Screenshot annotation Text tool.")
        case .voiceCallout: String(localized: "Voice Callout", comment: "Screenshot annotation Voice Callout tool.")
        case .blur: String(localized: "Blur / Redact", comment: "Screenshot annotation Blur/Redact tool.")
        case .spotlight: String(localized: "Spotlight", comment: "Screenshot annotation Spotlight tool.")
        case .crop: String(localized: "Crop", comment: "Screenshot annotation Crop tool.")
        }
    }

    var shortcutKey: String {
        switch self {
        case .select: "V"
        case .arrow: "A"
        case .rectangle: "R"
        case .ellipse: "O"
        case .freehand: "P"
        case .highlighter: "H"
        case .text: "T"
        case .voiceCallout: "M"
        case .blur: "B"
        case .spotlight: "S"
        case .crop: "C"
        }
    }
}

private extension AnnotationColor {
    var displayName: String {
        switch self {
        case .coralRed: String(localized: "Coral Red", comment: "Annotation color name.")
        case .amber: String(localized: "Amber", comment: "Annotation color name.")
        case .emerald: String(localized: "Emerald", comment: "Annotation color name.")
        case .skyBlue: String(localized: "Sky Blue", comment: "Annotation color name.")
        case .violet: String(localized: "Violet", comment: "Annotation color name.")
        case .ink: String(localized: "Ink", comment: "Annotation color name.")
        case .white: String(localized: "White", comment: "Annotation color name.")
        case .highlighterYellow: String(localized: "Yellow", comment: "Annotation color name.")
        default: String(localized: "Color", comment: "Generic annotation color name.")
        }
    }
}
