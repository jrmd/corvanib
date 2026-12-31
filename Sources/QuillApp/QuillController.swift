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
    case wikilink
}

/// Live `[[` wikilink autocomplete popover state driven by the active Markdown text view.
struct QuillWikilinkAutocompleteState: Equatable {
    /// UTF-16 range from the opening `[[` through the current caret position.
    let triggerRange: NSRange
    /// Query typed after `[[` up to the caret.
    let query: String
    /// Anchor rect (in the editor scroll view's top-left coordinate space) for positioning the popover.
    let caretRect: CGRect
    /// Currently highlighted row index across suggestions + optional create candidate.
    var selectedIndex: Int
}

/// Imperative bridge between `QuillController` and the active AppKit `NSTextView` coordinator.
@MainActor
protocol QuillEditorBridge: AnyObject {
    func applyFormatting(_ action: QuillFormattingAction)
    func selectedTextAndRange() -> (text: String, range: NSRange)?
    func applyUndoableReplacement(_ replacement: String, in range: NSRange?, actionName: String)
    func insertWikilinkCompletion(target: String, replacing range: NSRange)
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

    private static let autoSaveDebounceInterval: Duration = .milliseconds(450)
    private static let maxNavigationHistoryDepth = 50
    private static let isolatedDefaultsSuite = "com.bonusobjective.murmur.helper.quill.ipc-cache"

    let store: NoteStore
    let ipc: QuillIPCClient
    weak var editorBridge: (any QuillEditorBridge)?
    private var isApplyingHostPreferences = false
    private var hasReceivedHostPreferences = false
    private var pendingAfterPreferences: [() -> Void] = []
    private var preferencesTimeoutTask: Task<Void, Never>?

    // MARK: - Published State

    @Published private(set) var notes: [NoteSummary] = []
    @Published private(set) var activeDocument: NoteDocument? {
        didSet {
            let metadataChanged =
                activeDocument?.id != oldValue?.id
                || activeDocument?.title != oldValue?.title
                || activeDocument?.tags != oldValue?.tags
                || activeDocument?.isPinned != oldValue?.isPinned
                || activeDocument?.fileURL != oldValue?.fileURL
            if metadataChanged {
                pushActiveNoteToHost()
            }
        }
    }
    @Published var selectedNoteID: UUID?
    @Published var searchQuery: String = ""
    @Published var selectedTag: String? = nil
    @Published var showRawMarkdown: Bool = false {
        didSet {
            if showRawMarkdown {
                wikilinkAutocomplete = nil
            }
        }
    }
    @Published var errorMessage: String?
    @Published var statusNotice: String?
    @Published private(set) var isTidyingMarkdown: Bool = false
    @Published private(set) var tidierIsAvailable: Bool = NoteMarkdownTidier.currentAvailability().isAvailable
    @Published private(set) var tidierAvailabilityReason: String = NoteMarkdownTidier.currentAvailability().userFacingReason
    @Published var autoTidyVoiceNotes: Bool = false {
        didSet {
            guard !isApplyingHostPreferences else { return }
            ipc.sendAutoTidyChanged(autoTidyVoiceNotes)
        }
    }
    @Published private(set) var undoTidyBanner: UndoTidySnapshot?
    @Published private(set) var dictationPhase: QuillDictationPhase = .idle
    @Published private(set) var lastSavedAt: Date?
    @Published private(set) var isDirty: Bool = false
    @Published private(set) var activeSelectionLength: Int = 0
    @Published private(set) var folderRevision: Int = 0
    @Published private(set) var activeBacklinks: [NoteBacklink] = []
    @Published private(set) var activeNoteImages: [NoteImageAsset] = []
    @Published private(set) var unusedDiskImages: [NoteDiskImageAsset] = []
    @Published private(set) var navigationBackStack: [UUID] = []
    @Published private(set) var navigationForwardStack: [UUID] = []
    @Published private(set) var wikilinkAutocomplete: QuillWikilinkAutocompleteState?
    /// Bumped only when the editor must replace its entire text buffer (note switch, external file update, tidy, undo),
    /// never during normal typing or debounced auto-save.
    @Published private(set) var editorReloadToken: UUID = UUID()
    /// Bumped when a newly created note should focus the title or editor immediately.
    @Published private(set) var focusTitleToken: UUID?

    // MARK: - Internal State

    private enum NavigationHistoryMode {
        /// Direct selection (sidebar, external open): clears back/forward stacks.
        case reset
        /// Reference traversal (wikilink or backlink): pushes current note onto back stack.
        case push
        /// History stepping (`goBack` / `goForward`): leaves stacks as managed by the caller.
        case preserve
    }

    private struct PendingNoteSwitch {
        let id: UUID
        let historyMode: NavigationHistoryMode
    }

    private var fullTextByID: [UUID: String] = [:]
    private var hasLoadedOnce = false
    private var watcherTask: Task<Void, Never>?
    private var autoSaveTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var tidyTask: Task<Void, Never>?
    private var lastSavedMarkdownByURL: [URL: String] = [:]
    private var pendingNoteSwitchAfterDictation: PendingNoteSwitch?

    init(ipc: QuillIPCClient) {
        let isolatedDefaults = UserDefaults(suiteName: Self.isolatedDefaultsSuite) ?? .standard
        self.store = NoteStore(userDefaults: isolatedDefaults)
        self.ipc = ipc
        self.tidierIsAvailable = ipc.tidierIsAvailable
        self.tidierAvailabilityReason = ipc.tidierAvailabilityReason
    }

    deinit {
        watcherTask?.cancel()
        autoSaveTask?.cancel()
        noticeTask?.cancel()
        tidyTask?.cancel()
        preferencesTimeoutTask?.cancel()
    }

