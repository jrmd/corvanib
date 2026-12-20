import AppKit
import Combine
import CorvanibCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Voice Bridge Contract

@MainActor
protocol ScreenshotVoiceBridge: AnyObject {
    var isRecordingVoiceAnnotation: Bool { get }
    var isTranscribingVoiceAnnotation: Bool { get }
    var voiceAudioLevel: Float { get }
    var dictationShortcutLabel: String { get }
    func startVoiceAnnotation(
        onComplete: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    )
    func stopVoiceAnnotation()
    func cancelVoiceAnnotation()
}

// MARK: - Session Controller

@MainActor
final class ScreenshotSessionController: ObservableObject {
    @Published private(set) var hasActiveEditor = false
    @Published private(set) var isCapturing = false

    private weak var voiceBridge: ScreenshotVoiceBridge?
    private let saveDirectoryProvider: () -> URL
    private let onEditorVisibilityChanged: @MainActor (Bool) -> Void
    private let onCaptureOverlayPresented: @MainActor () -> Void
    private let onCaptureCompleted: @MainActor (CapturedScreenshot) -> Void
    private let onCaptureExported: @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void

    private var captureCoordinator: ScreenshotCaptureCoordinator?
    private var captureTask: Task<Void, Never>?
    private var editorWindowController: ScreenshotEditorWindowController?
    private var editorState: ScreenshotEditorState?

    init(
        voiceBridge: ScreenshotVoiceBridge,
        saveDirectoryProvider: @escaping () -> URL,
        onEditorVisibilityChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        onCaptureOverlayPresented: @escaping @MainActor () -> Void = {},
        onCaptureCompleted: @escaping @MainActor (CapturedScreenshot) -> Void = { _ in },
        onCaptureExported: @escaping @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void = { _, _, _, _, _ in }
    ) {
        self.voiceBridge = voiceBridge
        self.saveDirectoryProvider = saveDirectoryProvider
        self.onEditorVisibilityChanged = onEditorVisibilityChanged
        self.onCaptureOverlayPresented = onCaptureOverlayPresented
        self.onCaptureCompleted = onCaptureCompleted
        self.onCaptureExported = onCaptureExported
    }

    func startCapture(mode: ScreenshotCaptureMode = .region, waitForMenuDismissal: Bool = false) {
        cancelCapture()
        isCapturing = true

        let coordinator = ScreenshotCaptureCoordinator()
        captureCoordinator = coordinator

        captureTask = Task { @MainActor [weak self] in
            let onPresented = self?.onCaptureOverlayPresented
            let result = await coordinator.capture(
                initialMode: mode,
                waitForMenuDismissal: waitForMenuDismissal,
                onOverlayPresented: onPresented
            )
            guard let self else { return }
            guard self.captureCoordinator === coordinator else { return }
            self.captureCoordinator = nil
            self.captureTask = nil
            self.isCapturing = false

            switch result {
            case .success(let captured):
                self.onCaptureCompleted(captured)
                self.openEditor(with: captured)
            case .failure(.permissionDenied):
                ScreenshotPermissionPrompt.showDeniedAlert()
            case .failure(.accessibilityDenied):
                ScreenshotPermissionPrompt.showAccessibilityDeniedAlert()
            case .failure(.cancelled):
                break
            case .failure(.captureFailed(let message)):
                self.presentCaptureFailure(message)
            }
        }
    }

    func cancelCapture() {
        captureTask?.cancel()
        captureTask = nil
        captureCoordinator?.cancel()
        captureCoordinator = nil
        isCapturing = false
    }

    func openEditor(with screenshot: CapturedScreenshot) {
        editorState?.cancelVoiceAnnotationIfNeeded()

        let state = ScreenshotEditorState(
            screenshot: screenshot,
            voiceBridge: voiceBridge,
            saveDirectoryProvider: saveDirectoryProvider,
            onRequestClose: { [weak self] in
                self?.closeEditor()
            },
            onExported: onCaptureExported
        )
        editorState = state

        if let existing = editorWindowController {
            existing.replaceState(state)
            existing.showWindow()
        } else {
            let controller = ScreenshotEditorWindowController(
                state: state,
                onVisibilityChanged: { [weak self] visible in
                    guard let self else { return }
                    self.hasActiveEditor = visible
                    if !visible {
                        self.editorState?.cancelVoiceAnnotationIfNeeded()
                        self.editorState = nil
                        self.editorWindowController = nil
                    }
                    self.onEditorVisibilityChanged(visible)
                }
            )
            editorWindowController = controller
            controller.showWindow()
        }
    }

    var isEditorKeyWindow: Bool {
        editorWindowController?.isEditorKeyWindow ?? false
    }

    func focusEditor(from sourceApp: NSRunningApplication? = nil) {
        editorWindowController?.focusWindow(from: sourceApp)
    }

    func closeEditor() {
        editorState?.cancelVoiceAnnotationIfNeeded()
        editorWindowController?.closeWindow()
    }

    /// Called by AppController when user presses/releases the global dictation hotkey while the screenshot editor is key.
    /// Returns true if the editor consumed the event (e.g. voiceCallout tool active, or editing a text/callout annotation, or actively recording a voice annotation).
    func handleGlobalDictationHotkey(pressed: Bool) -> Bool {
        guard hasActiveEditor,
              let state = editorState,
              let windowController = editorWindowController else {
            return false
        }
        return state.handleGlobalDictationHotkey(
            pressed: pressed,
            editorIsKey: windowController.isEditorKeyWindow
        )
    }

