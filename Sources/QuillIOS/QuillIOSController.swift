import CorvanibCore
import Foundation
import SwiftUI
import UIKit

/// Lifecycle of in-app live voice dictation inside a Quill note on iOS.
enum QuillIOSDictationPhase: Equatable {
    case idle
    case preparing
    case recording
    case transcribing

    var isActive: Bool {
        self != .idle
    }
}

/// Formatting commands exposed to Quill's iOS keyboard accessory toolbar.
enum QuillIOSFormattingAction: CaseIterable {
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

/// Live `[[` wikilink autocomplete state driven by the active UIKit `UITextView`.
struct QuillIOSWikilinkAutocompleteState: Equatable {
    /// UTF-16 range from the opening `[[` through the current caret position.
    let triggerRange: NSRange
    /// Query typed after `[[` up to the caret.
    let query: String
}

/// Imperative bridge between `QuillIOSController` and the active UIKit `UITextView` coordinator.
@MainActor
protocol QuillIOSEditorBridge: AnyObject {
    func applyFormatting(_ action: QuillIOSFormattingAction)
    func selectedTextAndRange() -> (text: String, range: NSRange)?
    func applyUndoableReplacement(_ replacement: String, in range: NSRange?, actionName: String)
    func insertWikilinkCompletion(target: String, replacing range: NSRange)
    func focusEditor(moveToEnd: Bool)
    func dismissKeyboard()
    func beginLiveDictationSession()
    func applyLiveDictationUpdate(_ update: LiveTranscriptUpdate)
    func commitLiveDictation(_ finalText: String) -> NSRange?
    func cancelLiveDictation()
}

/// Main `@MainActor` controller for Quill for iOS: notes store, tags, wikilinks, backlinks,
/// live streaming on-device dictation (`DictationPipeline`), model management, personal dictionary,
/// Apple Intelligence Markdown tidying, and Git Sync wiring.
@MainActor
final class QuillIOSController: ObservableObject {
    struct UndoTidySnapshot: Equatable {
        let noteID: UUID
        let previousBody: String
        let isSelectionTidy: Bool
    }

    private static let autoTidyVoiceDefaultsKey = "quill.ios.autoTidyVoiceNotes"
    private static let speechModelDefaultsKey = "quill.ios.speechModel"
    private static let cleanupEnabledDefaultsKey = "quill.ios.cleanupEnabled"
    private static let cleanupModelDefaultsKey = "quill.ios.cleanupModel"
    private static let autoSaveDebounceInterval: Duration = .milliseconds(450)
    private static let maxNavigationHistoryDepth = 50

    let store: NoteStore
    let dictionary: DictionaryStore
    let gitSync: QuillIOSGitSyncController
    let pipeline: DictationPipeline
    weak var editorBridge: (any QuillIOSEditorBridge)?

    // MARK: - Published Notes State

    @Published private(set) var notes: [NoteSummary] = []
    @Published private(set) var activeDocument: NoteDocument?
    @Published var selectedNoteID: UUID?
    @Published var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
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
    @Published private(set) var tidierAvailability: NoteMarkdownTidierAvailability = NoteMarkdownTidier.currentAvailability()
    @Published var autoTidyVoiceNotes: Bool = UserDefaults.standard.bool(forKey: QuillIOSController.autoTidyVoiceDefaultsKey) {
        didSet {
            UserDefaults.standard.set(autoTidyVoiceNotes, forKey: Self.autoTidyVoiceDefaultsKey)
        }
    }
    @Published private(set) var undoTidyBanner: UndoTidySnapshot?
    @Published private(set) var lastSavedAt: Date?
    @Published private(set) var isDirty: Bool = false
    @Published private(set) var activeSelectionLength: Int = 0
    @Published private(set) var activeBacklinks: [NoteBacklink] = []
    @Published private(set) var navigationBackStack: [UUID] = []
    @Published private(set) var navigationForwardStack: [UUID] = []
    @Published private(set) var wikilinkAutocomplete: QuillIOSWikilinkAutocompleteState?
    @Published private(set) var editorReloadToken: UUID = UUID()
    @Published private(set) var focusTitleToken: UUID?

    // MARK: - Published Voice & Model State

    @Published private(set) var dictationPhase: QuillIOSDictationPhase = .idle
    /// Non-`@Published` so 30–60 Hz audio meter ticks are polled directly by `CorvanibDitheredAudioWave`'s
    /// `TimelineView` without invalidating the entire SwiftUI navigation/editor tree.
    private(set) var audioLevel: Float = 0
    @Published private(set) var isSpeechModelWarm: Bool = false
    @Published var selectedSpeechModel: SpeechModel
    @Published var cleanupEnabled: Bool
    @Published var selectedCleanupModel: CleanupModel
    @Published private(set) var downloadingSpeechModel: SpeechModel?
    @Published private(set) var downloadingCleanupModel: CleanupModel?
    @Published private(set) var modelDownloadProgress: Double?
    @Published private(set) var modelDownloadStatus: String?
    @Published private(set) var modelRevision: Int = 0
    @Published var showDownloadModelPrompt: Bool = false
    @Published var showSettingsSheet: Bool = false
    @Published var settingsInitialTab: SettingsSectionFocus = .sync

