import AppKit
import CorvanibCore
import SwiftUI

struct ScreenshotToolbar: View {
    @ObservedObject var state: ScreenshotEditorState
    let onSaveAs: () -> Void

    private static let primaryToolGroups: [[AnnotationTool]] = [
        [.select],
        [.arrow, .rectangle, .ellipse, .freehand, .highlighter],
        [.text, .voiceCallout],
        [.blur, .spotlight, .crop],
    ]

    var body: some View {
        VStack(spacing: 0) {
            primaryBar
            Divider().opacity(0.6)
            styleBar
            Divider().opacity(0.6)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: - Top Titlebar-Integrated Toolbar

    private var primaryBar: some View {
        HStack(spacing: 8) {
            // Reserve room for macOS traffic-light buttons in the full-size content titlebar.
            Color.clear
                .frame(width: 68, height: 1)

            toolPalette

            Spacer(minLength: 8)

            actionButtons
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
    }

    private var toolPalette: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.primaryToolGroups.enumerated()), id: \.offset) { groupIndex, group in
                if groupIndex > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.14))
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 4)
                }
                ForEach(group) { tool in
                    ToolButton(
                        tool: tool,
                        isSelected: state.selectedTool == tool,
                        isVoiceActive: tool == .voiceCallout && state.voicePhase.isActive
                    ) {
                        state.selectTool(tool)
                    }
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button {
                state.isPinned.toggle()
            } label: {
                Image(systemName: state.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(state.isPinned ? OB.primaryForeground : .primary)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(state.isPinned ? Color.corvanibAccent : Color.primary.opacity(0.06))
                    )
            }
            .buttonStyle(.plain)
            .help(
                state.isPinned
                    ? String(localized: "Unpin window", comment: "Tooltip to stop floating the screenshot editor above other windows.")
                    : String(localized: "Pin on top", comment: "Tooltip to float the screenshot editor above other windows.")
            )
            .accessibilityLabel(String(localized: "Pin on top", comment: "Accessibility label for the float-on-top toggle."))

            saveControl

            Button {
                state.copyToClipboard()
            } label: {
                Label(
                    String(localized: "Copy", comment: "Copy annotated screenshot to clipboard button."),
                    systemImage: "doc.on.doc"
                )
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(.primary.opacity(0.1), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .help(String(localized: "Copy PNG (⌘C)", comment: "Tooltip for copying the screenshot to clipboard."))

            Button {
                state.copyAndClose()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                    Text(String(localized: "Copy & Close", comment: "Primary button that copies the screenshot and closes the editor."))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(OB.primaryForeground)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(Color.corvanibAccent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(String(localized: "Copy & Close (⌘↵)", comment: "Tooltip for copying the screenshot and closing the editor."))
        }
    }

    private var saveControl: some View {
        HStack(spacing: 0) {
            Button {
                state.saveQuick()
            } label: {
                Label(
                    String(localized: "Save", comment: "Quick-save screenshot PNG button."),
                    systemImage: "square.and.arrow.down"
                )
                .font(.system(size: 12, weight: .medium))
                .padding(.leading, 9)
                .padding(.trailing, 6)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Save PNG (⌘S)", comment: "Tooltip for saving the screenshot directly to the screenshots folder."))

            Rectangle()
                .fill(.primary.opacity(0.12))
                .frame(width: 1, height: 16)

            Menu {
                Button(String(localized: "Save (⌘S)", comment: "Menu item to save screenshot to default folder.")) {
                    state.saveQuick()
                }
                Button(String(localized: "Save As… (⇧⌘S)", comment: "Menu item to open Save As panel for screenshot.")) {
                    onSaveAs()
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "Save options (⇧⌘S for Save As…)", comment: "Tooltip for Save menu chevron."))
        }
        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 0.75)
        )
    }

    // MARK: - Secondary Style & History Bar

    private var styleBar: some View {
        HStack(spacing: 12) {
            colorSwatches

            Rectangle()
                .fill(.primary.opacity(0.12))
                .frame(width: 1, height: 16)

            strokeWidthPicker

            Rectangle()
                .fill(.primary.opacity(0.12))
                .frame(width: 1, height: 16)

            undoRedoButtons

            Spacer(minLength: 8)

            contextualHint
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
    }

    private var colorSwatches: some View {
        HStack(spacing: 6) {
            ForEach(AnnotationColor.presets, id: \.self) { color in
                let isSelected = state.selectedColor == color
                Button {
                    state.selectColor(color)
                } label: {
                    ZStack {
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 15, height: 15)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        color.luminance > 0.8 ? Color.black.opacity(0.28) : Color.white.opacity(0.24),
                                        lineWidth: 0.75
                                    )
                            )
                        if isSelected {
                            Circle()
                                .strokeBorder(Color.corvanibAccent, lineWidth: 2)
                                .frame(width: 21, height: 21)
                        }
                    }
                    .frame(width: 21, height: 21)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(color.displayName)
                .accessibilityLabel(color.displayName)
            }
        }
    }

    private var strokeWidthPicker: some View {
        let activePreset = StrokeWidthPreset.nearest(to: state.strokeWidth)
        return HStack(spacing: 2) {
            ForEach(StrokeWidthPreset.allCases) { preset in
                let isSelected = activePreset == preset
                Button {
                    state.selectStrokeWidth(preset)
                } label: {
                    Circle()
                        .fill(isSelected ? OB.primaryForeground : Color.primary.opacity(0.75))
                        .frame(width: preset.dotDiameter, height: preset.dotDiameter)
                        .frame(width: 24, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? Color.corvanibAccent : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help(preset.label)
                .accessibilityLabel(preset.label)
            }
        }
        .padding(2)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var undoRedoButtons: some View {
        HStack(spacing: 2) {
            Button {
                state.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!state.canUndo)
            .opacity(state.canUndo ? 1 : 0.35)
            .help(String(localized: "Undo (⌘Z)", comment: "Tooltip for Undo annotation button."))

            Button {
                state.redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!state.canRedo)
            .opacity(state.canRedo ? 1 : 0.35)
            .help(String(localized: "Redo (⇧⌘Z)", comment: "Tooltip for Redo annotation button."))
        }
    }

    @ViewBuilder
    private var contextualHint: some View {
        if state.voicePhase.isRecording {
            HStack(spacing: 6) {
                Circle()
                    .fill(AnnotationColor.coralRed.swiftUIColor)
                    .frame(width: 7, height: 7)
                Text(String(localized: "Listening… click or press Space to stop", comment: "Toolbar hint shown while recording a voice annotation."))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        } else if state.selectedTool == .voiceCallout {
            HStack(spacing: 5) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(AnnotationColor.coralRed.swiftUIColor)
                let shortcut = state.dictationShortcutLabel
                Text(
                    shortcut.isEmpty
                        ? String(localized: "Click anywhere to drop a voice callout", comment: "Hint when the Voice Callout tool is selected.")
                        : String(localized: "Click to drop a voice callout · or press \(shortcut)", comment: "Hint when the Voice Callout tool is selected, showing the dictation hotkey.")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        } else if state.selectedTool == .crop {
            Text(String(localized: "Drag corners or edges to crop · Press Enter to apply", comment: "Hint when the Crop tool is active."))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        } else if state.selectedItemID != nil {
            Text(String(localized: "Drag to move · Double-click text to edit · Delete to remove", comment: "Hint when an annotation is selected."))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        } else {
            let size = state.document.effectiveRect.size
            Text("\(Int(size.width.rounded())) × \(Int(size.height.rounded()))")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Tool Button

private struct ToolButton: View {
    let tool: AnnotationTool
    let isSelected: Bool
    let isVoiceActive: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var isVoiceCallout: Bool { tool == .voiceCallout }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: tool.symbolName)
                    .font(.system(size: 12.5, weight: isSelected || isVoiceCallout ? .semibold : .medium))
                if isVoiceCallout {
                    Text(String(localized: "Voice", comment: "Compact toolbar label for the signature Voice Callout tool."))
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, isVoiceCallout ? 8 : 0)
            .frame(minWidth: isVoiceCallout ? 62 : 28, minHeight: 28)
            .background(backgroundShape)
            .overlay(borderOverlay)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(tool.displayName) (\(tool.shortcutKey))")
        .accessibilityLabel("\(tool.displayName), shortcut \(tool.shortcutKey)")
    }

    private var foregroundColor: Color {
        if isVoiceActive {
            return .white
        }
        if isSelected {
            return isVoiceCallout ? .white : OB.primaryForeground
        }
        if isVoiceCallout {
            return AnnotationColor.coralRed.swiftUIColor
        }
        return .primary
    }

    @ViewBuilder
    private var backgroundShape: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if isVoiceActive {
            shape.fill(AnnotationColor.coralRed.swiftUIColor)
        } else if isSelected {
            shape.fill(isVoiceCallout ? AnnotationColor.coralRed.swiftUIColor : Color.corvanibAccent)
        } else if isVoiceCallout {
            shape.fill(AnnotationColor.coralRed.swiftUIColor.opacity(isHovered ? 0.18 : 0.11))
        } else if isHovered {
            shape.fill(Color.primary.opacity(0.08))
        } else {
            shape.fill(Color.clear)
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        if isVoiceCallout && !isSelected && !isVoiceActive {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(AnnotationColor.coralRed.swiftUIColor.opacity(0.32), lineWidth: 0.75)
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