    private func presentCaptureFailure(_ message: String) {
        if let state = editorState, hasActiveEditor {
            state.showToast(message, systemImage: "exclamationmark.triangle.fill", isError: true)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Screenshot Failed",
            comment: "Title of alert shown when a screenshot capture fails unexpectedly."
        )
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK", comment: "Dismiss button for screenshot failure alert."))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - Persistent Talon Typography Defaults

enum TalonTypographyDefaults {
    static let fontKey = "talonDefaultFont"
    static let fontSizeKey = "talonDefaultFontSize"
    static let didChangeNotification = Notification.Name("CorvanibTalonTypographyDefaultsDidChange")

    static func loadFont() -> AnnotationFont {
        if let raw = UserDefaults.standard.string(forKey: fontKey),
           let font = AnnotationFont(rawValue: raw) {
            return font
        }
        return .system
    }

    static func loadFontSize() -> CGFloat {
        if let number = UserDefaults.standard.object(forKey: fontSizeKey) as? NSNumber {
            return AnnotationFont.clampedFontSize(CGFloat(number.doubleValue))
        }
        return AnnotationFont.defaultFontSize
    }

    @MainActor
    static func save(font: AnnotationFont) {
        UserDefaults.standard.set(font.rawValue, forKey: fontKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    @MainActor
    static func save(fontSize: CGFloat) {
        let clamped = AnnotationFont.clampedFontSize(fontSize)
        UserDefaults.standard.set(Double(clamped), forKey: fontSizeKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}

// MARK: - Editor State

enum StrokeWidthPreset: CaseIterable, Identifiable, Equatable {
    case thin
    case medium
    case thick

    var id: CGFloat { width }

    var width: CGFloat {
        switch self {
        case .thin: 2.0
        case .medium: 3.5
        case .thick: 6.0
        }
    }

    var label: String {
        switch self {
        case .thin: String(localized: "Thin", comment: "Thin annotation stroke width preset.")
        case .medium: String(localized: "Medium", comment: "Medium annotation stroke width preset.")
        case .thick: String(localized: "Thick", comment: "Thick annotation stroke width preset.")
        }
    }

    var dotDiameter: CGFloat {
        switch self {
        case .thin: 5
        case .medium: 8
        case .thick: 11
        }
    }

    static func nearest(to width: CGFloat) -> StrokeWidthPreset {
        allCases.min { abs($0.width - width) < abs($1.width - width) } ?? .medium
    }
}

struct EditorToast: Equatable {
    let id = UUID()
    let message: String
    let systemImage: String
    let isError: Bool
}

enum VoiceAnnotationPhase: Equatable {
    case idle
    case recording(itemID: UUID, isNewCallout: Bool)
    case transcribing(itemID: UUID, isNewCallout: Bool)

    var activeItemID: UUID? {
        switch self {
        case .idle: nil
        case .recording(let id, _), .transcribing(let id, _): id
        }
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isTranscribing: Bool {
        if case .transcribing = self { return true }
        return false
    }

    var isActive: Bool {
        self != .idle
    }
}

enum CanvasZoomMode: Equatable {
    /// Fits the whole image when aspect ratio <= 2.0, otherwise fits width and starts at the top.
    case auto
    case fitAll
    case fitWidth
    case custom(CGFloat)
}

@MainActor
final class ScreenshotEditorState: ObservableObject {
    let screenshot: CapturedScreenshot
    private weak var voiceBridge: ScreenshotVoiceBridge?
    private let saveDirectoryProvider: () -> URL
    private let onRequestClose: () -> Void
    private let onExported: @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void

    @Published var history: AnnotationHistory
    @Published var selectedTool: AnnotationTool = .arrow
    @Published var selectedColor: AnnotationColor = .coralRed
    @Published var strokeWidth: CGFloat = StrokeWidthPreset.medium.width
    @Published var selectedFont: AnnotationFont
    @Published var selectedFontSize: CGFloat
    @Published var selectedItemID: UUID?
    @Published var editingTextItemID: UUID?
    @Published var editingTextDraft: String = ""
    @Published var draftCropRect: CGRect?
    @Published var isPinned: Bool = false
    @Published var voicePhase: VoiceAnnotationPhase = .idle
    @Published var toast: EditorToast?
    @Published var zoomMode: CanvasZoomMode = .auto
    @Published var scrollOffset: CGPoint = .zero

    /// Last known cursor location in document coordinates for hotkey-triggered voice callouts.
    var lastHoverDocumentPoint: CGPoint?
    /// Updated by `ScreenshotCanvasView` during layout so zoom/scroll commands know current bounds.
    var lastRenderedScale: CGFloat = 1.0
    var lastMaxScroll: CGSize = .zero
    var lastAvailableStageHeight: CGFloat = 500
    private var isCopying = false

    private var lastStandardColor: AnnotationColor = .coralRed
    private var lastHighlighterColor: AnnotationColor = .highlighterYellow

    private var editingTextBeforeDoc: AnnotationDocument?
    private var editingTextIsNewItem = false

    private var voiceBeforeDoc: AnnotationDocument?
    private var voicePreviousText = ""
    private var voiceAppending = false
    private var voiceStartedViaHotkey = false
    private var hotkeyPressStart: Date?
    private var hotkeyConsumedDown = false

    private var toastTask: Task<Void, Never>?
    private var typographyDefaultsCancellable: AnyCancellable?

    init(
        screenshot: CapturedScreenshot,
        voiceBridge: ScreenshotVoiceBridge?,
        saveDirectoryProvider: @escaping () -> URL,
        onRequestClose: @escaping () -> Void,
        onExported: @escaping @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void = { _, _, _, _, _ in }
    ) {
        self.screenshot = screenshot
        self.voiceBridge = voiceBridge
        self.saveDirectoryProvider = saveDirectoryProvider
        self.onRequestClose = onRequestClose
        self.onExported = onExported
        self.selectedFont = TalonTypographyDefaults.loadFont()
        self.selectedFontSize = TalonTypographyDefaults.loadFontSize()
        self.history = AnnotationHistory(initial: AnnotationDocument(canvasSize: screenshot.logicalSize))
        self.typographyDefaultsCancellable = NotificationCenter.default
            .publisher(for: TalonTypographyDefaults.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncTypographyFromDefaultsIfIdle()
                }
            }
        if let notice = screenshot.notice, !notice.isEmpty {
            showToast(notice, systemImage: "info.circle.fill", isError: false)
        }
    }

    // MARK: - Zoom & Scroll

    func zoomIn() {
        let next = min(4.0, max(0.05, lastRenderedScale * 1.25))
        zoomMode = .custom(next)
    }

    func zoomOut() {
        let next = min(4.0, max(0.10, lastRenderedScale / 1.25))
        zoomMode = .custom(next)
    }

    func setCustomZoom(_ scale: CGFloat) {
        let clamped = min(4.0, max(0.10, scale))
        zoomMode = .custom(clamped)
    }

    func resetZoom() {
        zoomMode = .auto
        scrollOffset = .zero
    }

    func zoomFitAll() {
        zoomMode = .fitAll
        scrollOffset = .zero
    }

    func zoomFitWidth() {
        zoomMode = .fitWidth
        scrollOffset = .zero
    }

    func zoomActualSize() {
        zoomMode = .custom(1.0)
    }

    func cycleZoomPreset() {
        switch zoomMode {
        case .auto:
            let isTall = (document.effectiveRect.height / max(1, document.effectiveRect.width)) > 2.0
            zoomMode = isTall ? .fitAll : .custom(1.0)
            scrollOffset = .zero
        case .fitWidth:
            zoomMode = .fitAll
            scrollOffset = .zero
        case .fitAll:
            zoomMode = .custom(1.0)
        case .custom:
            zoomMode = .auto
            scrollOffset = .zero
        }
    }

    func scrollBy(dx: CGFloat, dy: CGFloat) {
        let nextX = min(max(0, scrollOffset.x + dx), max(0, lastMaxScroll.width))
        let nextY = min(max(0, scrollOffset.y + dy), max(0, lastMaxScroll.height))
        let next = CGPoint(x: nextX, y: nextY)
        if abs(next.x - scrollOffset.x) > 0.01 || abs(next.y - scrollOffset.y) > 0.01 {
            scrollOffset = next
        }
    }

    func scrollToTop() {
        scrollOffset = CGPoint(x: scrollOffset.x, y: 0)
    }

    func scrollToBottom() {
        scrollOffset = CGPoint(x: scrollOffset.x, y: max(0, lastMaxScroll.height))
    }

    func scrollPage(direction: CGFloat) {
        let step = max(120, lastAvailableStageHeight * 0.85) * direction
        scrollBy(dx: 0, dy: step)
    }

    var document: AnnotationDocument { history.current }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }
    var dictationShortcutLabel: String { voiceBridge?.dictationShortcutLabel ?? "" }

    /// Live microphone RMS level read directly at 60fps by `DitheredAudioWave` and `VoiceAnchorPulseView`
    /// without publishing periodic view-tree invalidations.
    var currentVoiceAudioLevel: Float {
        voicePhase.isRecording ? (voiceBridge?.voiceAudioLevel ?? 0) : 0
    }

    var selectedItem: AnnotationItem? {
        guard let selectedItemID else { return nil }
        return document.items.first { $0.id == selectedItemID }
    }

    // MARK: - Tool & Style Selection

    func selectTool(_ tool: AnnotationTool) {
        guard tool != selectedTool else { return }

        if editingTextItemID != nil {
            commitEditingText()
        }
        if voicePhase.isRecording {
            stopVoiceAnnotation()
        }

        let previousTool = selectedTool
        if previousTool == .crop {
            draftCropRect = nil
        }

        selectedTool = tool

        if tool == .highlighter && previousTool != .highlighter {
            lastStandardColor = selectedColor
            selectedColor = lastHighlighterColor
        } else if previousTool == .highlighter && tool != .highlighter {
            lastHighlighterColor = selectedColor
            selectedColor = lastStandardColor
        }

        if tool == .crop {
            selectedItemID = nil
            draftCropRect = document.cropRect ?? document.contentBounds
        } else if tool != .select {
            selectedItemID = nil
            restoreDefaultTypography()
        }
    }

    func selectColor(_ color: AnnotationColor) {
        selectedColor = color
        if selectedTool == .highlighter {
            lastHighlighterColor = color
        } else {
            lastStandardColor = color
        }

        if let id = editingTextItemID ?? selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == id }),
           document.items[index].color != color {
            var next = document
            next.items[index].color = color
            if editingTextItemID == id {
                history.replaceCurrent(next)
            } else {
                history.push(next)
            }
        }
    }

    func selectStrokeWidth(_ preset: StrokeWidthPreset) {
        strokeWidth = preset.width

        if let id = selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == id }),
           document.items[index].strokeWidth != preset.width {
            var next = document
            next.items[index].strokeWidth = preset.width
            history.push(next)
        }
    }

    func selectFont(_ font: AnnotationFont) {
        selectedFont = font
        TalonTypographyDefaults.save(font: font)
        applyTypographyToActiveItem(font: font, fontSize: nil)
    }

    func selectFontSize(_ size: CGFloat) {
        let clamped = AnnotationFont.clampedFontSize(size)
        selectedFontSize = clamped
        TalonTypographyDefaults.save(fontSize: clamped)
        applyTypographyToActiveItem(font: nil, fontSize: clamped)
    }

    func stepFontSize(by delta: CGFloat) {
        selectFontSize(selectedFontSize + delta)
    }

    func selectItem(_ id: UUID?) {
        if editingTextItemID != nil && editingTextItemID != id {
            commitEditingText()
        }
        selectedItemID = id
        if let id, let item = document.items.first(where: { $0.id == id }) {
            selectedColor = item.color
            strokeWidth = item.strokeWidth
            switch item.kind {
            case .text, .callout:
                selectedFont = item.font
                selectedFontSize = item.fontSize
            default:
                break
            }
        } else {
            restoreDefaultTypography()
        }
    }

    private func applyTypographyToActiveItem(font: AnnotationFont?, fontSize: CGFloat?) {
        guard let targetID = editingTextItemID ?? selectedItemID,
              let item = document.items.first(where: { $0.id == targetID }) else {
            return
        }
        switch item.kind {
        case .text, .callout:
            let updated = document.updatedStyle(itemID: targetID, font: font, fontSize: fontSize)
            guard updated != document else { return }
            if editingTextItemID == targetID {
                history.replaceCurrent(updated)
            } else {
                history.push(updated)
            }
        default:
            break
        }
    }

    private func restoreDefaultTypography() {
        let defaultFont = TalonTypographyDefaults.loadFont()
        let defaultSize = TalonTypographyDefaults.loadFontSize()
        if selectedFont != defaultFont { selectedFont = defaultFont }
        if selectedFontSize != defaultSize { selectedFontSize = defaultSize }
    }

    private func syncTypographyFromDefaultsIfIdle() {
        if editingTextItemID != nil { return }
        if let item = selectedItem {
            switch item.kind {
            case .text, .callout: return
            default: break
            }
        }
        restoreDefaultTypography()
    }

    // MARK: - Document Mutations

    func addItem(_ item: AnnotationItem, select: Bool = false) {
        var next = document
        next.items.append(item)
        history.push(next)
        if select {
            selectedItemID = item.id
        }
    }

    func deleteSelected() {
        guard editingTextItemID == nil, let id = selectedItemID else { return }
        if voicePhase.activeItemID == id {
            cancelVoiceAnnotation()
            return
        }
        history.push(document.removing(itemID: id))
        selectedItemID = nil
    }

    func undo() {
        if editingTextItemID != nil {
            commitEditingText()
        }
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        history.undo()
        reconcileAfterHistoryStep()
    }

    func redo() {
        if editingTextItemID != nil {
            commitEditingText()
        }
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        history.redo()
        reconcileAfterHistoryStep()
    }

    private func reconcileAfterHistoryStep() {
        if let selectedItemID, let item = document.items.first(where: { $0.id == selectedItemID }) {
            selectedColor = item.color
            strokeWidth = item.strokeWidth
            switch item.kind {
            case .text, .callout:
                selectedFont = item.font
                selectedFontSize = item.fontSize
            default:
                break
            }
        } else {
            self.selectedItemID = nil
            restoreDefaultTypography()
        }
        if selectedTool == .crop {
            draftCropRect = document.cropRect ?? document.contentBounds
        }
    }

    // MARK: - Inline Text Editing

    func createTextAnnotation(at origin: CGPoint) {
        if editingTextItemID != nil {
            commitEditingText()
        }
        let defaultFont = TalonTypographyDefaults.loadFont()
        let defaultSize = TalonTypographyDefaults.loadFontSize()
        selectedFont = defaultFont
        selectedFontSize = defaultSize

        let base = document.baseRect
        let availableWidth: CGFloat
        if origin.x >= base.minX && origin.x < base.maxX - 180 {
            availableWidth = min(320, base.maxX - origin.x - 12)
        } else {
            availableWidth = 280
        }
        let item = AnnotationItem(
            kind: .text(origin: origin, text: "", maxWidth: availableWidth),
            color: selectedColor,
            strokeWidth: strokeWidth,
            fontSize: defaultSize,
            font: defaultFont
        )
        let before = document
        var next = document
        next.items.append(item)
        history.replaceCurrent(next)
        selectedItemID = item.id
        editingTextBeforeDoc = before
        editingTextIsNewItem = true
        editingTextDraft = ""
        editingTextItemID = item.id
    }

    func beginEditingText(itemID: UUID) {
        if editingTextItemID == itemID { return }
        if editingTextItemID != nil {
            commitEditingText()
        }
        guard let item = document.items.first(where: { $0.id == itemID }) else { return }
        let existingText: String
        switch item.kind {
        case .text(_, let text, _):
            existingText = text
        case .callout(_, _, let text, _):
            existingText = text
        default:
            return
        }
        selectedItemID = itemID
        selectedColor = item.color
        selectedFont = item.font
        selectedFontSize = item.fontSize
        editingTextBeforeDoc = document
        editingTextIsNewItem = false
        editingTextDraft = existingText
        editingTextItemID = itemID
    }

    func updateEditingText(_ text: String) {
        guard let id = editingTextItemID else { return }
        editingTextDraft = text
        history.replaceCurrent(document.updatedText(itemID: id, text: text))
    }

    func commitEditingText() {
        guard let id = editingTextItemID else { return }
        if voicePhase.activeItemID == id && voicePhase.isRecording {
            stopVoiceAnnotation()
        }

        let before = editingTextBeforeDoc ?? document
        let isNew = editingTextIsNewItem
        let trimmed = editingTextDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        editingTextItemID = nil
        editingTextBeforeDoc = nil
        editingTextIsNewItem = false

        // If voice transcription is still in flight for this empty item, keep it alive
        // until transcription finishes (restoring `before` if it ends empty, errors, or cancels).
        if trimmed.isEmpty, case .transcribing(let activeID, _) = voicePhase, activeID == id {
            voicePhase = .transcribing(itemID: id, isNewCallout: true)
            voiceBeforeDoc = before
            return
        }

        guard let item = document.items.first(where: { $0.id == id }) else { return }

        if trimmed.isEmpty {
            switch item.kind {
            case .text:
                if isNew {
                    history.replaceCurrent(before)
                } else {
                    history.commitDrag(before: before, after: before.removing(itemID: id))
                }
                if selectedItemID == id { selectedItemID = nil }
            case .callout:
                if isNew {
                    history.replaceCurrent(before)
                    if selectedItemID == id { selectedItemID = nil }
                } else {
                    history.commitDrag(before: before, after: document)
                }
            default:
                break
            }
            return
        }

        history.commitDrag(before: before, after: document)
    }

    func cancelEditingText() {
        guard let id = editingTextItemID else { return }
        if voicePhase.activeItemID == id && voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if let before = editingTextBeforeDoc {
            history.replaceCurrent(before)
        }
        if editingTextIsNewItem && selectedItemID == id {
            selectedItemID = nil
        }
        editingTextItemID = nil
        editingTextBeforeDoc = nil
        editingTextIsNewItem = false
        editingTextDraft = ""
    }

    // MARK: - Voice Callouts & Inline Voice Dictation

    func dropVoiceCallout(at anchor: CGPoint, viaHotkey: Bool = false) {
        if voicePhase.isRecording {
            stopVoiceAnnotation()
            return
        }
        if voicePhase.isTranscribing {
            return
        }
        if editingTextItemID != nil {
            commitEditingText()
        }

        let defaultFont = TalonTypographyDefaults.loadFont()
        let defaultSize = TalonTypographyDefaults.loadFontSize()
        selectedFont = defaultFont
        selectedFontSize = defaultSize

        let labelOrigin = smartCalloutLabelOrigin(
            for: anchor,
            estimatedSize: CGSize(width: 210, height: 42),
            inside: document.baseRect
        )
        let number = document.nextCalloutNumber()
        let item = AnnotationItem(
            kind: .callout(anchor: anchor, labelOrigin: labelOrigin, text: "", number: number),
            color: selectedColor,
            strokeWidth: strokeWidth,
            fontSize: defaultSize,
            font: defaultFont
        )

        let before = document
        var next = document
        next.items.append(item)
        history.replaceCurrent(next)
        selectedItemID = item.id

        startVoiceRecording(
            itemID: item.id,
            isNewCallout: true,
            appending: false,
            previousText: "",
            beforeDoc: before,
            viaHotkey: viaHotkey
        )
    }

    func toggleVoiceDictationForItem(_ itemID: UUID, viaHotkey: Bool = false) {
        if voicePhase.isRecording {
            stopVoiceAnnotation()
            return
        }
        if voicePhase.isTranscribing {
            return
        }
        guard let item = document.items.first(where: { $0.id == itemID }) else { return }
        let existingText: String
        switch item.kind {
        case .text(_, let text, _), .callout(_, _, let text, _):
            existingText = text
        default:
            return
        }

        let beforeDoc = (editingTextItemID == itemID) ? (editingTextBeforeDoc ?? document) : document
        startVoiceRecording(
            itemID: itemID,
            isNewCallout: false,
            appending: !existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            previousText: existingText,
            beforeDoc: beforeDoc,
            viaHotkey: viaHotkey
        )
    }

    func stopVoiceAnnotation() {
        guard case .recording(let itemID, let isNewCallout) = voicePhase else { return }
        voicePhase = .transcribing(itemID: itemID, isNewCallout: isNewCallout)
        voiceBridge?.stopVoiceAnnotation()
    }

    func cancelVoiceAnnotation() {
        guard voicePhase.isActive else { return }
        let wasNewCallout: Bool
        let activeID: UUID
        switch voicePhase {
        case .recording(let id, let isNew), .transcribing(let id, let isNew):
            activeID = id
            wasNewCallout = isNew
        case .idle:
            return
        }

        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil
        voiceBridge?.cancelVoiceAnnotation()

        if wasNewCallout, let before = voiceBeforeDoc {
            history.replaceCurrent(before)
            if selectedItemID == activeID {
                selectedItemID = nil
            }
        }
        voiceBeforeDoc = nil
    }

    func cancelVoiceAnnotationIfNeeded() {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
    }

    private func startVoiceRecording(
        itemID: UUID,
        isNewCallout: Bool,
        appending: Bool,
        previousText: String,
        beforeDoc: AnnotationDocument,
        viaHotkey: Bool
    ) {
        voiceBeforeDoc = beforeDoc
        voicePreviousText = previousText
        voiceAppending = appending
        voiceStartedViaHotkey = viaHotkey
        voicePhase = .recording(itemID: itemID, isNewCallout: isNewCallout)

        voiceBridge?.startVoiceAnnotation(
            onComplete: { [weak self] transcript in
                self?.handleVoiceComplete(itemID: itemID, transcript: transcript)
            },
            onError: { [weak self] message in
                self?.handleVoiceError(itemID: itemID, message: message)
            },
            onCancel: { [weak self] in
                self?.handleVoiceCancelled(itemID: itemID)
            }
        )
    }

    private func handleVoiceComplete(itemID: UUID, transcript: String) {
        guard voicePhase.activeItemID == itemID else { return }
        let isNewCallout: Bool
        switch voicePhase {
        case .recording(_, let isNew), .transcribing(_, let isNew):
            isNewCallout = isNew
        case .idle:
            return
        }

        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil

        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = voiceBeforeDoc
        let prevText = voicePreviousText
        let shouldAppend = voiceAppending
        voiceBeforeDoc = nil

        guard !cleaned.isEmpty else {
            if isNewCallout, let before {
                history.replaceCurrent(before)
                if selectedItemID == itemID { selectedItemID = nil }
            }
            showToast(
                String(localized: "No speech detected", comment: "Toast message when a voice annotation finishes with no transcript."),
                systemImage: "mic.slash",
                isError: false
            )
            return
        }

        let merged: String
        if shouldAppend && !prevText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let needsSpace = !(prevText.hasSuffix(" ") || prevText.hasSuffix("\n"))
            merged = prevText + (needsSpace ? " " : "") + cleaned
        } else {
            merged = cleaned
        }

        var updated = document.updatedText(itemID: itemID, text: merged)
        // For newly dropped callouts inside the base screenshot, pick a cleaner quadrant if one fits
        // inside the screenshot; otherwise let the auto-expanding canvas grow naturally around the bubble.
        if isNewCallout,
           let item = updated.items.first(where: { $0.id == itemID }),
           case .callout(let anchor, _, _, _) = item.kind,
           updated.baseRect.contains(anchor),
           let bubble = updated.calloutBubbleRect(for: item) {
            let safeBase = updated.baseRect.insetBy(dx: 8, dy: 8)
            if !safeBase.contains(bubble) {
                let adjustedOrigin = smartCalloutLabelOrigin(for: anchor, estimatedSize: bubble.size, inside: updated.baseRect)
                updated = updated.updatedCallout(itemID: itemID, labelOrigin: adjustedOrigin)
            }
        }

        if editingTextItemID == itemID {
            editingTextDraft = merged
            history.replaceCurrent(updated)
        } else if let before {
            history.commitDrag(before: before, after: updated)
        } else {
            history.push(updated)
        }
    }