    enum SettingsSectionFocus: Equatable {
        case sync
        case models
        case dictionary
    }

    // MARK: - Internal State

    private var fullTextByID: [UUID: String] = [:]
    private var hasLoadedOnce = false
    private var watcherTask: Task<Void, Never>?
    private var autoSaveTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var tidyTask: Task<Void, Never>?
    private var dictationTask: Task<Void, Never>?
    private var modelDownloadTask: Task<Void, Never>?
    private var warmUpTask: Task<Void, Error>?
    private var warmUpTaskID: UUID?
    private var memoryWarningObserver: NSObjectProtocol?
    private var audioLevelTask: Task<Void, Never>?
    private var liveTranscriptTask: Task<Void, Never>?
    private var pipelineEventsTask: Task<Void, Never>?
    private var pipelineProgressTask: Task<Void, Never>?
    private var lastSavedMarkdownByURL: [URL: String] = [:]
    private var activeDictationNoteID: UUID?
    private var pendingNoteSwitchAfterDictation: UUID?

    // MARK: - Init & Wiring

    init() {
        AppStorage.shared.migrateIfNeeded()

        let dictionary = DictionaryStore()
        let gitSync = QuillIOSGitSyncController()
        let store = NoteStore()

        if gitSync.config.isEnabled {
            store.setDirectory(gitSync.config.notesDirectoryURL)
        } else {
            store.setDirectory(nil)
        }

        let storedSpeech: SpeechModel = {
            if let raw = UserDefaults.standard.string(forKey: Self.speechModelDefaultsKey),
               let parsed = SpeechModel(rawValue: raw),
               parsed.isSupportedOnCurrentPlatform {
                return parsed
            }
            return .parakeetV3
        }()

        let storedCleanupModel: CleanupModel = {
            if let raw = UserDefaults.standard.string(forKey: Self.cleanupModelDefaultsKey),
               let parsed = CleanupModel(storedRawValue: raw),
               parsed.isSupportedOnCurrentPlatform {
                return parsed
            }
            return .corvanibTagger68M
        }()

        let storedCleanupEnabled: Bool = {
            if UserDefaults.standard.object(forKey: Self.cleanupEnabledDefaultsKey) != nil {
                return UserDefaults.standard.bool(forKey: Self.cleanupEnabledDefaultsKey)
            }
            return storedCleanupModel.isInstalled
        }()

        self.store = store
        self.dictionary = dictionary
        self.gitSync = gitSync
        self.selectedSpeechModel = storedSpeech
        self.selectedCleanupModel = storedCleanupModel
        self.cleanupEnabled = storedCleanupEnabled
        self.pipeline = DictationPipeline(
            dictionary: dictionary,
            cleanupModel: storedCleanupModel,
            speechModel: storedSpeech,
            cleanupEnabled: storedCleanupEnabled && storedCleanupModel.isInstalled,
            streamingEnabled: true
        )

        wireGitSyncHooks()
        startPipelineObservers()
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        watcherTask?.cancel()
        autoSaveTask?.cancel()
        noticeTask?.cancel()
        tidyTask?.cancel()
        dictationTask?.cancel()
        modelDownloadTask?.cancel()
        warmUpTask?.cancel()
        audioLevelTask?.cancel()
        liveTranscriptTask?.cancel()
        pipelineEventsTask?.cancel()
        pipelineProgressTask?.cancel()
    }

    private func wireGitSyncHooks() {
        gitSync.isBusyProvider = { [weak self] in
            guard let self else { return false }
            return self.isDictating || self.isTidyingMarkdown
        }
        gitSync.isActivelyRecordingProvider = { [weak self] in
            self?.isDictating ?? false
        }
        gitSync.flushPendingLocalSaves = { [weak self] in
            self?.flushPendingSave()
        }
        gitSync.reloadNotesFromDisk = { [weak self] in
            await self?.reloadFromDisk(selectFirstIfNeeded: false)
        }
        gitSync.applyNotesDirectory = { [weak self] url in
            self?.setNotesDirectory(url)
        }
        gitSync.currentNotesDirectoryProvider = { [weak self] in
            self?.store.directory ?? AppStorage.shared.defaultNotesDirectory()
        }
    }

    private func startPipelineObservers() {
        let pipeline = self.pipeline

        audioLevelTask = Task { [weak self] in
            let stream = await pipeline.audioLevel
            for await level in stream {
                guard !Task.isCancelled, let self else { break }
                if self.dictationPhase == .recording {
                    self.audioLevel = level
                } else if self.audioLevel != 0 {
                    self.audioLevel = 0
                }
            }
        }

        liveTranscriptTask = Task { [weak self] in
            let stream = await pipeline.liveTranscriptStream
            for await update in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleLiveTranscriptUpdate(update)
            }
        }

