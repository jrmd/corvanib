import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Talon Studio Design Tokens

enum TalonUI {
    static let stageBase = Color(red: 0.064, green: 0.066, blue: 0.078)
    static let stageVignetteCenter = Color(red: 0.145, green: 0.138, blue: 0.158).opacity(0.42)
    static let stageAmbientAmber = Color.corvanibAmber.opacity(0.06)

    static let headerFill = Color(red: 0.078, green: 0.080, blue: 0.094).opacity(0.95)
    static let dockFill = Color(red: 0.084, green: 0.087, blue: 0.104).opacity(0.93)
    static let inspectorFill = Color(red: 0.088, green: 0.091, blue: 0.109).opacity(0.92)

    static let surfacePill = Color.white.opacity(0.068)
    static let surfacePillHover = Color.white.opacity(0.12)
    static let surfaceRecessed = Color.black.opacity(0.28)
    static let hairline = Color.white.opacity(0.11)
    static let hairlineStrong = Color.white.opacity(0.18)

    static let boneText = Color.corvanibBone
    static let ashText = Color.corvanibAsh
    static let mutedText = Color.corvanibAsh.opacity(0.70)
    static let obsidianInk = Color(red: 0.055, green: 0.055, blue: 0.070)

    static let amberFill = Color.corvanibAmber.opacity(0.16)
    static let amberFillHover = Color.corvanibAmber.opacity(0.24)
    static let amberStroke = Color.corvanibAmber.opacity(0.44)
    static let amberText = Color(red: 0.945, green: 0.800, blue: 0.525)

    static let crimson = Color(red: 0.96, green: 0.32, blue: 0.36)
    static let selectionAccent = Color.corvanibAmber

    static let primaryGradient = LinearGradient(
        colors: [Color.corvanibBone, Color(red: 0.855, green: 0.835, blue: 0.812)],
        startPoint: .top,
        endPoint: .bottom
    )
}

// MARK: - Top Studio Header Bar

struct TalonTopBar: View {
    @ObservedObject var state: ScreenshotEditorState
    let liveCanvasRect: CGRect?
    let onSaveAs: () -> Void

    private var displayedRect: CGRect {
        if state.selectedTool == .crop, let draft = state.draftCropRect {
            return draft.standardized
        }
        return liveCanvasRect ?? state.document.effectiveRect
    }

    private var isCanvasExpanded: Bool {
        if state.selectedTool == .crop {
            return state.document.isExpanded
        }
        let rect = liveCanvasRect ?? state.document.effectiveRect
        let base = state.document.baseRect
        return rect.minX < base.minX - 0.5
            || rect.minY < base.minY - 0.5
            || rect.maxX > base.maxX + 0.5
            || rect.maxY > base.maxY + 0.5
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                // Reserve clean space for macOS traffic lights in the full-size content titlebar.
                Color.clear
                    .frame(width: 68, height: 1)

                brandCluster

                canvasMetricsCluster

                Spacer(minLength: 12)

                actionsCluster
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(
                ZStack {
                    TalonUI.headerFill
                    LinearGradient(
                        colors: [Color.white.opacity(0.045), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            )

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(height: 1)
        }
    }

    private var brandCluster: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.corvanibAmber.opacity(0.20), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(TalonUI.amberStroke, lineWidth: 0.75)
                PixelTalonIcon(size: 22)
            }
            .frame(width: 30, height: 30)

            Text(String(localized: "Talon", comment: "Brand title shown in the Talon screenshot editor header bar."))
                .font(.system(size: 14.5, weight: .bold))
                .tracking(-0.2)
                .foregroundStyle(TalonUI.boneText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var canvasMetricsCluster: some View {
        HStack(spacing: 6) {
            let size = displayedRect.size
            Text("\(Int(size.width.rounded())) × \(Int(size.height.rounded()))")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(TalonUI.ashText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(TalonUI.surfaceRecessed, in: Capsule())
                .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))

            if isCanvasExpanded {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(String(localized: "Expanded", comment: "Badge shown in Talon header when annotations expand the canvas beyond the original screenshot."))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(TalonUI.amberText)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(TalonUI.amberFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TalonUI.amberStroke, lineWidth: 0.75))
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.16), value: isCanvasExpanded)
    }

    private var actionsCluster: some View {
        HStack(spacing: 8) {
            undoRedoCluster

            pinButton

            saveSplitButton

            copyButton

            copyAndCloseButton
        }
        .layoutPriority(1)
    }