    func applyHostPreferences(_ prefs: QuillPreferencesDTO) {
        isApplyingHostPreferences = true
        autoTidyVoiceNotes = prefs.autoTidyVoiceNotes
        isApplyingHostPreferences = false
        tidierIsAvailable = prefs.tidierIsAvailable
        tidierAvailabilityReason = prefs.tidierAvailabilityReason

        let desiredURL: URL? = prefs.isUsingCustomDirectory && !prefs.notesDirectoryPath.isEmpty
            ? URL(fileURLWithPath: prefs.notesDirectoryPath, isDirectory: true)
            : nil
        let currentCustom = store.isUsingCustomDirectory
        let currentPath = store.directory.standardizedFileURL.path
        let desiredPath = desiredURL?.standardizedFileURL.path ?? AppStorage.shared.defaultNotesDirectory().standardizedFileURL.path

        hasReceivedHostPreferences = true
        preferencesTimeoutTask?.cancel()
        preferencesTimeoutTask = nil

        if currentCustom != prefs.isUsingCustomDirectory || currentPath != desiredPath {
            setNotesDirectory(desiredURL, notifyHost: false)
        }

        if !pendingAfterPreferences.isEmpty {
            let queued = pendingAfterPreferences
            pendingAfterPreferences.removeAll()
            for action in queued {
                action()
            }
        }
    }

