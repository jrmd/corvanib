import AppKit
import CorvanibCore
import Foundation
import SwiftUI

/// Lifecycle of in-app live voice dictation inside a Quill note.
enum QuillDictationPhase: Equatable {
    case idle
    case recording
    case transcribing

    var isActive: Bool {
        self != .idle
    }
}

/// Formatting commands exposed to Quill's inline editor toolbar and keyboard shortcuts.
enum QuillFormattingAction: CaseIterable {
    case headingCycle
    case bold
    case italic
    case strikethrough
    case inlineCode
    case codeBlock
    case bulletList
    case numberedList
    case checklist
    case blockquote
    case divider
}

/// Imperative bridge between `QuillController` and the active AppKit `NSTextView` coordinator.
@MainActor
protocol QuillEditorBridge: AnyObject {
    func applyFormatting(_ action: QuillFormattingAction)
    func selectedTextAndRange() -> (text: String, range: NSRange)?
    func applyUndoableReplacement(_ replacement: String, in range: NSRange?, actionName: String)
    func focusEditor(moveToEnd: Bool)
    func beginLiveDictationSession()
    func applyLiveDictationUpdate(_ update: LiveTranscriptUpdate)
    func commitLiveDictation(_ finalText: String) -> NSRange?
    func cancelLiveDictation()
}

/// State controller for Corvanib's standalone **Quill** Markdown notes workspace.
@MainActor
final class QuillController: ObservableObject {
    struct UndoTidySnapshot: Equatable {
        let noteID: UUID
        let previousBody: String
        let isSelectionTidy: Bool
    }

    private static let autoTidyVoiceDefaultsKey = "quillAutoTidyVoiceNotes"
    private static let autoSaveDebounceInterval: Duration = .milliseconds(450)

    let store: NoteStore
    let dictionary: DictionaryStore
    private weak var appController: AppController?
    weak var editorBridge: (any QuillEditorBridge)?

    // MARK: - Published State

    @Published private(set) var notes: [NoteSummary] = []
    @Published private(set) var activeDocument: NoteDocument?
    @Published var selectedNoteID: UUID?
    @Published var searchQuery: String = ""
    @Published var showRawMarkdown: Bool = false
    @Published var errorMessage: String?
    @Published var statusNotice: String?
    @Published private(set) var isTidyingMarkdown: Bool = false
    @Published private(set) var tidierAvailability: NoteMarkdownTidierAvailability = NoteMarkdownTidier.currentAvailability()
    @Published var autoTidyVoiceNotes: Bool = UserDefaults.standard.bool(forKey: QuillController.autoTidyVoiceDefaultsKey) {
        didSet {
            UserDefaults.standard.set(autoTidyVoiceNotes, forKey: Self.autoTidyVoiceDefaultsKey)
        }
    }
    @Published private(set) var undoTidyBanner: UndoTidySnapshot?
    @Published private(set) var dictationPhase: QuillDictationPhase = .idle
    @Published private(set) var lastSavedAt: Date?
    @Published private(set) var isDirty: Bool = false
    @Published private(set) var activeSelectionLength: Int = 0
    @Published private(set) var folderRevision: Int = 0
    /// Bumped only when the editor must replace its entire text buffer (note switch, external file update, tidy, undo),
    /// never during normal typing or debounced auto-save.
    @Published private(set) var editorReloadToken: UUID = UUID()
    /// Bumped when a newly created note should focus the title or editor immediately.
    @Published private(set) var focusTitleToken: UUID?

    // MARK: - Internal State

    private var fullTextByID: [UUID: String] = [:]
    private var hasLoadedOnce = false
    private var watcherTask: Task<Void, Never>?
    private var autoSaveTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var tidyTask: Task<Void, Never>?
    private var lastSavedMarkdownByURL: [URL: String] = [:]
    private var pendingNoteSwitchAfterDictation: UUID?

    init(store: NoteStore = NoteStore(), dictionary: DictionaryStore) {
        self.store = store
        self.dictionary = dictionary
    }

    deinit {
        watcherTask?.cancel()
        autoSaveTask?.cancel()
        noticeTask?.cancel()
        tidyTask?.cancel()
    }