        pipelineEventsTask = Task { [weak self] in
            let stream = await pipeline.events
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                if case .maxDurationReached = event, self.dictationPhase == .recording {
                    self.stopDictation()
                }
            }
        }

        pipelineProgressTask = Task { [weak self] in
            let stream = await pipeline.progress
            for await progress in stream {
                guard !Task.isCancelled, let self else { break }
                if self.downloadingSpeechModel != nil || self.dictationPhase == .preparing {
                    self.modelDownloadProgress = progress.fractionCompleted
                    self.modelDownloadStatus = progress.phase
                }
            }
        }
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

    var dictationPreparingLabel: String {
        isSpeechModelWarm ? "Starting mic…" : "Loading \(selectedSpeechModel.shortName)…"
    }

    var hasTextSelection: Bool {
        activeSelectionLength > 0 && !showRawMarkdown
    }

    var supportedSpeechModels: [SpeechModel] {
        SpeechModel.allCases.filter(\.isSupportedOnCurrentPlatform)
    }

    var supportedCleanupModels: [CleanupModel] {
        CleanupModel.allCases.filter(\.isSupportedOnCurrentPlatform)
    }

    var isAnySpeechModelInstalled: Bool {
        _ = modelRevision
        return supportedSpeechModels.contains(where: \.isInstalled)
    }