    func whenPreferencesReady(_ action: @escaping () -> Void) {
        if hasReceivedHostPreferences {
            action()
            return
        }
        pendingAfterPreferences.append(action)
        guard preferencesTimeoutTask == nil else { return }
        preferencesTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.preferencesTimeoutTask = nil
            guard !self.pendingAfterPreferences.isEmpty else { return }
            let queued = self.pendingAfterPreferences
            self.pendingAfterPreferences.removeAll()
            for queuedAction in queued {
                queuedAction()
            }
        }
    }

    func applyHostDictationPhase(_ phase: WorkspaceQuillDictationPhase) {
        switch phase {
        case .idle:
            if dictationPhase != .idle {
                dictationPhase = .idle
            }
        case .recording:
            if dictationPhase == .idle {
                dictationPhase = .recording
            }
        case .transcribing:
            if dictationPhase == .recording {
                dictationPhase = .transcribing
            }
        }
    }

    private func pushActiveNoteToHost() {
        guard let document = activeDocument else {
            ipc.sendActiveNoteChanged(QuillActiveNoteDTO(id: nil, title: nil, filePath: nil))
            return
        }
        ipc.sendActiveNoteChanged(
            QuillActiveNoteDTO(
                id: document.id.uuidString,
                title: document.displayTitle,
                filePath: document.fileURL?.path,
                tags: document.tags,
                isPinned: document.isPinned,
                wordCount: document.wordCount,
                bodyPreview: String(document.body.prefix(500)),
                updatedAt: document.updatedAt
            )
        )
    }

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

    var allTags: [NoteTagCount] {
        NoteSummary.allTagCounts(from: notes)
    }

    var suggestedTagsForActiveNote: [NoteTagCount] {
        let existingKeys: Set<String> = Set(
            (activeDocument?.tags ?? []).compactMap { NoteTag.normalize($0) ?? $0.lowercased() }
        )
        return allTags.filter { item in
            let key = NoteTag.normalize(item.tag) ?? item.tag.lowercased()
            return !existingKeys.contains(key)
        }
    }

    var filteredNotes: [NoteSummary] {
        NoteSummary.filter(
            notes,
            query: searchQuery,
            selectedTag: selectedTag,
            fullTextByID: fullTextByID
        )
    }

    var groupedNotes: [NoteSection] {
        NoteSummary.group(filteredNotes)
    }

    var canGoBack: Bool {
        !navigationBackStack.isEmpty
    }

    var canGoForward: Bool {
        !navigationForwardStack.isEmpty
    }

    /// Lightweight Equatable signature of all resolvable note titles & filename stems so the editor
    /// only re-runs wikilink resolved/unresolved styling when the set of targetable notes changes.
    var wikilinkResolutionSignature: Set<String> {
        var keys = Set<String>()
        keys.reserveCapacity(notes.count * 2)
        for note in notes {
            let display = note.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !display.isEmpty { keys.insert(display) }
            let rawTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !rawTitle.isEmpty { keys.insert(rawTitle) }
            let stem = note.fileURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !stem.isEmpty { keys.insert(stem) }
        }
        return keys
    }

    var wikilinkSuggestions: [NoteSummary] {
        guard let state = wikilinkAutocomplete else { return [] }
        return NoteLinkIndex.suggestions(
            matching: state.query,
            excluding: activeDocument?.id,
            in: notes,
            limit: 8
        )
    }

    var wikilinkCreateCandidate: String? {
        guard let state = wikilinkAutocomplete else { return nil }
        let trimmed = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard NoteLinkIndex.resolve(target: trimmed, in: notes) == nil else { return nil }
        return trimmed
    }

    var wikilinkTotalOptionCount: Int {
        wikilinkSuggestions.count + (wikilinkCreateCandidate != nil ? 1 : 0)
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
        ipc.dictationShortcutLabel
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
        if tidierIsAvailable != ipc.tidierIsAvailable {
            tidierIsAvailable = ipc.tidierIsAvailable
        }
        if tidierAvailabilityReason != ipc.tidierAvailabilityReason {
            tidierAvailabilityReason = ipc.tidierAvailabilityReason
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
        Task {
            await reloadFromDisk(preferSelecting: preferredID, selectFirstIfNeeded: selectFirstIfNeeded)
        }
    }

    /// Asynchronously reloads notes from disk without jumping the editor cursor when content is unchanged.
    func reloadFromDisk(preferSelecting preferredID: UUID? = nil, selectFirstIfNeeded: Bool = false) async {
        let store = self.store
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
            self.ipc.sendPruneConflictsRequest()
        case .failure(let error):
            self.errorMessage = error.localizedDescription
        }
    }

    /// Opens a note by UUID, falling back to `fallbackURL` if the UUID is not found.
    func openNote(id: UUID, fallbackURL: URL? = nil) {
        ensureLoaded()
        if notes.contains(where: { $0.id == id }) {
            selectNote(id)
            return
        }
        if let fallbackURL {
            let standardized = fallbackURL.standardizedFileURL
            if let match = notes.first(where: { $0.fileURL.standardizedFileURL == standardized }) {
                selectNote(match.id)
                return
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.reloadFromDisk(preferSelecting: id, selectFirstIfNeeded: false)
            if self.notes.contains(where: { $0.id == id }) {
                self.selectNote(id)
            } else if let fallbackURL {
                let standardized = fallbackURL.standardizedFileURL
                if let match = self.notes.first(where: { $0.fileURL.standardizedFileURL == standardized }) {
                    self.selectNote(match.id)
                }
            }
        }
    }

    /// Opens a note at a specific Markdown file URL (used e.g. for Git Sync conflict copies).
    func openNote(at fileURL: URL) {
        ensureLoaded()
        let standardized = fileURL.standardizedFileURL
        if let match = notes.first(where: { $0.fileURL.standardizedFileURL == standardized }) {
            selectNote(match.id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.reloadFromDisk(selectFirstIfNeeded: false)
            if let match = self.notes.first(where: { $0.fileURL.standardizedFileURL == standardized }) {
                self.selectNote(match.id)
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
                        if decoded.body != activeDocument?.body
                            || decoded.title != activeDocument?.title
                            || decoded.isPinned != activeDocument?.isPinned
                            || decoded.tags != activeDocument?.tags {
                            let bodyChanged = decoded.body != activeDocument?.body
                            activeDocument = decoded
                            lastSavedAt = decoded.updatedAt
                            lastSavedMarkdownByURL[normalizedURL] = rawOnDisk
                            if bodyChanged {
                                editorReloadToken = UUID()
                                refreshActiveNoteImages()
                            }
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
                wikilinkAutocomplete = nil
                activeNoteImages = []
                editorReloadToken = UUID()
            }
        }

        reconcileSelectedTagIfNeeded()
        pruneNavigationHistory()
        refreshActiveBacklinks()
        refreshActiveNoteImages()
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
            wikilinkAutocomplete = nil
            lastSavedMarkdownByURL[summary.fileURL.standardizedFileURL] = raw
            if bumpEditorToken {
                editorReloadToken = UUID()
            }
            refreshActiveBacklinks()
            refreshActiveNoteImages()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Note Selection & CRUD

    func selectNote(_ id: UUID, recordHistory: Bool = false) {
        selectNote(id, historyMode: recordHistory ? .push : .reset)
    }

    private func selectNote(_ id: UUID, historyMode: NavigationHistoryMode) {
        guard selectedNoteID != id || activeDocument?.id != id else { return }
        if isDictating {
            // Commit the in-progress voice dictation into the current note before switching.
            pendingNoteSwitchAfterDictation = PendingNoteSwitch(id: id, historyMode: historyMode)
            stopDictation()
            return
        }
        flushPendingSave()
        guard let summary = notes.first(where: { $0.id == id }) else { return }
        switch historyMode {
        case .push:
            recordHistoryVisit(leaving: activeDocument?.id, entering: id)
        case .reset:
            clearNavigationHistory()
        case .preserve:
            break
        }
        showRawMarkdown = false
        wikilinkAutocomplete = nil
        loadDocument(from: summary, bumpEditorToken: true)
    }

    @discardableResult
    func createNewNote(
        title: String = "",
        body: String = "",
        startDictating: Bool = false,
        focusEditorAfterCreate: Bool = false,
        recordHistory: Bool = false
    ) -> NoteDocument? {
        ensureLoaded()
        if isDictating {
            cancelDictation()
        }
        flushPendingSave()
        errorMessage = nil
        undoTidyBanner = nil
        showRawMarkdown = false
        wikilinkAutocomplete = nil

        let previousID = activeDocument?.id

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
            if recordHistory {
                recordHistoryVisit(leaving: previousID, entering: created.id)
            } else {
                clearNavigationHistory()
            }
            selectedNoteID = created.id
            activeDocument = created
            isDirty = false
            lastSavedAt = created.updatedAt
            activeSelectionLength = 0
            editorReloadToken = UUID()
            refreshActiveBacklinks()
            refreshActiveNoteImages()
            ipc.sendNoteChanged(.created, noteID: created.id, fileURL: created.fileURL)

            if startDictating {
                DispatchQueue.main.async { [weak self] in
                    self?.editorBridge?.focusEditor(moveToEnd: true)
                    self?.startDictation()
                }
            } else if focusEditorAfterCreate {
                DispatchQueue.main.async { [weak self] in
                    self?.editorBridge?.focusEditor(moveToEnd: false)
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
        refreshActiveBacklinks()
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
            refreshActiveBacklinks()
            ipc.sendNoteChanged(.renamed, noteID: renamed.id, fileURL: renamed.fileURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Tags

    func selectTagFilter(_ tag: String?) {
        guard let tag else {
            selectedTag = nil
            return
        }
        if let current = selectedTag, current.caseInsensitiveCompare(tag) == .orderedSame {
            selectedTag = nil
        } else {
            selectedTag = tag
        }
    }

    func toggleTagFilter(_ tag: String) {
        selectTagFilter(tag)
    }

    func addTag(_ raw: String) {
        guard let normalized = NoteTag.normalize(raw) else { return }
        guard var doc = activeDocument else { return }
        let updatedTags = NoteTag.normalizeList(doc.tags + [normalized])
        guard updatedTags != doc.tags else { return }
        doc.tags = updatedTags
        doc.updatedAt = Date()
        persistTagMutation(for: doc)
    }

    func removeTag(_ tag: String) {
        guard var doc = activeDocument else { return }
        let normalizedTarget = NoteTag.normalize(tag) ?? tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let updatedTags = doc.tags.filter { existing in
            let existingNorm = NoteTag.normalize(existing) ?? existing.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return existingNorm != normalizedTarget
        }
        guard updatedTags != doc.tags else { return }
        doc.tags = updatedTags
        doc.updatedAt = Date()
        persistTagMutation(for: doc)
    }

    private func persistTagMutation(for doc: NoteDocument) {
        activeDocument = doc
        updateSidebarSummaryInPlace(for: doc)
        reconcileSelectedTagIfNeeded()

        // If there are unsaved editor edits or the file isn't on disk yet, defer to debounced auto-save
        // so we never clobber in-flight body typing or reset cursor/scroll position.
        if isDirty || doc.fileURL == nil {
            markDirtyAndScheduleSave()
            return
        }

        guard let url = doc.fileURL else { return }
        do {
            let saved = try store.setTags(at: url, tags: doc.tags, now: doc.updatedAt)
            if let savedURL = saved.fileURL {
                let raw = (try? store.loadRawMarkdown(at: savedURL)) ?? NoteMarkdownCodec.encode(saved)
                lastSavedMarkdownByURL[savedURL.standardizedFileURL] = raw
            }
            if activeDocument?.id == saved.id {
                var merged = activeDocument ?? saved
                merged.tags = saved.tags
                merged.updatedAt = saved.updatedAt
                activeDocument = merged
                lastSavedAt = saved.updatedAt
                updateSidebarSummaryInPlace(for: merged)
            }
            reconcileSelectedTagIfNeeded()
            ipc.sendNoteChanged(.updated, noteID: saved.id, fileURL: saved.fileURL)
        } catch {
            errorMessage = error.localizedDescription
            markDirtyAndScheduleSave()
        }
    }

    private func reconcileSelectedTagIfNeeded() {
        guard let activeTag = selectedTag else { return }
        let stillExists = allTags.contains { $0.tag.caseInsensitiveCompare(activeTag) == .orderedSame }
        if !stillExists {
            selectedTag = nil
        }
    }

    // MARK: - Wikilinks, Backlinks & Navigation History

    func resolveWikilinkTarget(_ target: String) -> NoteSummary? {
        NoteLinkIndex.resolve(target: target, in: notes)
    }

    func openWikilink(target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        wikilinkAutocomplete = nil

        if let resolved = NoteLinkIndex.resolve(target: trimmed, in: notes) {
            if resolved.id != activeDocument?.id {
                selectNote(resolved.id, historyMode: .push)
            }
            return
        }

        // Unresolved wikilink: smoothly create the referenced note and open it.
        if let created = createNewNote(
            title: trimmed,
            body: "",
            startDictating: false,
            focusEditorAfterCreate: true,
            recordHistory: true
        ) {
            showStatusNotice(
                String(
                    localized: "Created “\(created.displayTitle)”",
                    comment: "Brief confirmation after clicking an unresolved wikilink to create a new Quill note."
                )
            )
        }
    }

    func openBacklink(_ noteID: UUID) {
        selectNote(noteID, historyMode: .push)
    }

    func goBack() {
        guard !isDictating else { return }
        while let targetID = navigationBackStack.popLast() {
            guard targetID != activeDocument?.id,
                  notes.contains(where: { $0.id == targetID }) else { continue }
            if let currentID = activeDocument?.id {
                if navigationForwardStack.last != currentID {
                    navigationForwardStack.append(currentID)
                    if navigationForwardStack.count > Self.maxNavigationHistoryDepth {
                        navigationForwardStack.removeFirst(navigationForwardStack.count - Self.maxNavigationHistoryDepth)
                    }
                }
            }
            selectNote(targetID, historyMode: .preserve)
            return
        }
    }

    func goForward() {
        guard !isDictating else { return }
        while let targetID = navigationForwardStack.popLast() {
            guard targetID != activeDocument?.id,
                  notes.contains(where: { $0.id == targetID }) else { continue }
            if let currentID = activeDocument?.id {
                if navigationBackStack.last != currentID {
                    navigationBackStack.append(currentID)
                    if navigationBackStack.count > Self.maxNavigationHistoryDepth {
                        navigationBackStack.removeFirst(navigationBackStack.count - Self.maxNavigationHistoryDepth)
                    }
                }
            }
            selectNote(targetID, historyMode: .preserve)
            return
        }
    }

    private func clearNavigationHistory() {
        if !navigationBackStack.isEmpty {
            navigationBackStack = []
        }
        if !navigationForwardStack.isEmpty {
            navigationForwardStack = []
        }
    }

    private func recordHistoryVisit(leaving previousID: UUID?, entering nextID: UUID) {
        guard let previousID, previousID != nextID else { return }
        if navigationBackStack.last != previousID {
            navigationBackStack.append(previousID)
            if navigationBackStack.count > Self.maxNavigationHistoryDepth {
                navigationBackStack.removeFirst(navigationBackStack.count - Self.maxNavigationHistoryDepth)
            }
        }
        navigationForwardStack.removeAll()
    }

    private func pruneNavigationHistory() {
        let validIDs = Set(notes.map(\.id))
        let currentID = activeDocument?.id

        func clean(_ stack: [UUID]) -> [UUID] {
            var cleaned: [UUID] = []
            for id in stack where validIDs.contains(id) {
                if cleaned.last != id {
                    cleaned.append(id)
                }
            }
            if let currentID {
                while cleaned.last == currentID {
                    cleaned.removeLast()
                }
            }
            return cleaned
        }

        let cleanedBack = clean(navigationBackStack)
        if cleanedBack != navigationBackStack {
            navigationBackStack = cleanedBack
        }
        let cleanedForward = clean(navigationForwardStack)
        if cleanedForward != navigationForwardStack {
            navigationForwardStack = cleanedForward
        }
    }

    private func refreshActiveBacklinks() {
        guard let doc = activeDocument else {
            if !activeBacklinks.isEmpty {
                activeBacklinks = []
            }
            return
        }
        let targetSummary: NoteSummary
        if let existing = notes.first(where: { $0.id == doc.id }) {
            targetSummary = existing
        } else {
            let fallbackURL = doc.fileURL ?? store.directory.appendingPathComponent(NoteMarkdownCodec.sanitizedFilename(title: doc.displayTitle))
            targetSummary = doc.makeSummary(fileURL: fallbackURL, modifiedAt: doc.updatedAt)
        }
        let computed = NoteLinkIndex.backlinks(for: targetSummary, in: notes, fullTextByID: fullTextByID)
        if activeBacklinks != computed {
            activeBacklinks = computed
        }
    }

    // MARK: - Live `[[` Wikilink Autocomplete

    func updateWikilinkAutocomplete(triggerRange: NSRange, query: String, caretRect: CGRect) {
        let previous = wikilinkAutocomplete
        let queryChanged = previous?.query != query
        var nextState = QuillWikilinkAutocompleteState(
            triggerRange: triggerRange,
            query: query,
            caretRect: caretRect,
            selectedIndex: queryChanged ? 0 : (previous?.selectedIndex ?? 0)
        )
        let suggestions = NoteLinkIndex.suggestions(
            matching: query,
            excluding: activeDocument?.id,
            in: notes,
            limit: 8
        )
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCreateCandidate = !trimmed.isEmpty && resolveWikilinkTarget(trimmed) == nil
        let total = suggestions.count + (hasCreateCandidate ? 1 : 0)
        if total == 0 {
            nextState.selectedIndex = 0
        } else {
            nextState.selectedIndex = min(max(0, nextState.selectedIndex), total - 1)
        }
        if wikilinkAutocomplete != nextState {
            wikilinkAutocomplete = nextState
        }
    }

    func dismissWikilinkAutocomplete() {
        if wikilinkAutocomplete != nil {
            wikilinkAutocomplete = nil
        }
    }

    func moveWikilinkSelection(delta: Int) {
        guard var state = wikilinkAutocomplete else { return }
        let total = wikilinkTotalOptionCount
        guard total > 0 else { return }
        state.selectedIndex = (state.selectedIndex + delta % total + total) % total
        wikilinkAutocomplete = state
    }

    @discardableResult
    func commitSelectedWikilinkAutocomplete() -> Bool {
        guard let state = wikilinkAutocomplete else { return false }
        let suggestions = wikilinkSuggestions
        if state.selectedIndex >= 0 && state.selectedIndex < suggestions.count {
            commitWikilinkAutocomplete(targetTitle: suggestions[state.selectedIndex].displayTitle)
            return true
        }
        if let createTitle = wikilinkCreateCandidate, state.selectedIndex == suggestions.count {
            commitWikilinkAutocomplete(targetTitle: createTitle)
            return true
        }
        return false
    }

    func commitWikilinkAutocomplete(targetTitle: String) {
        guard let state = wikilinkAutocomplete else { return }
        let range = state.triggerRange
        wikilinkAutocomplete = nil
        editorBridge?.insertWikilinkCompletion(target: targetTitle, replacing: range)
    }

    func updateBody(_ newBody: String, clearUndoTidyBanner: Bool = true) {
        guard var doc = activeDocument, doc.body != newBody else { return }
        let mayAffectImages = newBody.contains("![") || !activeNoteImages.isEmpty
        doc.body = newBody
        doc.updatedAt = Date()
        activeDocument = doc
        fullTextByID[doc.id] = newBody
        if clearUndoTidyBanner && undoTidyBanner?.noteID == doc.id {
            undoTidyBanner = nil
        }
        if mayAffectImages {
            refreshActiveNoteImages()
        }
        scheduleSidebarSummaryRefresh()
        markDirtyAndScheduleSave()
    }

    private var sidebarSummaryTask: Task<Void, Never>?

    private func scheduleSidebarSummaryRefresh() {
        sidebarSummaryTask?.cancel()
        sidebarSummaryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, let doc = self.activeDocument else { return }
            self.updateSidebarSummaryInPlace(for: doc)
        }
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
            ipc.sendNoteChanged(.updated, noteID: updated.id, fileURL: updated.fileURL)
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
            clearNavigationHistory()
            selectedNoteID = copy.id
            activeDocument = copy
            isDirty = false
            lastSavedAt = copy.updatedAt
            undoTidyBanner = nil
            wikilinkAutocomplete = nil
            editorReloadToken = UUID()
            refreshActiveBacklinks()
            refreshActiveNoteImages()
            ipc.sendNoteChanged(.created, noteID: copy.id, fileURL: copy.fileURL)
            showStatusNotice(String(localized: "Duplicated note", comment: "Brief confirmation after duplicating a Quill note."))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func duplicateActive() {
        guard let doc = activeDocument, let url = doc.fileURL else { return }
        duplicate(summary: doc.makeSummary(fileURL: url))
    }

    // MARK: - Image Assets

    var activeNoteImageTotalBytes: Int64 {
        var seen = Set<String>()
        var total: Int64 = 0
        for asset in activeNoteImages {
            let key = asset.relativePath.lowercased()
            if seen.insert(key).inserted, let bytes = asset.fileSizeBytes {
                total += bytes
            }
        }
        return total
    }

    var unusedDiskImageTotalBytes: Int64 {
        unusedDiskImages.reduce(0) { $0 + $1.fileSizeBytes }
    }

    func refreshActiveNoteImages() {
        guard let body = activeDocument?.body else {
            if !activeNoteImages.isEmpty { activeNoteImages = [] }
            return
        }
        let resolved = store.localImageAssets(in: body)
        if activeNoteImages != resolved {
            activeNoteImages = resolved
        }
    }

    func refreshUnusedDiskImages() {
        let bodies = allNoteBodies()
        let unused = store.unusedImageAssets(referencedByBodies: bodies)
        if unusedDiskImages != unused {
            unusedDiskImages = unused
        }
    }

    private func allNoteBodies(excluding excludedID: UUID? = nil) -> [String] {
        var bodies: [String] = []
        bodies.reserveCapacity(notes.count)
        for note in notes {
            if note.id == excludedID { continue }
            if activeDocument?.id == note.id, let activeBody = activeDocument?.body {
                bodies.append(activeBody)
            } else if let cached = fullTextByID[note.id] {
                bodies.append(cached)
            } else if let loaded = try? store.load(at: note.fileURL) {
                bodies.append(loaded.body)
            }
        }
        return bodies
    }

    func imageUsageCount(forRelativePath relativePath: String) -> Int {
        let key = relativePath.lowercased()
        var count = 0
        for note in notes {
            let body: String
            if activeDocument?.id == note.id, let activeBody = activeDocument?.body {
                body = activeBody
            } else if let cached = fullTextByID[note.id] {
                body = cached
            } else if let loaded = try? store.load(at: note.fileURL) {
                body = loaded.body
            } else {
                continue
            }
            if store.referencedAssetPaths(in: body).contains(key) {
                count += 1
            }
        }
        return count
    }

    /// Saves pasted/dropped image bytes into `<notes>/assets/` and returns its relative Markdown destination.
    @discardableResult
    func importImageAsset(
        data: Data,
        fileExtension: String,
        altText: String = "",
        baseName: String? = nil
    ) -> String? {
        guard activeDocument != nil else { return nil }
        do {
            let relativePath = try store.saveImageAsset(
                data: data,
                fileExtension: fileExtension,
                baseName: baseName
            )
            refreshActiveNoteImages()
            ipc.sendNoteChanged(.updated, noteID: activeDocument?.id, fileURL: activeDocument?.fileURL)
            return NoteImages.markdownLink(altText: altText, relativePath: relativePath)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Counts existing local image files referenced exclusively by `summary` (safe to remove with the note).
    func removableImageStats(for summary: NoteSummary) -> (count: Int, totalBytes: Int64) {
        let noteBody: String
        if activeDocument?.id == summary.id, let activeBody = activeDocument?.body {
            noteBody = activeBody
        } else if let cached = fullTextByID[summary.id] {
            noteBody = cached
        } else if let loaded = try? store.load(at: summary.fileURL) {
            noteBody = loaded.body
        } else {
            return (0, 0)
        }

        let assets = store.localImageAssets(in: noteBody)
        guard !assets.isEmpty else { return (0, 0) }

        var otherReferenced = Set<String>()
        for otherBody in allNoteBodies(excluding: summary.id) {
            otherReferenced.formUnion(store.referencedAssetPaths(in: otherBody))
        }

        var seen = Set<String>()
        var count = 0
        var totalBytes: Int64 = 0
        for asset in assets where asset.existsOnDisk {
            let key = asset.relativePath.lowercased()
            guard seen.insert(key).inserted, !otherReferenced.contains(key) else { continue }
            count += 1
            totalBytes += asset.fileSizeBytes ?? 0
        }
        return (count, totalBytes)
    }

    func removeImageAsset(_ asset: NoteImageAsset, deleteFromDisk: Bool) {
        guard let doc = activeDocument else { return }
        // Re-locate exact reference in current body in case offsets shifted slightly.
        let currentRefs = NoteImages.extractReferences(in: doc.body)
        let matchingRef = currentRefs.first(where: { $0.utf16Range == asset.reference.utf16Range })
            ?? currentRefs.first(where: {
                guard let resolved = NoteImages.resolveLocalURL(for: $0.destination, notesDirectory: store.directory) else { return false }
                return resolved.relativePath.lowercased() == asset.relativePath.lowercased()
            })

        let updatedBody: String
        if let matchingRef {
            updatedBody = NoteImages.removingReference(matchingRef, from: doc.body)
        } else {
            updatedBody = doc.body
        }

        applyBodyMutationForImageRemoval(
            updatedBody,
            actionName: deleteFromDisk
                ? String(localized: "Delete Image", comment: "Undo action name when removing an image reference and deleting its file in Quill.")
                : String(localized: "Remove Image", comment: "Undo action name when removing an image reference from a Quill note.")
        )

        var deletedFile = false
        if deleteFromDisk {
            let remainingBodies = allNoteBodies()
            do {
                deletedFile = try store.deleteImageAssetIfUnreferenced(
                    relativePath: asset.relativePath,
                    remainingBodies: remainingBodies,
                    moveToTrash: true
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        flushPendingSave()
        refreshActiveNoteImages()
        refreshUnusedDiskImages()
        ipc.sendNoteChanged(.updated, noteID: doc.id, fileURL: doc.fileURL)

        if deleteFromDisk {
            if deletedFile {
                showStatusNotice(String(localized: "Moved image to Trash", comment: "Confirmation after removing an image from a Quill note and moving its file to Trash."))
            } else {
                showStatusNotice(String(localized: "Removed link — file still referenced", comment: "Notice when removing an image reference whose file is still used elsewhere."))
            }
        } else {
            showStatusNotice(String(localized: "Removed image from note", comment: "Confirmation after removing a Markdown image link without deleting the file."))
        }
    }

    func removeAllImagesFromActiveNote(deleteFromDisk: Bool) {
        guard let doc = activeDocument else { return }
        let assets = store.localImageAssets(in: doc.body)
        guard !assets.isEmpty else { return }

        let targetPaths = Set(assets.map(\.relativePath))
        let updatedBody = NoteImages.removingReferences(
            matchingRelativePaths: targetPaths,
            notesDirectory: store.directory,
            from: doc.body
        )

        applyBodyMutationForImageRemoval(
            updatedBody,
            actionName: deleteFromDisk
                ? String(localized: "Delete All Images", comment: "Undo action name when removing all images from a Quill note and deleting their files.")
                : String(localized: "Remove All Images", comment: "Undo action name when removing all image references from a Quill note.")
        )

        var deletedCount = 0
        if deleteFromDisk {
            let remainingBodies = allNoteBodies()
            for relPath in targetPaths {
                if (try? store.deleteImageAssetIfUnreferenced(relativePath: relPath, remainingBodies: remainingBodies, moveToTrash: true)) == true {
                    deletedCount += 1
                }
            }
        }

        flushPendingSave()
        refreshActiveNoteImages()
        refreshUnusedDiskImages()
        ipc.sendNoteChanged(.updated, noteID: doc.id, fileURL: doc.fileURL)

        if deleteFromDisk {
            if deletedCount > 0 {
                showStatusNotice(
                    deletedCount == 1
                        ? String(localized: "Moved 1 image to Trash", comment: "Notice after trashing one unreferenced image from a Quill note.")
                        : String(localized: "Moved \(deletedCount) images to Trash", comment: "Notice after trashing multiple unreferenced images from a Quill note.")
                )
            } else {
                showStatusNotice(String(localized: "Removed links — files still referenced", comment: "Notice when image files are kept because other notes reference them."))
            }
        } else {
            showStatusNotice(String(localized: "Removed images from note", comment: "Confirmation after removing all image links from a Quill note."))
        }
    }

    func deleteUnusedDiskImage(_ asset: NoteDiskImageAsset) {
        do {
            if try store.deleteImageAsset(at: asset.fileURL, moveToTrash: true) {
                ipc.sendNoteChanged(.updated)
                showStatusNotice(String(localized: "Moved unused image to Trash", comment: "Confirmation after deleting an orphaned image file from the Quill assets folder."))
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refreshUnusedDiskImages()
    }

    func deleteAllUnusedDiskImages() {
        refreshUnusedDiskImages()
        let items = unusedDiskImages
        guard !items.isEmpty else { return }
        var removed = 0
        for item in items {
            do {
                if try store.deleteImageAsset(at: item.fileURL, moveToTrash: true) {
                    removed += 1
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        refreshUnusedDiskImages()
        if removed > 0 {
            ipc.sendNoteChanged(.updated)
            showStatusNotice(
                removed == 1
                    ? String(localized: "Moved 1 unused image to Trash", comment: "Confirmation after deleting one orphaned image file.")
                    : String(localized: "Moved \(removed) unused images to Trash", comment: "Confirmation after deleting multiple orphaned image files.")
            )
        }
    }

    func openImageAsset(_ asset: NoteImageAsset) {
        guard asset.existsOnDisk else { return }
        NSWorkspace.shared.open(asset.fileURL)
    }

    func revealImageURL(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyImageRelativePath(_ asset: NoteImageAsset) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(asset.relativePath, forType: .string)
        showStatusNotice(String(localized: "Copied image path", comment: "Confirmation after copying a local image's relative Markdown path."))
    }

    private func applyBodyMutationForImageRemoval(_ updatedBody: String, actionName: String) {
        guard let doc = activeDocument, updatedBody != doc.body else { return }
        if !showRawMarkdown, let bridge = editorBridge {
            bridge.applyUndoableReplacement(updatedBody, in: nil, actionName: actionName)
        } else {
            updateBody(updatedBody)
            editorReloadToken = UUID()
        }
    }

    func moveToTrash(summary: NoteSummary, deleteUnreferencedImages: Bool = false) {
        if activeDocument?.id == summary.id {
            autoSaveTask?.cancel()
            autoSaveTask = nil
            isDirty = false
            if isDictating { cancelDictation() }
        }

        let candidateImagePaths: Set<String>
        let otherBodies: [String]
        if deleteUnreferencedImages {
            let noteBody: String
            if activeDocument?.id == summary.id, let activeBody = activeDocument?.body {
                noteBody = activeBody
            } else if let cached = fullTextByID[summary.id] {
                noteBody = cached
            } else if let loaded = try? store.load(at: summary.fileURL) {
                noteBody = loaded.body
            } else {
                noteBody = ""
            }
            candidateImagePaths = store.referencedAssetPaths(in: noteBody)
            otherBodies = allNoteBodies(excluding: summary.id)
        } else {
            candidateImagePaths = []
            otherBodies = []
        }

        do {
            try store.moveToTrash(at: summary.fileURL)
            lastSavedMarkdownByURL.removeValue(forKey: summary.fileURL.standardizedFileURL)
            let removedIndex = notes.firstIndex(where: { $0.id == summary.id })
            notes.removeAll { $0.id == summary.id }
            fullTextByID.removeValue(forKey: summary.id)

            var removedImageCount = 0
            if deleteUnreferencedImages {
                for relPath in candidateImagePaths {
                    if (try? store.deleteImageAssetIfUnreferenced(relativePath: relPath, remainingBodies: otherBodies, moveToTrash: true)) == true {
                        removedImageCount += 1
                    }
                }
            }

            if activeDocument?.id == summary.id {
                undoTidyBanner = nil
                wikilinkAutocomplete = nil
                if !notes.isEmpty {
                    let nextIndex = min(removedIndex ?? 0, notes.count - 1)
                    let next = notes[nextIndex]
                    selectedNoteID = next.id
                    loadDocument(from: next, bumpEditorToken: true)
                } else {
                    selectedNoteID = nil
                    activeDocument = nil
                    lastSavedAt = nil
                    activeNoteImages = []
                    editorReloadToken = UUID()
                }
            }
            reconcileSelectedTagIfNeeded()
            pruneNavigationHistory()
            refreshActiveBacklinks()
            refreshUnusedDiskImages()
            ipc.sendPruneConflictsRequest()
            ipc.sendNoteChanged(.deleted, noteID: summary.id, fileURL: summary.fileURL)

            if removedImageCount > 0 {
                showStatusNotice(
                    removedImageCount == 1
                        ? String(localized: "Moved note and 1 image to Trash", comment: "Confirmation after moving a note and its exclusive image to Trash.")
                        : String(localized: "Moved note and \(removedImageCount) images to Trash", comment: "Confirmation after moving a note and its exclusive images to Trash.")
                )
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

        setNotesDirectory(url)
    }

    func resetNotesFolder() {
        setNotesDirectory(nil)
    }

    func setNotesDirectory(_ url: URL?, notifyHost: Bool = true) {
        flushPendingSave()
        store.setDirectory(url)
        folderRevision += 1
        selectedNoteID = nil
        activeDocument = nil
        selectedTag = nil
        navigationBackStack = []
        navigationForwardStack = []
        activeBacklinks = []
        activeNoteImages = []
        unusedDiskImages = []
        wikilinkAutocomplete = nil
        lastSavedMarkdownByURL.removeAll()
        restartWatcher()
        reloadNotes(selectFirstIfNeeded: true)
        if notifyHost {
            ipc.sendNotesDirectoryChanged(url)
            ipc.sendNoteChanged(.folderChanged)
        }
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
        sidebarSummaryTask?.cancel()
        sidebarSummaryTask = nil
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
            ipc.sendNoteChanged(.updated, noteID: saved.id, fileURL: saved.fileURL)
            pushActiveNoteToHost()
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
        guard tidierIsAvailable else {
            errorMessage = tidierAvailabilityReason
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
        let targetRange = isSelection ? selection?.range : nil

        errorMessage = nil
        isTidyingMarkdown = true
        tidyTask?.cancel()
        tidyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTidyingMarkdown = false }
            do {
                let tidied = try await self.ipc.tidyMarkdown(
                    text: sourceText,
                    scope: isSelection ? .selection : .fullNote,
                    title: isSelection ? nil : title
                )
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
        guard autoTidyVoiceNotes, tidierIsAvailable, !isTidyingMarkdown else { return }
        guard let doc = activeDocument, doc.id == noteID else { return }

        let nsBody = doc.body as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= nsBody.length, range.length > 0 else { return }
        let segment = nsBody.substring(with: range)
        guard segment.trimmingCharacters(in: .whitespacesAndNewlines).count >= 24 else { return }

        let isWholeNote = range.location == 0 && range.length == nsBody.length
        let expectedNoteID = doc.id
        let expectedBody = doc.body
        let title = doc.title

        isTidyingMarkdown = true
        tidyTask?.cancel()
        tidyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isTidyingMarkdown = false }
            do {
                let tidied = try await self.ipc.tidyMarkdown(
                    text: segment,
                    scope: isWholeNote ? .fullNote : .selection,
                    title: isWholeNote ? title : nil
                )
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
        if activeDocument == nil {
            guard createNewNote(startDictating: false) != nil else { return }
        }
        guard let targetNoteID = activeDocument?.id else { return }
        errorMessage = nil
        showRawMarkdown = false
        wikilinkAutocomplete = nil
        dictationPhase = .recording
        editorBridge?.beginLiveDictationSession()
        ipc.startDictation(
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
        ipc.stopDictation()
    }

    func cancelDictation() {
        pendingNoteSwitchAfterDictation = nil
        guard isDictating else { return }
        ipc.cancelDictation()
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

        if let pendingSwitch = pendingNoteSwitchAfterDictation {
            pendingNoteSwitchAfterDictation = nil
            selectNote(pendingSwitch.id, historyMode: pendingSwitch.historyMode)
            return
        }

        if let insertedRange, autoTidyVoiceNotes {
            autoTidyDictatedRange(insertedRange, noteID: noteID)
        }
    }

    private func handleDictationCancelled() {
        dictationPhase = .idle
        editorBridge?.cancelLiveDictation()
        if let pendingSwitch = pendingNoteSwitchAfterDictation {
            pendingNoteSwitchAfterDictation = nil
            selectNote(pendingSwitch.id, historyMode: pendingSwitch.historyMode)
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