    private var undoRedoCluster: some View {
        HStack(spacing: 0) {
            HeaderIconButton(
                systemImage: "arrow.uturn.backward",
                isEnabled: state.canUndo,
                tooltip: String(localized: "Undo (⌘Z)", comment: "Tooltip for Undo annotation button.")
            ) {
                state.undo()
            }

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(width: 1, height: 15)

            HeaderIconButton(
                systemImage: "arrow.uturn.forward",
                isEnabled: state.canRedo,
                tooltip: String(localized: "Redo (⇧⌘Z)", comment: "Tooltip for Redo annotation button.")
            ) {
                state.redo()
            }
        }
        .background(TalonUI.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TalonUI.hairline, lineWidth: 0.75)
        )
    }

    private var pinButton: some View {
        TalonActionPillButton(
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
        TalonActionPillButton(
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
            state.copyAndClose()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                Text(String(localized: "Copy & Close", comment: "Primary button that copies the screenshot and closes the editor."))
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(TalonUI.obsidianInk)
            .padding(.horizontal, 13)
            .frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(TalonUI.primaryGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.75)
                            .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    )
            }
            .shadow(color: .black.opacity(0.34), radius: 8, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help(String(localized: "Copy & Close (⌘↵)", comment: "Tooltip for copying the screenshot and closing the editor."))
    }
}