    func attach(appController: AppController) {
        self.appController = appController
    }

    // MARK: - Computed Properties

    var isDictating: Bool {
        dictationPhase.isActive
    }

    var isRecordingDictation: Bool {
        dictationPhase == .recording
    }

    var isTranscribingDictation: Bool {
        dictationPhase == .transcribing
    }

    var hasTextSelection: Bool {
        activeSelectionLength > 0 && !showRawMarkdown
    }

    var groupedNotes: [NoteSection] {
        let filtered = NoteSummary.filter(notes, query: searchQuery, fullTextByID: fullTextByID)
        return NoteSummary.group(filtered)
    }

    var isUsingCustomFolder: Bool {
        store.isUsingCustomDirectory
    }

    var folderDisplayName: String {
        _ = folderRevision
        return store.directory.lastPathComponent
    }

    var abbreviatedFolderPath: String {
        _ = folderRevision
        return (store.directory.path as NSString).abbreviatingWithTildeInPath
    }

    var dictationShortcutLabel: String {
        guard let appController else { return "" }
        return ShortcutLabel.name(of: appController.hotkey)
    }

    // MARK: - Lifecycle & Folder Watching

    func ensureLoaded() {
        refreshTidierAvailability()
        if !hasLoadedOnce {
            hasLoadedOnce = true
            reloadNotes(selectFirstIfNeeded: true)
        }
        startWatcherIfNeeded()
    }

    func refreshTidierAvailability() {
        let current = NoteMarkdownTidier.currentAvailability()
        if current != tidierAvailability {
            tidierAvailability = current
        }
    }

    private func startWatcherIfNeeded() {
        guard watcherTask == nil else { return }
        let store = self.store
        watcherTask = Task { [weak self] in
            let stream = store.watchDirectory(debounce: 0.25)
            for await _ in stream {
                guard !Task.isCancelled, let self else { break }
                self.reloadNotes(selectFirstIfNeeded: false)
            }
        }
    }

    private func restartWatcher() {
        watcherTask?.cancel()
        watcherTask = nil
        startWatcherIfNeeded()
    }