    private func handleVoiceError(itemID: UUID, message: String) {
        guard voicePhase.activeItemID == itemID else { return }
        let isNewCallout: Bool
        switch voicePhase {
        case .recording(_, let isNew), .transcribing(_, let isNew):
            isNewCallout = isNew
        case .idle:
            return
        }

        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil

        if isNewCallout, let before = voiceBeforeDoc {
            history.replaceCurrent(before)
            if selectedItemID == itemID { selectedItemID = nil }
        }
        voiceBeforeDoc = nil
        showToast(message, systemImage: "exclamationmark.triangle.fill", isError: true)
    }

    private func handleVoiceCancelled(itemID: UUID) {
        guard voicePhase.activeItemID == itemID else { return }
        let isNewCallout: Bool
        switch voicePhase {
        case .recording(_, let isNew), .transcribing(_, let isNew):
            isNewCallout = isNew
        case .idle:
            return
        }

        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil

        if isNewCallout, let before = voiceBeforeDoc {
            history.replaceCurrent(before)
            if selectedItemID == itemID { selectedItemID = nil }
        }
        voiceBeforeDoc = nil
    }

    // MARK: - Global Dictation Hotkey Routing

    func handleGlobalDictationHotkey(pressed: Bool, editorIsKey: Bool) -> Bool {
        // Always consume while a voice annotation is actively recording/transcribing.
        if voicePhase.isRecording {
            if pressed {
                hotkeyConsumedDown = true
                stopVoiceAnnotation()
                return true
            } else {
                defer { hotkeyConsumedDown = false }
                // Hybrid hold-to-speak: if the user held the hotkey down > 0.35s, releasing stops recording.
                // A quick tap leaves recording open in toggle mode until the next tap/click/Space.
                if voiceStartedViaHotkey,
                   let start = hotkeyPressStart,
                   Date().timeIntervalSince(start) >= 0.35 {
                    stopVoiceAnnotation()
                }
                return true
            }
        }

        if voicePhase.isTranscribing {
            if !pressed { hotkeyConsumedDown = false }
            return true
        }

        if !pressed {
            if hotkeyConsumedDown {
                hotkeyConsumedDown = false
                return true
            }
            return false
        }

        guard editorIsKey else { return false }

        if let editingID = editingTextItemID {
            hotkeyConsumedDown = true
            hotkeyPressStart = Date()
            toggleVoiceDictationForItem(editingID, viaHotkey: true)
            return true
        }

        if let selectedID = selectedItemID,
           let item = document.items.first(where: { $0.id == selectedID }) {
            switch item.kind {
            case .text, .callout:
                hotkeyConsumedDown = true
                hotkeyPressStart = Date()
                toggleVoiceDictationForItem(selectedID, viaHotkey: true)
                return true
            default:
                break
            }
        }

        if selectedTool == .voiceCallout {
            hotkeyConsumedDown = true
            hotkeyPressStart = Date()
            let bounds = document.effectiveRect
            let targetPoint = lastHoverDocumentPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
            dropVoiceCallout(at: targetPoint, viaHotkey: true)
            return true
        }

        return false
    }