    var isSelectedSpeechModelInstalled: Bool {
        _ = modelRevision
        return selectedSpeechModel.isInstalled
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

    var previousNavigationNote: NoteSummary? {
        let currentID = activeDocument?.id
        for id in navigationBackStack.reversed() {
            if id != currentID, let match = notes.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    var nextNavigationNote: NoteSummary? {
        let currentID = activeDocument?.id
        for id in navigationForwardStack.reversed() {
            if id != currentID, let match = notes.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    var canGoBack: Bool {
        previousNavigationNote != nil
    }

    var canGoForward: Bool {
        nextNavigationNote != nil
    }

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

    // MARK: - Lifecycle & Scene Phase

    func ensureLoaded() {
        refreshTidierAvailability()
        if !hasLoadedOnce {
            hasLoadedOnce = true
            reloadNotes(selectFirstIfNeeded: false)
            gitSync.startIfEnabled()
        }
        startWatcherIfNeeded()
        startModelWarmUpIfNeeded()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            refreshTidierAvailability()
            modelRevision += 1
            if hasLoadedOnce {
                reloadNotes(selectFirstIfNeeded: false)
            }
            startModelWarmUpIfNeeded()
        case .inactive:
            flushPendingSave()
        case .background:
            if dictationPhase == .recording {
                stopDictation()
            }
            flushPendingSave()
        @unknown default:
            break
        }
        gitSync.handleScenePhaseChange(phase)
    }

    private func handleMemoryWarning() {
        guard !isDictating, downloadingSpeechModel == nil, downloadingCleanupModel == nil else { return }
        warmUpTask?.cancel()
        warmUpTask = nil
        warmUpTaskID = nil
        isSpeechModelWarm = false
        let pipeline = self.pipeline
        Task {
            _ = await pipeline.unloadIfIdle(reason: "iOS memory warning")
        }
    }

    private func startModelWarmUpIfNeeded(forceRestart: Bool = false) {
        guard !isDictating,
              downloadingSpeechModel == nil,
              downloadingCleanupModel == nil,
              selectedSpeechModel.isInstalled else { return }
        if !forceRestart, warmUpTask != nil { return }
        if !forceRestart, isSpeechModelWarm { return }

        let previous = warmUpTask
        let taskID = UUID()
        warmUpTaskID = taskID
        let targetSpeech = selectedSpeechModel
        let targetCleanup = selectedCleanupModel
        let shouldRunCleanup = cleanupEnabled && targetCleanup.isInstalled
        let pipeline = self.pipeline

        let task = Task<Void, Error>(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.warmUpTaskID == taskID else { return }
                    self.warmUpTask = nil
                    self.warmUpTaskID = nil
                }
            }
            if let previous {
                previous.cancel()
                _ = try? await previous.value
            }
            try Task.checkCancellation()
            await pipeline.setSpeechModel(targetSpeech)
            await pipeline.setCleanupModel(targetCleanup)
            await pipeline.setCleanupEnabled(shouldRunCleanup)
            if await !pipeline.isPrepared {
                try await pipeline.prepare()
            }
            try Task.checkCancellation()
            await MainActor.run { [weak self] in
                guard let self, self.warmUpTaskID == taskID else { return }
                self.isSpeechModelWarm = true
            }
        }
        warmUpTask = task
    }

    private func cancelAndAwaitModelWarmUp() async {
        guard let previous = warmUpTask else { return }
        warmUpTask = nil
        warmUpTaskID = nil
        previous.cancel()
        _ = try? await previous.value
    }

    func refreshTidierAvailability() {
        let current = NoteMarkdownTidier.currentAvailability()
        if current != tidierAvailability {
            tidierAvailability = current
        }
    }

    func openSettings(focus: SettingsSectionFocus = .sync) {
        settingsInitialTab = focus
        showSettingsSheet = true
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

    func reloadFromDisk(preferSelecting preferredID: UUID? = nil, selectFirstIfNeeded: Bool = false) async {
        let store = self.store
        let loaded: Result<(summaries: [NoteSummary], fullTextByID: [UUID: String]), Error> = await Task.detached(priority: .userInitiated) {
            Result { try store.listNotesWithFullText() }
        }.value

        switch loaded {
        case .success(let payload):
            applyLoadedNotes(
                summaries: payload.summaries,
                fullTextByID: payload.fullTextByID,
                preferSelecting: preferredID,
                selectFirstIfNeeded: selectFirstIfNeeded
            )
            gitSync.pruneDeletedConflicts(persist: true)
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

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
                            }
                        }
                    }
                }
            }
        } else if selectFirstIfNeeded, let first = mergedSummaries.first {
            selectedNoteID = first.id
            loadDocument(from: first, bumpEditorToken: true)
        } else if let currentID = selectedNoteID, !mergedSummaries.contains(where: { $0.id == currentID }) {
            selectedNoteID = nil
            activeDocument = nil
            preferredCompactColumn = .sidebar
            isDirty = false
            lastSavedAt = nil
            undoTidyBanner = nil
            wikilinkAutocomplete = nil
            editorReloadToken = UUID()
        }

        reconcileSelectedTagIfNeeded()
        pruneNavigationHistory()
        refreshActiveBacklinks()
    }

    @discardableResult
    private func loadDocument(from summary: NoteSummary, bumpEditorToken: Bool) -> Bool {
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
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Note Selection & CRUD

    /// Selects a note directly from the Notes list or external open.
    /// Always clears reference-traversal Back/Forward history so breadcrumbs only appear
    /// when following a `[[wikilink]]` or backlink.
    func selectNote(_ id: UUID?) {
        guard let id else {
            flushPendingSave()
            clearNavigationHistory()
            selectedNoteID = nil
            activeDocument = nil
            wikilinkAutocomplete = nil
            activeBacklinks = []
            preferredCompactColumn = .sidebar
            return
        }
        if selectedNoteID == id && activeDocument?.id == id {
            preferredCompactColumn = .detail
            return
        }
        if isDictating {
            switch dictationPhase {
            case .preparing:
                cancelDictation()
            case .recording:
                pendingNoteSwitchAfterDictation = id
                stopDictation()
                return
            case .transcribing:
                pendingNoteSwitchAfterDictation = id
                return
            case .idle:
                break
            }
        }
        flushPendingSave()
        guard let summary = notes.first(where: { $0.id == id }) else { return }
        clearNavigationHistory()
        showRawMarkdown = false
        wikilinkAutocomplete = nil
        loadDocument(from: summary, bumpEditorToken: true)
        preferredCompactColumn = .detail
    }

    func handleCompactReturnedToSidebar() {
        if dictationPhase == .recording {
            stopDictation()
        } else if dictationPhase == .preparing {
            cancelDictation()
        }
        flushPendingSave()
        clearNavigationHistory()
        if selectedNoteID != nil {
            selectedNoteID = nil
        }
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
        if startDictating && !selectedSpeechModel.isInstalled {
            if let fallback = supportedSpeechModels.first(where: \.isInstalled) {
                selectSpeechModel(fallback)
            } else {
                showDownloadModelPrompt = true
                return nil
            }
        }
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
            let initialTags: [String] = selectedTag.map { [$0] } ?? []
            let created = try store.createNote(title: title, body: body, tags: initialTags)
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
            preferredCompactColumn = .detail
            isDirty = false
            lastSavedAt = created.updatedAt
            activeSelectionLength = 0
            editorReloadToken = UUID()
            refreshActiveBacklinks()
            gitSync.noteLocalChange()

            if startDictating {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.startDictation()
                }
            } else if focusEditorAfterCreate {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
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
            gitSync.noteLocalChange()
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
            gitSync.noteLocalChange()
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

    // MARK: - Wikilinks, Backlinks & History

    func resolveWikilinkTarget(_ target: String) -> NoteSummary? {
        NoteLinkIndex.resolve(target: target, in: notes)
    }

    func openWikilink(target: String) {
        guard !isDictating else { return }
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        wikilinkAutocomplete = nil

        if let resolved = NoteLinkIndex.resolve(target: trimmed, in: notes) {
            if resolved.id != activeDocument?.id {
                navigateToReference(noteID: resolved.id)
            }
            return
        }

        if let created = createNewNote(
            title: trimmed,
            body: "",
            startDictating: false,
            focusEditorAfterCreate: true,
            recordHistory: true
        ) {
            showStatusNotice("Created “\(created.displayTitle)”")
        }
    }

    func openBacklink(_ backlink: NoteBacklink) {
        guard !isDictating else { return }
        guard backlink.source.id != activeDocument?.id else { return }
        navigateToReference(noteID: backlink.source.id)
    }

    private func navigateToReference(noteID targetID: UUID) {
        flushPendingSave()
        guard let summary = notes.first(where: { $0.id == targetID }) else { return }
        let previousID = activeDocument?.id
        showRawMarkdown = false
        wikilinkAutocomplete = nil
        editorBridge?.dismissKeyboard()
        guard loadDocument(from: summary, bumpEditorToken: true) else { return }
        recordHistoryVisit(leaving: previousID, entering: summary.id)
        selectedNoteID = summary.id
        preferredCompactColumn = .detail
    }

    func goBack() {
        guard !isDictating else { return }
        flushPendingSave()
        let currentID = activeDocument?.id
        while let prevID = navigationBackStack.popLast() {
            guard prevID != currentID,
                  let summary = notes.first(where: { $0.id == prevID }) else { continue }
            showRawMarkdown = false
            wikilinkAutocomplete = nil
            editorBridge?.dismissKeyboard()
            if loadDocument(from: summary, bumpEditorToken: true) {
                if let currentID, navigationForwardStack.last != currentID {
                    navigationForwardStack.append(currentID)
                    if navigationForwardStack.count > Self.maxNavigationHistoryDepth {
                        navigationForwardStack.removeFirst(navigationForwardStack.count - Self.maxNavigationHistoryDepth)
                    }
                }
                selectedNoteID = summary.id
                preferredCompactColumn = .detail
                return
            }
        }
    }

    func goForward() {
        guard !isDictating else { return }
        flushPendingSave()
        let currentID = activeDocument?.id
        while let nextID = navigationForwardStack.popLast() {
            guard nextID != currentID,
                  let summary = notes.first(where: { $0.id == nextID }) else { continue }
            showRawMarkdown = false
            wikilinkAutocomplete = nil
            editorBridge?.dismissKeyboard()
            if loadDocument(from: summary, bumpEditorToken: true) {
                if let currentID, navigationBackStack.last != currentID {
                    navigationBackStack.append(currentID)
                    if navigationBackStack.count > Self.maxNavigationHistoryDepth {
                        navigationBackStack.removeFirst(navigationBackStack.count - Self.maxNavigationHistoryDepth)
                    }
                }
                selectedNoteID = summary.id
                preferredCompactColumn = .detail
                return
            }
        }
    }

    private func clearNavigationHistory() {
        if !navigationBackStack.isEmpty {
            navigationBackStack.removeAll()
        }
        if !navigationForwardStack.isEmpty {
            navigationForwardStack.removeAll()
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
                if cleaned.last != id { cleaned.append(id) }
            }
            if let currentID {
                while cleaned.last == currentID { cleaned.removeLast() }
            }
            return cleaned
        }

        let cleanedBack = clean(navigationBackStack)
        if cleanedBack != navigationBackStack { navigationBackStack = cleanedBack }
        let cleanedForward = clean(navigationForwardStack)
        if cleanedForward != navigationForwardStack { navigationForwardStack = cleanedForward }
    }

    private func refreshActiveBacklinks() {
        guard let doc = activeDocument else {
            if !activeBacklinks.isEmpty { activeBacklinks = [] }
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

    func updateWikilinkAutocomplete(triggerRange: NSRange, query: String) {
        let next = QuillIOSWikilinkAutocompleteState(triggerRange: triggerRange, query: query)
        if wikilinkAutocomplete != next {
            wikilinkAutocomplete = next
        }
    }

    func dismissWikilinkAutocomplete() {
        if wikilinkAutocomplete != nil {
            wikilinkAutocomplete = nil
        }
    }

    func commitWikilinkAutocomplete(targetTitle: String) {
        guard let state = wikilinkAutocomplete else { return }
        let range = state.triggerRange
        wikilinkAutocomplete = nil
        editorBridge?.insertWikilinkCompletion(target: targetTitle, replacing: range)
    }

    // MARK: - Body Edits, Formatting & Note Operations

    func updateBody(_ newBody: String, clearUndoTidyBanner: Bool = true) {
        guard var doc = activeDocument, doc.body != newBody else { return }
        doc.body = newBody
        doc.updatedAt = Date()
        activeDocument = doc
        fullTextByID[doc.id] = newBody
        if clearUndoTidyBanner && undoTidyBanner?.noteID == doc.id {
            undoTidyBanner = nil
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

    func applyFormatting(_ action: QuillIOSFormattingAction) {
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
            gitSync.noteLocalChange()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func togglePinActive() {
        guard let doc = activeDocument, let url = doc.fileURL else { return }
        togglePin(for: doc.makeSummary(fileURL: url))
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
            preferredCompactColumn = .detail
            isDirty = false
            lastSavedAt = copy.updatedAt
            undoTidyBanner = nil
            wikilinkAutocomplete = nil
            editorReloadToken = UUID()
            refreshActiveBacklinks()
            gitSync.noteLocalChange()
            showStatusNotice("Duplicated note")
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
            notes.removeAll { $0.id == summary.id }
            fullTextByID.removeValue(forKey: summary.id)

            if activeDocument?.id == summary.id {
                undoTidyBanner = nil
                wikilinkAutocomplete = nil
                selectedNoteID = nil
                activeDocument = nil
                lastSavedAt = nil
                preferredCompactColumn = .sidebar
                editorReloadToken = UUID()
            }
            reconcileSelectedTagIfNeeded()
            pruneNavigationHistory()
            refreshActiveBacklinks()
            gitSync.pruneDeletedConflicts(persist: true)
            gitSync.noteLocalChange()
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

        UIPasteboard.general.string = markdown
        showStatusNotice("Copied Markdown")
        return true
    }

    func setNotesDirectory(_ url: URL?) {
        flushPendingSave()
        store.setDirectory(url)
        selectedNoteID = nil
        activeDocument = nil
        preferredCompactColumn = .sidebar
        selectedTag = nil
        navigationBackStack = []
        navigationForwardStack = []
        activeBacklinks = []
        wikilinkAutocomplete = nil
        lastSavedMarkdownByURL.removeAll()
        restartWatcher()
        reloadNotes(selectFirstIfNeeded: false)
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
            gitSync.noteLocalChange()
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
            errorMessage = QuillTheme.iosAvailabilityReason(for: tidierAvailability)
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
            defer {
                self.isTidyingMarkdown = false
                self.gitSync.notifyActivityStateChanged()
            }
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
                    self.showStatusNotice("Skipped tidy — note changed")
                    return
                }

                let actionName = isSelection ? "Tidy Selection" : "Tidy into Markdown"
                if !self.showRawMarkdown, let bridge = self.editorBridge {
                    bridge.applyUndoableReplacement(tidied, in: targetRange, actionName: actionName)
                } else if !isSelection {
                    self.updateBody(tidied, clearUndoTidyBanner: false)
                    self.editorReloadToken = UUID()
                } else {
                    self.showStatusNotice("Skipped tidy — note changed")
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
            defer {
                self.isTidyingMarkdown = false
                self.gitSync.notifyActivityStateChanged()
            }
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
                if !self.showRawMarkdown, let bridge = self.editorBridge {
                    bridge.applyUndoableReplacement(tidied, in: isWholeNote ? nil : range, actionName: "Auto-Tidy Voice Note")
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
                DiagnosticLog.log(.app, "ios quill auto-tidy skipped: \(DiagnosticLog.describe(error))")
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
        if !showRawMarkdown, let bridge = editorBridge {
            bridge.applyUndoableReplacement(snapshot.previousBody, in: nil, actionName: "Undo Markdown Tidy")
        } else {
            updateBody(snapshot.previousBody, clearUndoTidyBanner: false)
            editorReloadToken = UUID()
        }
        flushPendingSave()
    }

    func dismissUndoTidyBanner() {
        undoTidyBanner = nil
    }

    // MARK: - Voice Models Management

    func selectSpeechModel(_ model: SpeechModel) {
        guard model.isSupportedOnCurrentPlatform else { return }
        let changed = selectedSpeechModel != model
        selectedSpeechModel = model
        UserDefaults.standard.set(model.rawValue, forKey: Self.speechModelDefaultsKey)
        if changed {
            isSpeechModelWarm = false
        }
        if model.isInstalled {
            startModelWarmUpIfNeeded(forceRestart: changed)
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.cancelAndAwaitModelWarmUp()
                await self.pipeline.setSpeechModel(model)
            }
        }
    }

    func setCleanupSelection(_ model: CleanupModel?) {
        if let model {
            guard model.isSupportedOnCurrentPlatform else { return }
            let changed = !cleanupEnabled || selectedCleanupModel != model
            cleanupEnabled = true
            selectedCleanupModel = model
            UserDefaults.standard.set(true, forKey: Self.cleanupEnabledDefaultsKey)
            UserDefaults.standard.set(model.rawValue, forKey: Self.cleanupModelDefaultsKey)
            if changed {
                isSpeechModelWarm = false
            }
            if selectedSpeechModel.isInstalled {
                startModelWarmUpIfNeeded(forceRestart: changed)
            } else {
                Task { [weak self] in
                    guard let self else { return }
                    await self.cancelAndAwaitModelWarmUp()
                    await self.pipeline.setCleanupModel(model)
                    await self.pipeline.setCleanupEnabled(model.isInstalled)
                }
            }
        } else {
            cleanupEnabled = false
            UserDefaults.standard.set(false, forKey: Self.cleanupEnabledDefaultsKey)
            Task { [weak self] in
                guard let self else { return }
                await self.cancelAndAwaitModelWarmUp()
                await self.pipeline.setCleanupEnabled(false)
                if self.selectedSpeechModel.isInstalled {
                    self.startModelWarmUpIfNeeded()
                }
            }
        }
    }

    func downloadSpeechModel(_ model: SpeechModel) {
        guard model.isSupportedOnCurrentPlatform else { return }
        guard downloadingSpeechModel == nil && downloadingCleanupModel == nil else { return }
        guard !isDictating else {
            errorMessage = "Finish dictating before downloading models."
            return
        }

        errorMessage = nil
        downloadingSpeechModel = model
        modelDownloadProgress = 0
        modelDownloadStatus = "Preparing \(model.shortName)…"

        let previousSpeech = selectedSpeechModel
        let previousCleanupEnabled = cleanupEnabled

        modelDownloadTask?.cancel()
        modelDownloadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.downloadingSpeechModel = nil
                self.modelDownloadProgress = nil
                self.modelDownloadStatus = nil
                self.modelRevision += 1
            }
            do {
                await self.cancelAndAwaitModelWarmUp()
                self.isSpeechModelWarm = false
                await self.pipeline.setCleanupEnabled(false)
                await self.pipeline.setSpeechModel(model)
                try await self.pipeline.prepare()
                guard !Task.isCancelled else { return }
                self.selectedSpeechModel = model
                UserDefaults.standard.set(model.rawValue, forKey: Self.speechModelDefaultsKey)
                let shouldRunCleanup = previousCleanupEnabled && self.selectedCleanupModel.isInstalled
                await self.pipeline.setCleanupEnabled(shouldRunCleanup)
                self.isSpeechModelWarm = !shouldRunCleanup
                if shouldRunCleanup {
                    self.startModelWarmUpIfNeeded(forceRestart: true)
                }
                self.showStatusNotice("Downloaded \(model.shortName)")
            } catch is CancellationError {
                await self.pipeline.setSpeechModel(previousSpeech)
                await self.pipeline.setCleanupEnabled(previousCleanupEnabled && self.selectedCleanupModel.isInstalled)
                self.startModelWarmUpIfNeeded()
            } catch {
                await self.pipeline.setSpeechModel(previousSpeech)
                await self.pipeline.setCleanupEnabled(previousCleanupEnabled && self.selectedCleanupModel.isInstalled)
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func downloadCleanupModel(_ model: CleanupModel) {
        guard model.isSupportedOnCurrentPlatform, model.isTagger else { return }
        guard downloadingSpeechModel == nil && downloadingCleanupModel == nil else { return }

        errorMessage = nil
        downloadingCleanupModel = model
        modelDownloadProgress = 0
        modelDownloadStatus = "Downloading \(model.shortName)…"

        modelDownloadTask?.cancel()
        modelDownloadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.downloadingCleanupModel = nil
                self.modelDownloadProgress = nil
                self.modelDownloadStatus = nil
                self.modelRevision += 1
            }
            do {
                let downloader = ModelDownloader(expectedBytes: model.approximateBytes)
                try await downloader.downloadZipBundle(
                    from: model.downloadURL,
                    to: model.url,
                    expectedSHA256: model.sha256,
                    progress: { [weak self] fraction in
                        Task { @MainActor in
                            self?.modelDownloadProgress = fraction
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.setCleanupSelection(model)
                self.showStatusNotice("Downloaded \(model.shortName)")
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelModelDownload() {
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        downloadingSpeechModel = nil
        downloadingCleanupModel = nil
        modelDownloadProgress = nil
        modelDownloadStatus = nil
    }

    func deleteSpeechModel(_ model: SpeechModel) {
        guard !isDictating else {
            errorMessage = "Stop dictating before deleting models."
            return
        }
        Task {
            await cancelAndAwaitModelWarmUp()
            if selectedSpeechModel == model {
                isSpeechModelWarm = false
                await pipeline.unloadSpeech()
            }
            do {
                try ModelStorage.remove(model)
                modelRevision += 1
                if selectedSpeechModel == model,
                   let installed = supportedSpeechModels.first(where: \.isInstalled) {
                    selectSpeechModel(installed)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteCleanupModel(_ model: CleanupModel) {
        guard !isDictating else {
            errorMessage = "Stop dictating before deleting models."
            return
        }
        Task {
            await cancelAndAwaitModelWarmUp()
            if selectedCleanupModel == model {
                isSpeechModelWarm = false
                await pipeline.unloadCleanup()
            }
            do {
                try ModelStorage.remove(model)
                modelRevision += 1
                if selectedCleanupModel == model && cleanupEnabled {
                    setCleanupSelection(nil)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - In-App Live Voice Dictation

    func toggleDictation() {
        switch dictationPhase {
        case .idle:
            startDictation()
        case .recording:
            stopDictation()
        case .preparing, .transcribing:
            break
        }
    }

    func startDictation() {
        guard !isDictating else { return }
        guard downloadingSpeechModel == nil else {
            errorMessage = "Wait for the speech model download to finish before dictating."
            return
        }

        if !selectedSpeechModel.isInstalled {
            if let fallback = supportedSpeechModels.first(where: \.isInstalled) {
                selectSpeechModel(fallback)
            } else {
                showDownloadModelPrompt = true
                return
            }
        }

        if activeDocument == nil {
            guard createNewNote(startDictating: false) != nil else { return }
        }
        guard let targetNoteID = activeDocument?.id else { return }

        errorMessage = nil
        showRawMarkdown = false
        wikilinkAutocomplete = nil
        editorBridge?.beginLiveDictationSession()
        editorBridge?.dismissKeyboard()
        activeDictationNoteID = targetNoteID
        dictationPhase = .preparing

        dictationTask?.cancel()
        dictationTask = Task { [weak self] in
            guard let self else { return }
            do {
                // If background warm-up is already loading the models, join it instead of
                // racing on `pipeline.prepare()` (which throws `.busy`).
                if let inFlightWarmUp = self.warmUpTask {
                    do {
                        try await inFlightWarmUp.value
                    } catch is CancellationError {
                        try Task.checkCancellation()
                    }
                }
                guard !Task.isCancelled,
                      self.dictationPhase == .preparing,
                      self.activeDictationNoteID == targetNoteID else { return }

                await self.pipeline.setSpeechModel(self.selectedSpeechModel)
                let shouldRunCleanup = self.cleanupEnabled && self.selectedCleanupModel.isInstalled
                await self.pipeline.setCleanupModel(self.selectedCleanupModel)
                await self.pipeline.setCleanupEnabled(shouldRunCleanup)

                if await !self.pipeline.isPrepared {
                    try await self.pipeline.prepare()
                }
                self.isSpeechModelWarm = true
                guard !Task.isCancelled,
                      self.dictationPhase == .preparing,
                      self.activeDictationNoteID == targetNoteID else { return }

                try await self.pipeline.start(liveStreaming: true)
                guard !Task.isCancelled,
                      self.dictationPhase == .preparing,
                      self.activeDictationNoteID == targetNoteID else {
                    await self.pipeline.cancel()
                    return
                }
                self.dictationPhase = .recording
            } catch is CancellationError {
                if self.dictationPhase == .preparing && self.activeDictationNoteID == targetNoteID {
                    self.handleDictationCancelled()
                }
            } catch {
                if self.dictationPhase == .preparing && self.activeDictationNoteID == targetNoteID {
                    self.handleDictationError(error.localizedDescription)
                }
            }
        }
    }

    func stopDictation() {
        guard dictationPhase == .recording else { return }
        guard let targetNoteID = activeDictationNoteID else { return }
        dictationPhase = .transcribing
        audioLevel = 0

        dictationTask?.cancel()
        dictationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.pipeline.stop()
                guard !Task.isCancelled else { return }
                let trimmed = result.final.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.handleDictationCancelled()
                } else {
                    self.handleDictationCompleted(trimmed, noteID: targetNoteID)
                }
            } catch is CancellationError {
                if self.dictationPhase == .transcribing && self.activeDictationNoteID == targetNoteID {
                    self.handleDictationCancelled()
                }
            } catch {
                if self.dictationPhase == .transcribing && self.activeDictationNoteID == targetNoteID {
                    self.handleDictationError(error.localizedDescription)
                }
            }
        }
    }

    func cancelDictation() {
        pendingNoteSwitchAfterDictation = nil
        guard isDictating else { return }
        dictationTask?.cancel()
        dictationTask = nil
        handleDictationCancelled()
        Task {
            await pipeline.cancel()
        }
    }

    private func handleLiveTranscriptUpdate(_ update: LiveTranscriptUpdate) {
        guard dictationPhase == .recording,
              let noteID = activeDictationNoteID,
              activeDocument?.id == noteID else { return }
        editorBridge?.applyLiveDictationUpdate(update)
    }

    private func handleDictationCompleted(_ finalText: String, noteID: UUID) {
        dictationPhase = .idle
        audioLevel = 0
        activeDictationNoteID = nil
        gitSync.notifyActivityStateChanged()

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
        audioLevel = 0
        activeDictationNoteID = nil
        editorBridge?.cancelLiveDictation()
        gitSync.notifyActivityStateChanged()

        if let nextNoteID = pendingNoteSwitchAfterDictation {
            pendingNoteSwitchAfterDictation = nil
            selectNote(nextNoteID)
        }
    }

    private func handleDictationError(_ message: String) {
        dictationPhase = .idle
        audioLevel = 0
        activeDictationNoteID = nil
        pendingNoteSwitchAfterDictation = nil
        editorBridge?.cancelLiveDictation()
        gitSync.notifyActivityStateChanged()
        errorMessage = message
    }

    // MARK: - Transient Feedback

    func showStatusNotice(_ message: String) {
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