    func reloadNotes(preferSelecting preferredID: UUID? = nil, selectFirstIfNeeded: Bool = false) {
        let store = self.store
        Task {
            let loaded: Result<(summaries: [NoteSummary], fullTextByID: [UUID: String]), Error> = await Task.detached(priority: .userInitiated) {
                Result { try store.listNotesWithFullText() }
            }.value

            switch loaded {
            case .success(let payload):
                self.applyLoadedNotes(
                    summaries: payload.summaries,
                    fullTextByID: payload.fullTextByID,
                    preferSelecting: preferredID,
                    selectFirstIfNeeded: selectFirstIfNeeded
                )
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func applyLoadedNotes(
        summaries: [NoteSummary],
        fullTextByID: [UUID: String],
        preferSelecting: UUID?,
        selectFirstIfNeeded: Bool
    ) {
        var mergedSummaries = summaries
        var mergedFullText = fullTextByID

        // Keep in-memory dirty edits authoritative until flushed so the sidebar never flickers back to stale disk text.
        if isDirty, let active = activeDocument, let fileURL = active.fileURL {
            mergedFullText[active.id] = active.body
            if let idx = mergedSummaries.firstIndex(where: { $0.id == active.id }) {
                mergedSummaries[idx] = active.makeSummary(fileURL: fileURL, modifiedAt: active.updatedAt)
                mergedSummaries.sort(by: NoteSummary.defaultSortComparator)
            }
        }

        self.notes = mergedSummaries
        self.fullTextByID = mergedFullText

        let targetID = preferSelecting ?? selectedNoteID
        if let targetID, let summary = mergedSummaries.first(where: { $0.id == targetID }) {
            if activeDocument?.id != summary.id {
                loadDocument(from: summary, bumpEditorToken: true)
            } else if !isDirty && !isDictating && !isTidyingMarkdown {
                // Only reload from disk when an external process actually changed the file content.
                if let rawOnDisk = try? store.loadRawMarkdown(at: summary.fileURL) {
                    let normalizedURL = summary.fileURL.standardizedFileURL
                    if lastSavedMarkdownByURL[normalizedURL] != rawOnDisk {
                        let decoded = NoteMarkdownCodec.decode(rawOnDisk, fileURL: summary.fileURL)
                        if decoded.body != activeDocument?.body || decoded.title != activeDocument?.title || decoded.isPinned != activeDocument?.isPinned {
                            activeDocument = decoded
                            lastSavedAt = decoded.updatedAt
                            lastSavedMarkdownByURL[normalizedURL] = rawOnDisk
                            editorReloadToken = UUID()
                        }
                    }
                }
            }
        } else if selectFirstIfNeeded, let first = mergedSummaries.first {
            selectedNoteID = first.id
            loadDocument(from: first, bumpEditorToken: true)
        } else if let currentID = selectedNoteID, !mergedSummaries.contains(where: { $0.id == currentID }) {
            // Active note was deleted externally; fall back cleanly to the next available note.
            if let first = mergedSummaries.first {
                selectedNoteID = first.id
                loadDocument(from: first, bumpEditorToken: true)
            } else {
                selectedNoteID = nil
                activeDocument = nil
                isDirty = false
                lastSavedAt = nil
                undoTidyBanner = nil
                editorReloadToken = UUID()
            }
        }
    }

    private func loadDocument(from summary: NoteSummary, bumpEditorToken: Bool) {
        do {
            let raw = try store.loadRawMarkdown(at: summary.fileURL)
            let doc = NoteMarkdownCodec.decode(raw, fileURL: summary.fileURL)
            selectedNoteID = doc.id
            activeDocument = doc
            isDirty = false
            lastSavedAt = doc.updatedAt
            activeSelectionLength = 0
            undoTidyBanner = nil
            lastSavedMarkdownByURL[summary.fileURL.standardizedFileURL] = raw
            if bumpEditorToken {
                editorReloadToken = UUID()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Note Selection & CRUD

    func selectNote(_ id: UUID) {
        guard selectedNoteID != id || activeDocument?.id != id else { return }
        if isDictating {
            // Commit the in-progress voice dictation into the current note before switching.
            pendingNoteSwitchAfterDictation = id
            stopDictation()
            return
        }
        flushPendingSave()
        guard let summary = notes.first(where: { $0.id == id }) else { return }
        showRawMarkdown = false
        loadDocument(from: summary, bumpEditorToken: true)
    }

    @discardableResult
    func createNewNote(
        title: String = "",
        body: String = "",
        startDictating: Bool = false
    ) -> NoteDocument? {
        ensureLoaded()
        if isDictating {
            cancelDictation()
        }
        flushPendingSave()
        errorMessage = nil
        undoTidyBanner = nil
        showRawMarkdown = false

        do {
            let created = try store.createNote(title: title, body: body)
            if let url = created.fileURL {
                let encoded = NoteMarkdownCodec.encode(created)
                lastSavedMarkdownByURL[url.standardizedFileURL] = encoded
                let summary = created.makeSummary(fileURL: url, modifiedAt: created.updatedAt)
                notes.removeAll { $0.id == created.id }
                notes.append(summary)
                notes.sort(by: NoteSummary.defaultSortComparator)
                fullTextByID[created.id] = created.body
            }
            selectedNoteID = created.id
            activeDocument = created
            isDirty = false
            lastSavedAt = created.updatedAt
            activeSelectionLength = 0
            editorReloadToken = UUID()

            if startDictating {
                DispatchQueue.main.async { [weak self] in
                    self?.editorBridge?.focusEditor(moveToEnd: true)
                    self?.startDictation()
                }
            } else {
                focusTitleToken = UUID()
            }
            return created
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func updateTitle(_ newTitle: String) {
        guard var doc = activeDocument, doc.title != newTitle else { return }
        doc.title = newTitle
        doc.updatedAt = Date()
        activeDocument = doc
        updateSidebarSummaryInPlace(for: doc)
        markDirtyAndScheduleSave()
    }

    func commitTitleEdit() {
        flushPendingSave()
        guard let doc = activeDocument, let currentURL = doc.fileURL else { return }
        let desiredFilename = NoteMarkdownCodec.sanitizedFilename(title: doc.displayTitle)
        guard desiredFilename != currentURL.lastPathComponent else { return }

        do {
            let renamed = try store.renameTitle(at: currentURL, to: doc.title, now: doc.updatedAt)
            if let newURL = renamed.fileURL {
                lastSavedMarkdownByURL.removeValue(forKey: currentURL.standardizedFileURL)
                lastSavedMarkdownByURL[newURL.standardizedFileURL] = NoteMarkdownCodec.encode(renamed)
            }
            activeDocument = renamed
            lastSavedAt = renamed.updatedAt
            updateSidebarSummaryInPlace(for: renamed)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateBody(_ newBody: String, clearUndoTidyBanner: Bool = true) {
        guard var doc = activeDocument, doc.body != newBody else { return }
        doc.body = newBody
        doc.updatedAt = Date()
        activeDocument = doc
        fullTextByID[doc.id] = newBody
        if clearUndoTidyBanner && undoTidyBanner?.noteID == doc.id {
            undoTidyBanner = nil
        }
        updateSidebarSummaryInPlace(for: doc)
        markDirtyAndScheduleSave()
    }

    func updateSelectionLength(_ length: Int) {
        let clamped = max(0, length)
        if activeSelectionLength != clamped {
            activeSelectionLength = clamped
        }
    }

    func applyFormatting(_ action: QuillFormattingAction) {
        guard activeDocument != nil, !showRawMarkdown, !isDictating, !isTidyingMarkdown else { return }
        editorBridge?.applyFormatting(action)
    }

    func togglePin(for summary: NoteSummary) {
        if activeDocument?.id == summary.id {
            flushPendingSave()
        }
        do {
            let updated = try store.setPinned(at: summary.fileURL, isPinned: !summary.isPinned)
            if let url = updated.fileURL {
                lastSavedMarkdownByURL[url.standardizedFileURL] = NoteMarkdownCodec.encode(updated)
            }
            if activeDocument?.id == updated.id {
                activeDocument = updated
                lastSavedAt = updated.updatedAt
            }
            updateSidebarSummaryInPlace(for: updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func togglePinActive() {
        guard let doc = activeDocument, let url = doc.fileURL else { return }
        let summary = doc.makeSummary(fileURL: url)
        togglePin(for: summary)
    }

    func duplicate(summary: NoteSummary) {
        if activeDocument?.id == summary.id {
            flushPendingSave()
        }
        do {
            let copy = try store.duplicate(at: summary.fileURL)
            if let url = copy.fileURL {
                lastSavedMarkdownByURL[url.standardizedFileURL] = NoteMarkdownCodec.encode(copy)
                let newSummary = copy.makeSummary(fileURL: url, modifiedAt: copy.updatedAt)
                notes.append(newSummary)
                notes.sort(by: NoteSummary.defaultSortComparator)
                fullTextByID[copy.id] = copy.body
            }
            selectedNoteID = copy.id
            activeDocument = copy
            isDirty = false
            lastSavedAt = copy.updatedAt
            undoTidyBanner = nil
            editorReloadToken = UUID()
            showStatusNotice(String(localized: "Duplicated note", comment: "Brief confirmation after duplicating a Quill note."))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func duplicateActive() {
        guard let doc = activeDocument, let url = doc.fileURL else { return }
        duplicate(summary: doc.makeSummary(fileURL: url))
    }

    func moveToTrash(summary: NoteSummary) {
        if activeDocument?.id == summary.id {
            autoSaveTask?.cancel()
            autoSaveTask = nil
            isDirty = false
            if isDictating { cancelDictation() }
        }
        do {
            try store.moveToTrash(at: summary.fileURL)
            lastSavedMarkdownByURL.removeValue(forKey: summary.fileURL.standardizedFileURL)
            let removedIndex = notes.firstIndex(where: { $0.id == summary.id })
            notes.removeAll { $0.id == summary.id }
            fullTextByID.removeValue(forKey: summary.id)

            if activeDocument?.id == summary.id {
                undoTidyBanner = nil
                if !notes.isEmpty {
                    let nextIndex = min(removedIndex ?? 0, notes.count - 1)
                    let next = notes[nextIndex]
                    selectedNoteID = next.id
                    loadDocument(from: next, bumpEditorToken: true)
                } else {
                    selectedNoteID = nil
                    activeDocument = nil
                    lastSavedAt = nil
                    editorReloadToken = UUID()
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func moveActiveToTrash() {
        guard let doc = activeDocument, let url = doc.fileURL else { return }
        moveToTrash(summary: doc.makeSummary(fileURL: url))
    }

    @discardableResult
    func copyMarkdown(for summary: NoteSummary? = nil) -> Bool {
        let markdown: String
        if let summary {
            if activeDocument?.id == summary.id, let active = activeDocument {
                markdown = NoteMarkdownCodec.encode(active)
            } else if let raw = try? store.loadRawMarkdown(at: summary.fileURL) {
                markdown = raw
            } else {
                return false
            }
        } else if let active = activeDocument {
            markdown = NoteMarkdownCodec.encode(active)
        } else {
            return false
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
        showStatusNotice(String(localized: "Copied Markdown", comment: "Brief confirmation after copying a Quill note's Markdown."))
        return true
    }

    func revealInFinder(for summary: NoteSummary? = nil) {
        let targetURL = summary?.fileURL ?? activeDocument?.fileURL
        guard let url = targetURL else { return }
        if activeDocument?.fileURL == url {
            flushPendingSave()
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Folder Management

    func revealNotesFolder() {
        try? store.ensureDirectoryExists()
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: store.directory.path)
    }

    func chooseNotesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.directory
        panel.prompt = String(localized: "Choose", comment: "Confirm button in the folder picker for Quill's Markdown notes folder.")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        flushPendingSave()
        store.setDirectory(url)
        folderRevision += 1
        selectedNoteID = nil
        activeDocument = nil
        lastSavedMarkdownByURL.removeAll()
        restartWatcher()
        reloadNotes(selectFirstIfNeeded: true)
    }

    func resetNotesFolder() {
        flushPendingSave()
        store.setDirectory(nil)
        folderRevision += 1
        selectedNoteID = nil
        activeDocument = nil
        lastSavedMarkdownByURL.removeAll()
        restartWatcher()
        reloadNotes(selectFirstIfNeeded: true)
    }

    // MARK: - Auto-Save

    private func markDirtyAndScheduleSave() {
        isDirty = true
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.autoSaveDebounceInterval)
            guard !Task.isCancelled, let self else { return }
            self.flushPendingSave()
        }
    }

    func flushPendingSave() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        guard isDirty, let doc = activeDocument else { return }
        do {
            let saved = try store.save(doc, touchUpdatedAt: false)
            if let url = saved.fileURL {
                lastSavedMarkdownByURL[url.standardizedFileURL] = NoteMarkdownCodec.encode(saved)
            }
            activeDocument = saved
            isDirty = false
            lastSavedAt = saved.updatedAt
            updateSidebarSummaryInPlace(for: saved)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updateSidebarSummaryInPlace(for document: NoteDocument) {
        guard let url = document.fileURL else { return }
        let updatedSummary = document.makeSummary(fileURL: url, modifiedAt: document.updatedAt)
        if let idx = notes.firstIndex(where: { $0.id == document.id }) {
            notes[idx] = updatedSummary
        } else {
            notes.append(updatedSummary)
        }
        notes.sort(by: NoteSummary.defaultSortComparator)
        fullTextByID[document.id] = document.body
    }

    // MARK: - Apple Intelligence Markdown Tidying

    func tidyMarkdown() {
        refreshTidierAvailability()
        guard tidierAvailability.isAvailable else {
            errorMessage = tidierAvailability.userFacingReason
            return
        }
        guard !isTidyingMarkdown, !isDictating else { return }
        guard let doc = activeDocument else { return }

        let selection = showRawMarkdown ? nil : editorBridge?.selectedTextAndRange()
        let isSelection = selection != nil && !(selection?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let sourceText = isSelection ? (selection?.text ?? "") : doc.body
        guard !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = NoteMarkdownTidierError.emptyInput.localizedDescription
            return
        }

        let expectedNoteID = doc.id
        let expectedBody = doc.body
        let title = doc.title
        let entries = dictionary.entries
        let targetRange = isSelection ? selection?.range : nil

        errorMessage = nil
        isTidyingMarkdown = true
        tidyTask?.cancel()
        tidyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTidyingMarkdown = false }
            do {
                let tidied: String
                if isSelection {
                    tidied = try await NoteMarkdownTidier.shared.tidySelection(sourceText, dictionary: entries)
                } else {
                    tidied = try await NoteMarkdownTidier.shared.tidyNote(sourceText, title: title, dictionary: entries)
                }
                guard !Task.isCancelled else { return }
                guard !self.isDictating,
                      self.activeDocument?.id == expectedNoteID,
                      self.activeDocument?.body == expectedBody else {
                    self.showStatusNotice(String(localized: "Skipped tidy — note changed", comment: "Brief notice when an Apple Intelligence Markdown tidy is skipped because the note changed while tidying."))
                    return
                }

                let actionName = isSelection
                    ? String(localized: "Tidy Selection", comment: "Undo action name when tidying selected note text into Markdown.")
                    : String(localized: "Tidy into Markdown", comment: "Undo action name when tidying an entire Quill note into Markdown.")

                if !self.showRawMarkdown, let bridge = self.editorBridge {
                    bridge.applyUndoableReplacement(tidied, in: targetRange, actionName: actionName)
                } else if !isSelection {
                    self.updateBody(tidied, clearUndoTidyBanner: false)
                    self.editorReloadToken = UUID()
                } else {
                    self.showStatusNotice(String(localized: "Skipped tidy — note changed", comment: "Brief notice when an Apple Intelligence Markdown tidy is skipped because the note changed while tidying."))
                    return
                }
                self.flushPendingSave()
                self.undoTidyBanner = UndoTidySnapshot(
                    noteID: expectedNoteID,
                    previousBody: expectedBody,
                    isSelectionTidy: isSelection
                )
            } catch is CancellationError {
                return
            } catch {
                guard self.activeDocument?.id == expectedNoteID else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func autoTidyDictatedRange(_ range: NSRange, noteID: UUID) {
        refreshTidierAvailability()
        guard autoTidyVoiceNotes, tidierAvailability.isAvailable, !isTidyingMarkdown else { return }
        guard let doc = activeDocument, doc.id == noteID else { return }

        let nsBody = doc.body as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= nsBody.length, range.length > 0 else { return }
        let segment = nsBody.substring(with: range)
        guard segment.trimmingCharacters(in: .whitespacesAndNewlines).count >= 24 else { return }

        let isWholeNote = range.location == 0 && range.length == nsBody.length
        let expectedNoteID = doc.id
        let expectedBody = doc.body
        let title = doc.title
        let entries = dictionary.entries

        isTidyingMarkdown = true
        tidyTask?.cancel()
        tidyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTidyingMarkdown = false }
            do {
                let tidied: String
                if isWholeNote {
                    tidied = try await NoteMarkdownTidier.shared.tidyNote(segment, title: title, dictionary: entries)
                } else {
                    tidied = try await NoteMarkdownTidier.shared.tidySelection(segment, dictionary: entries)
                }
                guard !Task.isCancelled,
                      !self.isDictating,
                      self.activeDocument?.id == expectedNoteID,
                      self.activeDocument?.body == expectedBody else {
                    return
                }
                let actionName = String(localized: "Auto-Tidy Voice Note", comment: "Undo action name when Apple Intelligence auto-tidies voice dictation in Quill.")
                if !self.showRawMarkdown, let bridge = self.editorBridge {
                    bridge.applyUndoableReplacement(tidied, in: isWholeNote ? nil : range, actionName: actionName)
                } else if isWholeNote {
                    self.updateBody(tidied, clearUndoTidyBanner: false)
                    self.editorReloadToken = UUID()
                } else {
                    return
                }
                self.flushPendingSave()
                self.undoTidyBanner = UndoTidySnapshot(
                    noteID: expectedNoteID,
                    previousBody: expectedBody,
                    isSelectionTidy: !isWholeNote
                )
            } catch {
                // Auto-tidy is best-effort after dictation; keep the committed transcript untouched.
                DiagnosticLog.log(.app, "quill auto-tidy skipped: \(DiagnosticLog.describe(error))")
            }
        }
    }

    func undoLastTidy() {
        guard !isDictating, !isTidyingMarkdown else { return }
        guard let snapshot = undoTidyBanner, activeDocument?.id == snapshot.noteID else {
            undoTidyBanner = nil
            return
        }
        undoTidyBanner = nil
        let actionName = String(localized: "Undo Markdown Tidy", comment: "Undo action name when reverting a Quill Markdown tidy.")
        if !showRawMarkdown, let bridge = editorBridge {
            bridge.applyUndoableReplacement(snapshot.previousBody, in: nil, actionName: actionName)
        } else {
            updateBody(snapshot.previousBody, clearUndoTidyBanner: false)
            editorReloadToken = UUID()
        }
        flushPendingSave()
    }

    func dismissUndoTidyBanner() {
        undoTidyBanner = nil
    }

    // MARK: - In-App Live Voice Dictation

    func toggleDictation() {
        switch dictationPhase {
        case .idle:
            startDictation()
        case .recording:
            stopDictation()
        case .transcribing:
            break
        }
    }

    func startDictation() {
        guard !isDictating else { return }
        guard let appController else { return }
        if activeDocument == nil {
            guard createNewNote(startDictating: false) != nil else { return }
        }
        guard let targetNoteID = activeDocument?.id else { return }
        errorMessage = nil
        showRawMarkdown = false
        editorBridge?.beginLiveDictationSession()
        dictationPhase = .recording
        appController.startQuillDictation(
            noteID: targetNoteID,
            onLiveUpdate: { [weak self] update in
                self?.handleLiveTranscriptUpdate(update, noteID: targetNoteID)
            },
            onComplete: { [weak self] finalText in
                self?.handleDictationCompleted(finalText, noteID: targetNoteID)
            },
            onError: { [weak self] message in
                self?.handleDictationError(message)
            },
            onCancel: { [weak self] in
                self?.handleDictationCancelled()
            }
        )
    }

    func stopDictation() {
        guard dictationPhase == .recording else { return }
        dictationPhase = .transcribing
        appController?.stopQuillDictation()
    }

    func cancelDictation() {
        pendingNoteSwitchAfterDictation = nil
        guard isDictating else { return }
        appController?.cancelQuillDictation()
    }

    private func handleLiveTranscriptUpdate(_ update: LiveTranscriptUpdate, noteID: UUID) {
        guard dictationPhase == .recording, activeDocument?.id == noteID else { return }
        editorBridge?.applyLiveDictationUpdate(update)
    }

    private func handleDictationCompleted(_ finalText: String, noteID: UUID) {
        dictationPhase = .idle
        var insertedRange: NSRange?
        if activeDocument?.id == noteID {
            if let bridge = editorBridge {
                insertedRange = bridge.commitLiveDictation(finalText)
            } else if var doc = activeDocument {
                let separator = doc.body.isEmpty || doc.body.hasSuffix("\n") || doc.body.hasSuffix(" ") ? "" : " "
                let start = (doc.body as NSString).length + (separator as NSString).length
                doc.body += separator + finalText
                updateBody(doc.body)
                editorReloadToken = UUID()
                insertedRange = NSRange(location: start, length: (finalText as NSString).length)
            }
            flushPendingSave()
        }

        if let nextNoteID = pendingNoteSwitchAfterDictation {
            pendingNoteSwitchAfterDictation = nil
            selectNote(nextNoteID)
            return
        }

        if let insertedRange, autoTidyVoiceNotes {
            autoTidyDictatedRange(insertedRange, noteID: noteID)
        }
    }

    private func handleDictationCancelled() {
        dictationPhase = .idle
        editorBridge?.cancelLiveDictation()
        if let nextNoteID = pendingNoteSwitchAfterDictation {
            pendingNoteSwitchAfterDictation = nil
            selectNote(nextNoteID)
        }
    }

    private func handleDictationError(_ message: String) {
        dictationPhase = .idle
        pendingNoteSwitchAfterDictation = nil
        editorBridge?.cancelLiveDictation()
        errorMessage = message
    }

    // MARK: - Transient Feedback

    private func showStatusNotice(_ message: String) {
        statusNotice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let self else { return }
            if self.statusNotice == message {
                self.statusNotice = nil
            }
        }
    }
}