    // MARK: - Crop

    func applyCrop() {
        guard let draft = draftCropRect?.standardized,
              draft.width >= 16,
              draft.height >= 16 else {
            cancelCrop()
            return
        }
        let fullBounds = document.contentBounds
        var next = document
        if abs(draft.minX - fullBounds.minX) < 1,
           abs(draft.minY - fullBounds.minY) < 1,
           abs(draft.width - fullBounds.width) < 1,
           abs(draft.height - fullBounds.height) < 1 {
            next.cropRect = nil
        } else {
            next.cropRect = draft
        }
        history.push(next)
        draftCropRect = nil
        selectedTool = .select
    }

    func resetCrop() {
        if document.cropRect != nil {
            var next = document
            next.cropRect = nil
            history.push(next)
        }
        if selectedTool == .crop {
            draftCropRect = document.contentBounds
        }
    }

    func cancelCrop() {
        draftCropRect = nil
        if selectedTool == .crop {
            selectedTool = .select
        }
    }

    // MARK: - Export: Copy & Save

    @discardableResult
    func copyToClipboard(closeOnSuccess: Bool = false) {
        guard !isCopying else { return }
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }
        isCopying = true
        let baseImage = screenshot.image
        let doc = document
        let scale = screenshot.displayScale

        Task { [weak self] in
            let pngData: Data? = await Task.detached(priority: .userInitiated) {
                guard let rendered = ScreenshotRenderer.render(
                    baseImage: baseImage,
                    document: doc,
                    scale: scale
                ) else {
                    return nil
                }
                return ScreenshotRenderer.encodePNG(rendered, scale: scale)
            }.value

            guard let self else { return }
            self.isCopying = false

            guard let pngData else {
                self.showToast(
                    String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails."),
                    systemImage: "exclamationmark.triangle.fill",
                    isError: true
                )
                return
            }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()

            // Write compact PNG eagerly and fulfill TIFF lazily only if a legacy paste consumer requests it,
            // avoiding ~50–60 MB uncompressed TIFF encoding & pasteboard IPC on every copy.
            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            let tiffProvider = LazyTIFFPasteboardProvider(pngData: pngData) { finishedProvider in
                if Self.activePasteboardTIFFProvider === finishedProvider {
                    Self.activePasteboardTIFFProvider = nil
                }
            }
            item.setDataProvider(tiffProvider, forTypes: [.tiff])
            Self.activePasteboardTIFFProvider = tiffProvider
            pasteboard.writeObjects([item])

            self.onExported(self.screenshot, nil, true, false, self.flattenedAnnotationText(from: doc))

            if closeOnSuccess {
                self.onRequestClose()
            } else {
                self.showToast(
                    String(localized: "Copied", comment: "Brief confirmation toast shown after copying an annotated screenshot."),
                    systemImage: "checkmark.circle.fill",
                    isError: false
                )
            }
        }
    }

    /// Retained solely so AppKit's weak pasteboard data provider pointer stays valid until the next clipboard write.
    private static var activePasteboardTIFFProvider: LazyTIFFPasteboardProvider?

    func copyAndClose() {
        copyToClipboard(closeOnSuccess: true)
    }

    func saveQuick() {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }
        let baseImage = screenshot.image
        let doc = document
        let scale = screenshot.displayScale
        let directory = saveDirectoryProvider()
        let baseName = Self.defaultScreenshotBaseName()

        Task { [weak self] in
            let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                guard let pngData = ScreenshotRenderer.renderPNG(baseImage: baseImage, document: doc, scale: scale) else {
                    return .failure(NSError(
                        domain: "CorvanibScreenshot",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails.")]
                    ))
                }
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let fileURL = Self.uniqueScreenshotURL(in: directory, baseName: baseName)
                    try pngData.write(to: fileURL, options: .atomic)
                    return .success(fileURL)
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self else { return }
            switch outcome {
            case .success(let fileURL):
                let folderName = fileURL.deletingLastPathComponent().lastPathComponent
                self.onExported(self.screenshot, fileURL, false, true, self.flattenedAnnotationText(from: doc))
                self.showToast(
                    String(
                        localized: "Saved to \(folderName)",
                        comment: "Toast confirming screenshot was saved to the configured folder."
                    ),
                    systemImage: "checkmark.circle.fill",
                    isError: false
                )
            case .failure(let error):
                self.showToast(error.localizedDescription, systemImage: "exclamationmark.triangle.fill", isError: true)
            }
        }
    }

    func saveAs(relativeTo window: NSWindow?) {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }

        let baseImage = screenshot.image
        let doc = document
        let scale = screenshot.displayScale

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = saveDirectoryProvider()
        panel.nameFieldStringValue = "\(Self.defaultScreenshotBaseName()).png"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            Task { [weak self] in
                let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                    guard let pngData = ScreenshotRenderer.renderPNG(baseImage: baseImage, document: doc, scale: scale) else {
                        return .failure(NSError(
                            domain: "CorvanibScreenshot",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails.")]
                        ))
                    }
                    do {
                        try pngData.write(to: url, options: .atomic)
                        return .success(())
                    } catch {
                        return .failure(error)
                    }
                }.value

                guard let self else { return }
                switch result {
                case .success:
                    self.onExported(self.screenshot, url, false, true, self.flattenedAnnotationText(from: doc))
                    self.showToast(
                        String(localized: "Saved", comment: "Toast confirming screenshot was saved via Save As."),
                        systemImage: "checkmark.circle.fill",
                        isError: false
                    )
                case .failure(let error):
                    self.showToast(error.localizedDescription, systemImage: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    // MARK: - Toast

    func showToast(_ message: String, systemImage: String, isError: Bool) {
        toastTask?.cancel()
        toast = EditorToast(message: message, systemImage: systemImage, isError: isError)
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 3.2 : 1.9))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self.toast = nil
            }
        }
    }

    // MARK: - Geometry Helpers

    func smartCalloutLabelOrigin(for anchor: CGPoint, estimatedSize: CGSize, inside bounds: CGRect) -> CGPoint {
        let gapX: CGFloat = 34
        let gapY: CGFloat = 28
        let margin: CGFloat = 10

        let candidates: [CGPoint] = [
            CGPoint(x: anchor.x + gapX, y: anchor.y - estimatedSize.height - gapY * 0.5),
            CGPoint(x: anchor.x + gapX, y: anchor.y + gapY * 0.6),
            CGPoint(x: anchor.x - estimatedSize.width - gapX, y: anchor.y - estimatedSize.height - gapY * 0.5),
            CGPoint(x: anchor.x - estimatedSize.width - gapX, y: anchor.y + gapY * 0.6),
        ]

        if bounds.contains(anchor) {
            let safeBounds = bounds.insetBy(dx: margin, dy: margin)
            for origin in candidates {
                let rect = CGRect(origin: origin, size: estimatedSize)
                if safeBounds.contains(rect) {
                    return origin
                }
            }
            return candidates[0]
        }

        // Anchor was placed outside the screenshot: place the bubble outward from the image center
        // so it sits cleanly in the expanded canvas margin without overlapping the anchor.
        let placeLeft = anchor.x < bounds.minX
        let placeAbove = anchor.y < bounds.minY
        let x = placeLeft ? (anchor.x - estimatedSize.width - gapX) : (anchor.x + gapX)
        let y = placeAbove
            ? (anchor.y - estimatedSize.height - gapY * 0.4)
            : (anchor.y - estimatedSize.height * 0.5)
        return CGPoint(x: x, y: y)
    }

    private func flattenedAnnotationText(from doc: AnnotationDocument) -> String {
        doc.items.compactMap { item in
            let raw: String
            switch item.kind {
            case .text(_, let text, _):
                raw = text
            case .callout(_, _, let text, _):
                raw = text
            case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .blur, .spotlight:
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        .joined(separator: "\n")
    }

    private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()

    private static func defaultScreenshotBaseName(date: Date = Date()) -> String {
        "Talon \(filenameDateFormatter.string(from: date))"
    }

    nonisolated private static func uniqueScreenshotURL(in directory: URL, baseName: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(baseName).png")
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) (\(counter)).png")
            counter += 1
        }
        return candidate
    }
}

/// Lazily synthesizes LZW-compressed TIFF pasteboard data from compact PNG bytes only if a
/// legacy paste consumer explicitly requests `.tiff`, freeing the buffer once the pasteboard changes.
private final class LazyTIFFPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    private var pngData: Data?
    private let onFinished: @MainActor (LazyTIFFPasteboardProvider) -> Void

    init(pngData: Data, onFinished: @escaping @MainActor (LazyTIFFPasteboardProvider) -> Void) {
        self.pngData = pngData
        self.onFinished = onFinished
        super.init()
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .tiff,
              let data = pngData,
              let tiff = NSImage(data: data)?.tiffRepresentation(using: .lzw, factor: 0) else {
            return
        }
        item.setData(tiff, forType: .tiff)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        pngData = nil
        let finished = onFinished
        Task { @MainActor [weak self] in
            guard let self else { return }
            finished(self)
        }
    }
}

// MARK: - SwiftUI Color Bridge

extension AnnotationColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}
