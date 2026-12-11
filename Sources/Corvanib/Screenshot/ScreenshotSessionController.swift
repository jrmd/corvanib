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

    private let voiceBridge: ScreenshotVoiceBridge
    private let saveDirectoryProvider: () -> URL
    private let onEditorVisibilityChanged: @MainActor (Bool) -> Void

    private var captureCoordinator: ScreenshotCaptureCoordinator?
    private var captureTask: Task<Void, Never>?
    private var editorWindowController: ScreenshotEditorWindowController?
    private var editorState: ScreenshotEditorState?

    init(
        voiceBridge: ScreenshotVoiceBridge,
        saveDirectoryProvider: @escaping () -> URL,
        onEditorVisibilityChanged: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.voiceBridge = voiceBridge
        self.saveDirectoryProvider = saveDirectoryProvider
        self.onEditorVisibilityChanged = onEditorVisibilityChanged
    }

    func startCapture(mode: ScreenshotCaptureMode = .region) {
        cancelCapture()
        isCapturing = true

        let coordinator = ScreenshotCaptureCoordinator()
        captureCoordinator = coordinator

        captureTask = Task { @MainActor [weak self] in
            let result = await coordinator.capture(initialMode: mode)
            guard let self else { return }
            guard self.captureCoordinator === coordinator else { return }
            self.captureCoordinator = nil
            self.captureTask = nil
            self.isCapturing = false

            switch result {
            case .success(let captured):
                self.openEditor(with: captured)
            case .failure(.permissionDenied):
                ScreenshotPermissionPrompt.showDeniedAlert()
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
            }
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

@MainActor
final class ScreenshotEditorState: ObservableObject {
    let screenshot: CapturedScreenshot
    private let voiceBridge: ScreenshotVoiceBridge
    private let saveDirectoryProvider: () -> URL
    private let onRequestClose: () -> Void

    @Published var history: AnnotationHistory
    @Published var selectedTool: AnnotationTool = .arrow
    @Published var selectedColor: AnnotationColor = .coralRed
    @Published var strokeWidth: CGFloat = StrokeWidthPreset.medium.width
    @Published var fontSize: CGFloat = 15
    @Published var selectedItemID: UUID?
    @Published var editingTextItemID: UUID?
    @Published var editingTextDraft: String = ""
    @Published var draftCropRect: CGRect?
    @Published var isPinned: Bool = false
    @Published var voicePhase: VoiceAnnotationPhase = .idle
    @Published var liveAudioLevel: Float = 0
    @Published var toast: EditorToast?

    /// Last known cursor location in document coordinates for hotkey-triggered voice callouts.
    var lastHoverDocumentPoint: CGPoint?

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

    private var audioLevelTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init(
        screenshot: CapturedScreenshot,
        voiceBridge: ScreenshotVoiceBridge,
        saveDirectoryProvider: @escaping () -> URL,
        onRequestClose: @escaping () -> Void
    ) {
        self.screenshot = screenshot
        self.voiceBridge = voiceBridge
        self.saveDirectoryProvider = saveDirectoryProvider
        self.onRequestClose = onRequestClose
        self.history = AnnotationHistory(initial: AnnotationDocument(canvasSize: screenshot.logicalSize))
    }

    var document: AnnotationDocument { history.current }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }
    var dictationShortcutLabel: String { voiceBridge.dictationShortcutLabel }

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
            draftCropRect = document.cropRect ?? CGRect(origin: .zero, size: document.canvasSize)
        } else if tool != .select {
            selectedItemID = nil
        }
    }

    func selectColor(_ color: AnnotationColor) {
        selectedColor = color
        if selectedTool == .highlighter {
            lastHighlighterColor = color
        } else {
            lastStandardColor = color
        }

        if let id = selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == id }),
           document.items[index].color != color {
            var next = document
            next.items[index].color = color
            history.push(next)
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

    func selectItem(_ id: UUID?) {
        if editingTextItemID != nil && editingTextItemID != id {
            commitEditingText()
        }
        selectedItemID = id
        if let id, let item = document.items.first(where: { $0.id == id }) {
            selectedColor = item.color
            strokeWidth = item.strokeWidth
        }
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
        if let selectedItemID, !document.items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = nil
        }
        if selectedTool == .crop {
            draftCropRect = document.cropRect ?? CGRect(origin: .zero, size: document.canvasSize)
        }
    }

    // MARK: - Inline Text Editing

    func createTextAnnotation(at origin: CGPoint) {
        if editingTextItemID != nil {
            commitEditingText()
        }
        let clampedOrigin = clampPoint(origin, inside: document.effectiveRect, inset: 8)
        let availableWidth = max(140, min(320, document.effectiveRect.maxX - clampedOrigin.x - 12))
        let item = AnnotationItem(
            kind: .text(origin: clampedOrigin, text: "", maxWidth: availableWidth),
            color: selectedColor,
            strokeWidth: strokeWidth,
            fontSize: fontSize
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

        let bounds = document.effectiveRect
        let clampedAnchor = clampPoint(anchor, inside: bounds, inset: 14)
        let labelOrigin = smartCalloutLabelOrigin(for: clampedAnchor, estimatedSize: CGSize(width: 210, height: 42), inside: bounds)
        let number = document.nextCalloutNumber()
        let item = AnnotationItem(
            kind: .callout(anchor: clampedAnchor, labelOrigin: labelOrigin, text: "", number: number),
            color: selectedColor,
            strokeWidth: strokeWidth,
            fontSize: fontSize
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
        stopAudioLevelPolling()
        voicePhase = .transcribing(itemID: itemID, isNewCallout: isNewCallout)
        voiceBridge.stopVoiceAnnotation()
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

        stopAudioLevelPolling()
        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil
        voiceBridge.cancelVoiceAnnotation()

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
        startAudioLevelPolling()

        voiceBridge.startVoiceAnnotation(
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

        stopAudioLevelPolling()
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
        // Re-clamp callout bubble inside visible bounds now that we know its real text dimensions.
        if let item = updated.items.first(where: { $0.id == itemID }),
           case .callout(let anchor, _, _, _) = item.kind,
           let bubble = updated.calloutBubbleRect(for: item) {
            let bounds = updated.effectiveRect
            let insetBounds = bounds.insetBy(dx: 8, dy: 8)
            if !insetBounds.contains(bubble) {
                let adjustedOrigin = smartCalloutLabelOrigin(for: anchor, estimatedSize: bubble.size, inside: bounds)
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

        stopAudioLevelPolling()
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

        stopAudioLevelPolling()
        voicePhase = .idle
        voiceStartedViaHotkey = false
        hotkeyPressStart = nil

        if isNewCallout, let before = voiceBeforeDoc {
            history.replaceCurrent(before)
            if selectedItemID == itemID { selectedItemID = nil }
        }
        voiceBeforeDoc = nil
    }

    private func startAudioLevelPolling() {
        stopAudioLevelPolling()
        audioLevelTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.voicePhase.isRecording else { break }
                self.liveAudioLevel = self.voiceBridge.voiceAudioLevel
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopAudioLevelPolling() {
        audioLevelTask?.cancel()
        audioLevelTask = nil
        liveAudioLevel = 0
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
            let targetPoint: CGPoint
            if let hover = lastHoverDocumentPoint, bounds.contains(hover) {
                targetPoint = hover
            } else {
                targetPoint = CGPoint(x: bounds.midX, y: bounds.midY)
            }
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
        let fullBounds = CGRect(origin: .zero, size: document.canvasSize)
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
            draftCropRect = CGRect(origin: .zero, size: document.canvasSize)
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
    func copyToClipboard() -> Bool {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }
        guard let rendered = ScreenshotRenderer.render(
            baseImage: screenshot.image,
            document: document,
            scale: screenshot.displayScale
        ),
        let pngData = ScreenshotRenderer.encodePNG(rendered) else {
            showToast(
                String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails."),
                systemImage: "exclamationmark.triangle.fill",
                isError: true
            )
            return false
        }

        let scale = max(1, screenshot.displayScale)
        let nsImage = NSImage(
            cgImage: rendered,
            size: NSSize(width: CGFloat(rendered.width) / scale, height: CGFloat(rendered.height) / scale)
        )

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        // Supply both PNG and TIFF representations so browsers, Slack, Claude/ChatGPT, Mail, and Preview all paste cleanly.
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if let tiffData = nsImage.tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        pasteboard.writeObjects([item])

        showToast(
            String(localized: "Copied", comment: "Brief confirmation toast shown after copying an annotated screenshot."),
            systemImage: "checkmark.circle.fill",
            isError: false
        )
        return true
    }

    func copyAndClose() {
        if copyToClipboard() {
            onRequestClose()
        }
    }

    func saveQuick() {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }
        guard let pngData = ScreenshotRenderer.renderPNG(
            baseImage: screenshot.image,
            document: document,
            scale: screenshot.displayScale
        ) else {
            showToast(
                String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails."),
                systemImage: "exclamationmark.triangle.fill",
                isError: true
            )
            return
        }

        let directory = saveDirectoryProvider()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = uniqueScreenshotURL(in: directory, baseName: Self.defaultScreenshotBaseName())
            try pngData.write(to: fileURL, options: .atomic)
            showToast(
                String(
                    localized: "Saved to \(directory.lastPathComponent)",
                    comment: "Toast confirming screenshot was saved to the configured folder."
                ),
                systemImage: "checkmark.circle.fill",
                isError: false
            )
        } catch {
            showToast(error.localizedDescription, systemImage: "exclamationmark.triangle.fill", isError: true)
        }
    }

    func saveAs(relativeTo window: NSWindow?) {
        if voicePhase.isActive {
            cancelVoiceAnnotation()
        }
        if editingTextItemID != nil {
            commitEditingText()
        }
        guard let pngData = ScreenshotRenderer.renderPNG(
            baseImage: screenshot.image,
            document: document,
            scale: screenshot.displayScale
        ) else {
            showToast(
                String(localized: "Failed to render screenshot", comment: "Error toast when rendering the annotated screenshot fails."),
                systemImage: "exclamationmark.triangle.fill",
                isError: true
            )
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = saveDirectoryProvider()
        panel.nameFieldStringValue = "\(Self.defaultScreenshotBaseName()).png"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try pngData.write(to: url, options: .atomic)
                self.showToast(
                    String(localized: "Saved", comment: "Toast confirming screenshot was saved via Save As."),
                    systemImage: "checkmark.circle.fill",
                    isError: false
                )
            } catch {
                self.showToast(error.localizedDescription, systemImage: "exclamationmark.triangle.fill", isError: true)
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

        let safeBounds = bounds.insetBy(dx: margin, dy: margin)
        for origin in candidates {
            let rect = CGRect(origin: origin, size: estimatedSize)
            if safeBounds.contains(rect) {
                return origin
            }
        }

        let preferred = candidates[0]
        let maxX = max(bounds.minX + margin, bounds.maxX - estimatedSize.width - margin)
        let maxY = max(bounds.minY + margin, bounds.maxY - estimatedSize.height - margin)
        return CGPoint(
            x: min(max(preferred.x, bounds.minX + margin), maxX),
            y: min(max(preferred.y, bounds.minY + margin), maxY)
        )
    }

    private func clampPoint(_ point: CGPoint, inside rect: CGRect, inset: CGFloat) -> CGPoint {
        let minX = rect.minX + min(inset, rect.width * 0.25)
        let maxX = rect.maxX - min(inset, rect.width * 0.25)
        let minY = rect.minY + min(inset, rect.height * 0.25)
        let maxY = rect.maxY - min(inset, rect.height * 0.25)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }

    private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()

    private static func defaultScreenshotBaseName(date: Date = Date()) -> String {
        "Corvanib Screenshot \(filenameDateFormatter.string(from: date))"
    }

    private func uniqueScreenshotURL(in directory: URL, baseName: String) -> URL {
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

// MARK: - SwiftUI Color Bridge

extension AnnotationColor {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}