// MARK: - Header Button Subcomponents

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
                .foregroundStyle(TalonUI.boneText)
                .frame(width: 29, height: 30)
                .background(isHovered && isEnabled ? TalonUI.surfacePillHover : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.34)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct TalonActionPillButton: View {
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
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(isHighlighted ? TalonUI.amberText : TalonUI.boneText)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isHighlighted
                            ? (isHovered ? TalonUI.amberFillHover : TalonUI.amberFill)
                            : (isHovered ? TalonUI.surfacePillHover : TalonUI.surfacePill)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isHighlighted ? TalonUI.amberStroke : TalonUI.hairline, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct TalonSaveSplitControl: View {
    let onQuickSave: () -> Void
    let onSaveAs: () -> Void

    @State private var isSaveHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onQuickSave) {
                HStack(spacing: 5.5) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(String(localized: "Save", comment: "Quick-save screenshot PNG button."))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(TalonUI.boneText)
                .padding(.leading, 10)
                .padding(.trailing, 8)
                .frame(height: 30)
                .background(isSaveHovered ? TalonUI.surfacePillHover : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .onHover { isSaveHovered = $0 }
            .help(String(localized: "Save PNG (⌘S)", comment: "Tooltip for saving the screenshot directly to the screenshots folder."))

            Rectangle()
                .fill(TalonUI.hairline)
                .frame(width: 1, height: 15)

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
                    .foregroundStyle(TalonUI.ashText)
                    .frame(width: 22, height: 30)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "Save options (⇧⌘S for Save As…)", comment: "Tooltip for Save menu chevron."))
        }
        .background(TalonUI.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TalonUI.hairline, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Floating Bottom Tool Dock & Contextual Inspector Pill

struct TalonBottomDock: View {
    @ObservedObject var state: ScreenshotEditorState

    private static let toolGroups: [[AnnotationTool]] = [
        [.select],
        [.arrow, .rectangle, .ellipse, .freehand, .highlighter],
        [.text, .voiceCallout],
        [.blur, .spotlight, .crop],
    ]

    private var showsStyleInspector: Bool {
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

    private var showsStrokePicker: Bool {
        switch state.selectedTool {
        case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .voiceCallout, .spotlight:
            return true
        case .select:
            guard let selected = state.selectedItem else { return false }
            switch selected.kind {
            case .text, .blur: return false
            default: return true
            }
        case .text, .blur, .crop:
            return false
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            contextualInspectorPill

            toolDockBar
        }
        .animation(.easeOut(duration: 0.16), value: state.selectedTool)
        .animation(.easeOut(duration: 0.16), value: state.selectedItemID)
        .animation(.easeOut(duration: 0.16), value: state.voicePhase)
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

            if showsStrokePicker {
                Rectangle()
                    .fill(TalonUI.hairline)
                    .frame(width: 1, height: 18)

                strokeWidthPicker
            }

            if state.selectedTool == .voiceCallout {
                Rectangle()
                    .fill(TalonUI.hairline)
                    .frame(width: 1, height: 18)

                voiceCalloutHint
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background {
            Capsule()
                .fill(TalonUI.inspectorFill)
                .overlay(
                    Capsule()
                        .strokeBorder(TalonUI.hairlineStrong, lineWidth: 0.85)
                )
        }
        .shadow(color: .black.opacity(0.42), radius: 16, y: 6)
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
                .foregroundStyle(TalonUI.boneText)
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TalonUI.boneText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(TalonUI.surfacePill, in: Capsule())
                        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
            }

            Button {
                state.cancelCrop()
            } label: {
                Text(String(localized: "Cancel", comment: "Cancel crop mode button."))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TalonUI.ashText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(TalonUI.surfacePill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.75))
            }
            .buttonStyle(.plain)

            Button {
                state.applyCrop()
            } label: {
                Text(String(localized: "Apply Crop", comment: "Confirm crop button."))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TalonUI.obsidianInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(TalonUI.primaryGradient, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background {
            Capsule()
                .fill(TalonUI.inspectorFill)
                .overlay(Capsule().strokeBorder(TalonUI.amberStroke, lineWidth: 0.9))
        }
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var recordingStatusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(TalonUI.crimson)
                .frame(width: 8, height: 8)
                .shadow(color: TalonUI.crimson.opacity(0.65), radius: 4)
            Text(String(localized: "Listening… click or press Space to stop", comment: "Dock hint shown while recording a voice annotation."))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TalonUI.boneText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(TalonUI.inspectorFill, in: Capsule())
        .overlay(Capsule().strokeBorder(TalonUI.crimson.opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.42), radius: 16, y: 6)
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
            .foregroundStyle(TalonUI.ashText)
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

    private var strokeWidthPicker: some View {
        let activePreset = StrokeWidthPreset.nearest(to: state.strokeWidth)
        return HStack(spacing: 3) {
            ForEach(StrokeWidthPreset.allCases) { preset in
                let isSelected = activePreset == preset
                Button {
                    state.selectStrokeWidth(preset)
                } label: {
                    Circle()
                        .fill(isSelected ? TalonUI.obsidianInk : TalonUI.boneText.opacity(0.76))
                        .frame(width: preset.dotDiameter, height: preset.dotDiameter)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(isSelected ? Color.corvanibBone : Color.clear)
                        )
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
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(TalonUI.dockFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.9
                        )
                )
        }
        .shadow(color: .black.opacity(0.52), radius: 24, y: 10)
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Color Swatch & Tool Dock Buttons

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
                        .strokeBorder(Color.corvanibBone, lineWidth: 2)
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
            .padding(.horizontal, isVoiceCallout ? 10 : 0)
            .frame(minWidth: isVoiceCallout ? 72 : 34, minHeight: 32)
            .background(backgroundShape)
            .overlay(borderOverlay)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.easeOut(duration: 0.14), value: isSelected)
        .help("\(tool.displayName) (\(tool.shortcutKey))")
        .accessibilityLabel("\(tool.displayName), shortcut \(tool.shortcutKey)")
    }

    private var foregroundColor: Color {
        if isVoiceActive {
            return .white
        }
        if isSelected {
            return TalonUI.obsidianInk
        }
        if isVoiceCallout {
            return TalonUI.amberText
        }
        return isHovered ? TalonUI.boneText : TalonUI.boneText.opacity(0.84)
    }

    @ViewBuilder
    private var backgroundShape: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if isVoiceActive {
            shape.fill(TalonUI.crimson)
                .shadow(color: TalonUI.crimson.opacity(0.45), radius: 8, y: 2)
        } else if isSelected {
            if isVoiceCallout {
                shape.fill(
                    LinearGradient(
                        colors: [Color(red: 0.92, green: 0.76, blue: 0.48), Color.corvanibAmber],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: Color.corvanibAmber.opacity(0.35), radius: 8, y: 2)
            } else {
                shape.fill(TalonUI.primaryGradient)
                    .shadow(color: .black.opacity(0.30), radius: 6, y: 2)
            }
        } else if isVoiceCallout {
            shape.fill(isHovered ? TalonUI.amberFillHover : TalonUI.amberFill)
        } else if isHovered {
            shape.fill(TalonUI.surfacePillHover)
        } else {
            shape.fill(Color.clear)
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        if isVoiceCallout && !isSelected && !isVoiceActive {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TalonUI.amberStroke, lineWidth: 0.85)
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
