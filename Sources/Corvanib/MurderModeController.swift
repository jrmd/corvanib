import AppKit
import Combine
import CorvanibCore
import Foundation

/// Chronological bucket for the Murder Mode sidebar meeting list.
enum MeetingTimeGroup: Int, CaseIterable, Identifiable {
    case today, yesterday, thisWeek, earlier
    var id: Int { rawValue }

    var localizedTitle: String {
        switch self {
        case .today: String(localized: "Today", comment: "Sidebar section header for meetings recorded today.")
        case .yesterday: String(localized: "Yesterday", comment: "Sidebar section header for meetings recorded yesterday.")
        case .thisWeek: String(localized: "This Week", comment: "Sidebar section header for meetings recorded earlier this week.")
        case .earlier: String(localized: "Earlier", comment: "Sidebar section header for meetings older than this week.")
        }
    }
}

struct MeetingSection: Identifiable {
    let group: MeetingTimeGroup
    let meetings: [MeetingSummary]
    var id: MeetingTimeGroup { group }
}

@MainActor
final class MurderModeController: ObservableObject {
    static let diarizationModelKey = "murderModeDiarizationModel"
    static let systemAudioGrantedKey = "murderModeSystemAudioGranted"

    #if DEBUG
    enum DebugMode: Equatable {
        case setup
        case empty
        case live
        case reader
    }
    #endif

    // MARK: - Published State

    @Published private(set) var meetings: [MeetingSummary] = []
    @Published var selectedMeetingID: UUID?
    @Published private(set) var activeDocument: MeetingDocument?
    @Published private(set) var rawMarkdown: String = ""
    @Published private(set) var recordingState: MeetingState = .idle
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    /// Non-`@Published` so 30–60 Hz audio meter ticks are polled directly by `DualChannelDitherWave`'s
    /// `TimelineView` without invalidating the entire Conspiracy SwiftUI tree.
    private(set) var micLevel: Float = 0
    private(set) var remoteLevel: Float = 0
    @Published private(set) var liveSnapshot: MeetingLiveSnapshot?
    @Published private(set) var systemAudioSilentWarning: Bool = false
    @Published private(set) var isMicMuted: Bool = false
    @Published var diarizationModel: DiarizationModel {
        didSet {
            UserDefaults.standard.set(diarizationModel.rawValue, forKey: Self.diarizationModelKey)
        }
    }
    @Published private(set) var isPreparingDiarizer: Bool = false
    @Published private(set) var preparingDiarizerModel: DiarizationModel?
    @Published private(set) var diarizerDownloadProgress: Double?
    @Published private(set) var diarizerErrorMessage: String?
    @Published private(set) var systemAudioGranted: Bool
    @Published private(set) var systemAudioDenied: Bool = false
    @Published var searchQuery: String = ""
    @Published var transcriptSearchQuery: String = ""
    @Published var speakerFilter: MeetingSpeakerID?
    @Published var showRawMarkdown: Bool = false
    @Published var errorMessage: String?
    @Published var showSetupView: Bool = false
    @Published private(set) var meetingsFolderURL: URL
    @Published private(set) var isUsingCustomFolder: Bool
    @Published private(set) var diarizerStorageRevision: Int = 0
    @Published private(set) var flockTransitionToken: Int = 0
    @Published private(set) var holdingPreLiveView: Bool = false

    // MARK: - Dependencies

    let store: MeetingStore
    let pipeline: MeetingPipeline
    private weak var appController: AppController?
    var onMeetingsChanged: (() -> Void)?
    var onActiveMeetingSnapshotChanged: ((ActiveMeetingSnapshot?) -> Void)?
    var onAudioLevelsChanged: ((Float, Float) -> Void)?
    private var lastActiveMeetingSnapshotPushAt: Date?

    private var stateTask: Task<Void, Never>?
    private var levelsTask: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?
    private var alertsTask: Task<Void, Never>?
    private var watcherTask: Task<Void, Never>?
    private var elapsedTimerTask: Task<Void, Never>?
    private var diarizerTask: Task<Void, Never>?
    private var flockSwapTask: Task<Void, Never>?
    private var diarizerGeneration = 0
    private var fullTextCache: [UUID: String] = [:]
    private var hasStartedInitialLoad = false

    #if DEBUG
    private(set) var debugMode: DebugMode?
    private var debugDocuments: [UUID: MeetingDocument] = [:]
    private var debugRawMarkdownByID: [UUID: String] = [:]
    private var debugForcedDiarizerInstalled: Bool?
    #endif

    // MARK: - Init

    init(
        dictationPipeline: DictationPipeline,
        dictionary: DictionaryStore,
        store: MeetingStore = MeetingStore()
    ) {
        self.store = store
        self.pipeline = MeetingPipeline(
            dictationPipeline: dictationPipeline,
            store: store,
            dictionary: dictionary
        )
        self.diarizationModel = DiarizationModel(
            rawValue: UserDefaults.standard.string(forKey: Self.diarizationModelKey) ?? ""
        ) ?? .default
        self.systemAudioGranted = UserDefaults.standard.bool(forKey: Self.systemAudioGrantedKey)
        self.meetingsFolderURL = store.directory
        self.isUsingCustomFolder = store.isUsingCustomDirectory

        subscribeToPipeline()
    }

    /// Lazily loads meeting transcripts and starts folder watching on first open/use
    /// instead of reading every meeting file from disk at app launch.
    func ensureLoaded() {
        guard !hasStartedInitialLoad else { return }
        hasStartedInitialLoad = true
        startWatchingFolder()
        Task { await refreshMeetings() }
    }

    func attach(appController: AppController) {
        self.appController = appController
        MurderModeWindowPresenter.shared.configure(controller: appController)
    }

    deinit {
        stateTask?.cancel()
        levelsTask?.cancel()
        snapshotTask?.cancel()
        alertsTask?.cancel()
        watcherTask?.cancel()
        elapsedTimerTask?.cancel()
        diarizerTask?.cancel()
        flockSwapTask?.cancel()
    }

    // MARK: - Derived State

    /// True while a Murder Mode session is preparing, recording, paused, or finalizing.
    var isRecording: Bool {
        switch recordingState {
        case .preparing, .recording, .paused, .finalizing: true
        case .idle, .error: false
        }
    }

    /// True specifically while actively capturing audio (not paused).
    var isActivelyRecording: Bool {
        recordingState == .recording
    }

    /// True when the Live Studio view should occupy the main workspace.
    var isViewingLiveSession: Bool {
        isRecording && selectedMeetingID == nil && !showSetupView && !holdingPreLiveView
    }

    var currentActiveMeetingSnapshot: ActiveMeetingSnapshot? {
        guard recordingState == .recording || recordingState == .paused,
              let snapshot = liveSnapshot else {
            return nil
        }
        return makeActiveMeetingSnapshot(from: snapshot)
    }

    var isDiarizerInstalled: Bool {
        _ = diarizerStorageRevision
        #if DEBUG
        if let forced = debugForcedDiarizerInstalled { return forced }
        #endif
        return diarizationModel.isInstalled
    }

    var needsSetup: Bool {
        !systemAudioGranted || !isDiarizerInstalled
    }

    var formattedElapsed: String {
        MeetingDocument.formatTimestamp(elapsedSeconds)
    }

    var abbreviatedFolderPath: String {
        (meetingsFolderURL.path as NSString).abbreviatingWithTildeInPath
    }

    var activeMicrophoneName: String {
        guard let app = appController else {
            return String(localized: "Default microphone", comment: "Name shown for the microphone when macOS does not report a device name.")
        }
        if let uid = app.preferredInputDeviceUID,
           let matched = app.inputDevices.first(where: { $0.uid == uid }) {
            return matched.name
        }
        if let systemDefault = app.inputDevices.first {
            return systemDefault.name
        }
        return app.inputDeviceName
    }

    var activeSpeechModelName: String {
        appController?.speechModel.shortName ?? SpeechModel.parakeetV3.shortName
    }

    var isSpeechModelReady: Bool {
        appController?.speechModel.isInstalled ?? false
    }

    var isMicrophoneGranted: Bool {
        #if DEBUG
        if debugMode != nil { return true }
        #endif
        return appController?.microphoneGranted ?? false
    }

    var filteredMeetings: [MeetingSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return meetings }
        return meetings.filter { summary in
            if summary.title.lowercased().contains(query) { return true }
            if summary.participantNames.contains(where: { $0.lowercased().contains(query) }) { return true }
            if summary.previewText.lowercased().contains(query) { return true }
            if let body = fullTextCache[summary.id], body.contains(query) { return true }
            return false
        }
    }

    var groupedMeetings: [MeetingSection] {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday

        var buckets: [MeetingTimeGroup: [MeetingSummary]] = [:]
        for meeting in filteredMeetings {
            let bucket: MeetingTimeGroup
            if meeting.date >= startOfToday {
                bucket = .today
            } else if meeting.date >= startOfYesterday {
                bucket = .yesterday
            } else if meeting.date >= startOfWeek {
                bucket = .thisWeek
            } else {
                bucket = .earlier
            }
            buckets[bucket, default: []].append(meeting)
        }
        return MeetingTimeGroup.allCases.compactMap { group in
            guard let items = buckets[group], !items.isEmpty else { return nil }
            return MeetingSection(group: group, meetings: items)
        }
    }

    /// True if any meeting has a live capture or is currently shown in the sidebar.
    var dictionaryStore: DictionaryStore? {
        appController?.dictionary
    }

    // MARK: - Meetings Index & Selection

    func reloadFromDisk() async {
        await refreshMeetings()
    }

    func refreshMeetings() async {
        #if DEBUG
        if debugMode != nil { return }
        #endif
        hasStartedInitialLoad = true
        let store = self.store
        let loaded = await Task.detached(priority: .utility) { () -> ([MeetingSummary], [UUID: String]) in
            (try? store.listMeetingsWithFullText()) ?? ([], [:])
        }.value

        meetings = loaded.0
        fullTextCache = loaded.1

        if let selectedID = selectedMeetingID {
            if let match = meetings.first(where: { $0.id == selectedID }) {
                reloadDocument(at: match.fileURL)
            } else {
                selectedMeetingID = nil
                activeDocument = nil
                rawMarkdown = ""
            }
        }
    }

    func selectMeeting(_ id: UUID?) {
        cancelFlockHold()
        selectedMeetingID = id
        speakerFilter = nil
        transcriptSearchQuery = ""
        showRawMarkdown = false
        errorMessage = nil

        guard let id else {
            activeDocument = nil
            rawMarkdown = ""
            return
        }
        showSetupView = false

        #if DEBUG
        if debugMode != nil, let doc = debugDocuments[id] {
            activeDocument = doc
            rawMarkdown = debugRawMarkdownByID[id] ?? MeetingMarkdownCodec.encode(doc)
            return
        }
        #endif

        guard let summary = meetings.first(where: { $0.id == id }) else {
            activeDocument = nil
            rawMarkdown = ""
            return
        }
        reloadDocument(at: summary.fileURL)
    }

    func returnToLiveMeeting() {
        cancelFlockHold()
        selectedMeetingID = nil
        showSetupView = false
    }

    private func cancelFlockHold() {
        flockSwapTask?.cancel()
        flockSwapTask = nil
        holdingPreLiveView = false
    }

    private func reloadDocument(at url: URL) {
        do {
            let raw = try store.loadRawMarkdown(at: url)
            rawMarkdown = raw
            activeDocument = MeetingMarkdownCodec.decode(raw, fileURL: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Recording Actions

    func startMeeting() {
        ensureLoaded()
        errorMessage = nil
        guard !isRecording && !holdingPreLiveView else {
            returnToLiveMeeting()
            return
        }
        if needsSetup {
            showSetupView = true
            return
        }

        let animateFlock = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let switchToLiveWorkspace: () -> Void = { [weak self] in
            guard let self else { return }
            self.holdingPreLiveView = false
            self.showSetupView = false
            self.selectedMeetingID = nil
            self.activeDocument = nil
            self.rawMarkdown = ""
            self.speakerFilter = nil
            self.transcriptSearchQuery = ""
        }

        #if DEBUG
        if debugMode != nil {
            if animateFlock {
                holdingPreLiveView = true
                flockTransitionToken += 1
                flockSwapTask?.cancel()
                flockSwapTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(CorvidFlockTransitionOverlay.screenSwapDelay))
                    guard !Task.isCancelled, let self else { return }
                    self.holdingPreLiveView = false
                    self.applyDebugMode(.live)
                }
            } else {
                applyDebugMode(.live)
            }
            return
        }
        #endif

        if animateFlock {
            holdingPreLiveView = true
            flockTransitionToken += 1
            flockSwapTask?.cancel()
            flockSwapTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(CorvidFlockTransitionOverlay.screenSwapDelay))
                guard !Task.isCancelled else { return }
                switchToLiveWorkspace()
            }
        } else {
            switchToLiveWorkspace()
        }

        let preferredMic = appController?.preferredInputDeviceUID
        let voiceIsolation = appController?.voiceIsolationEnabled ?? false
        let fuzzyDict = appController?.fuzzyDictionaryMatching ?? true
        let model = diarizationModel

        Task {
            do {
                _ = try await pipeline.start(
                    title: nil,
                    diarizationModel: model,
                    preferredMicUID: preferredMic,
                    voiceIsolation: voiceIsolation,
                    fuzzyDictionaryMatching: fuzzyDict
                )
                markSystemAudioGranted()
            } catch is CancellationError {
                cancelFlockHold()
            } catch {
                cancelFlockHold()
                errorMessage = error.localizedDescription
                if isSystemAudioError(error) {
                    systemAudioGranted = false
                    systemAudioDenied = true
                    UserDefaults.standard.set(false, forKey: Self.systemAudioGrantedKey)
                }
            }
        }
    }

    func pauseOrResume() {
        #if DEBUG
        if debugMode != nil {
            if recordingState == .recording {
                recordingState = .paused
                stopElapsedTimer()
            } else if recordingState == .paused {
                recordingState = .recording
                startElapsedTimer()
            }
            return
        }
        #endif
        Task {
            if recordingState == .recording {
                await pipeline.pause()
            } else if recordingState == .paused {
                await pipeline.resume()
            }
        }
    }

    func stopAndSave() {
        cancelFlockHold()
        #if DEBUG
        if debugMode != nil {
            applyDebugMode(.reader)
            return
        }
        #endif
        guard recordingState == .recording || recordingState == .paused else { return }
        Task {
            do {
                let saved = try await pipeline.stopAndSave()
                await refreshMeetings()
                selectedMeetingID = saved.id
                activeDocument = saved
                if let url = saved.fileURL, let raw = try? store.loadRawMarkdown(at: url) {
                    rawMarkdown = raw
                } else {
                    rawMarkdown = MeetingMarkdownCodec.encode(saved)
                }
                appController?.gitSync.noteLocalChange(section: .meetings)
                onMeetingsChanged?()
            } catch is CancellationError {
                // Discarded while stopping.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Async variant used when quitting while a recording is active.
    func stopAndSaveForTermination() async {
        guard recordingState == .recording || recordingState == .paused else { return }
        _ = try? await pipeline.stopAndSave()
    }

    func cancelAndDiscard() {
        cancelFlockHold()
        #if DEBUG
        if debugMode != nil {
            applyDebugMode(.empty)
            return
        }
        #endif
        Task {
            await pipeline.cancelAndDiscard()
            await refreshMeetings()
        }
    }

    func toggleMicMute() {
        let next = !isMicMuted
        isMicMuted = next
        #if DEBUG
        if debugMode != nil { return }
        #endif
        Task { await pipeline.setMicMuted(next) }
    }

    // MARK: - Title & Speaker Editing

    func updateActiveTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isViewingLiveSession {
            #if DEBUG
            if debugMode != nil, let snap = liveSnapshot {
                liveSnapshot = MeetingLiveSnapshot(
                    documentID: snap.documentID,
                    title: trimmed,
                    startedAt: snap.startedAt,
                    elapsedSeconds: snap.elapsedSeconds,
                    participants: snap.participants,
                    turns: snap.turns,
                    draftFileURL: snap.draftFileURL
                )
                return
            }
            #endif
            Task { await pipeline.updateTitle(trimmed) }
            return
        }

        guard let doc = activeDocument else { return }
        #if DEBUG
        if debugMode != nil {
            var updated = doc
            updated.title = trimmed
            activeDocument = updated
            debugDocuments[doc.id] = updated
            let encoded = MeetingMarkdownCodec.encode(updated)
            rawMarkdown = encoded
            debugRawMarkdownByID[doc.id] = encoded
            if let idx = meetings.firstIndex(where: { $0.id == doc.id }) {
                let old = meetings[idx]
                meetings[idx] = MeetingSummary(
                    id: old.id, fileURL: old.fileURL, title: trimmed, date: old.date,
                    durationSeconds: old.durationSeconds, participantCount: old.participantCount,
                    participantNames: old.participantNames, previewText: old.previewText,
                    modifiedAt: Date()
                )
            }
            return
        }
        #endif

        guard let url = doc.fileURL else { return }
        do {
            let updated = try store.renameTitle(at: url, to: trimmed)
            activeDocument = updated
            if let newURL = updated.fileURL, let raw = try? store.loadRawMarkdown(at: newURL) {
                rawMarkdown = raw
            }
            appController?.gitSync.noteLocalChange(section: .meetings)
            onMeetingsChanged?()
            Task { await refreshMeetings() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameTitle(of summary: MeetingSummary, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        #if DEBUG
        if debugMode != nil {
            if let idx = meetings.firstIndex(where: { $0.id == summary.id }) {
                let old = meetings[idx]
                meetings[idx] = MeetingSummary(
                    id: old.id, fileURL: old.fileURL, title: trimmed, date: old.date,
                    durationSeconds: old.durationSeconds, participantCount: old.participantCount,
                    participantNames: old.participantNames, previewText: old.previewText,
                    modifiedAt: Date()
                )
            }
            if var doc = debugDocuments[summary.id] {
                doc.title = trimmed
                debugDocuments[summary.id] = doc
                let encoded = MeetingMarkdownCodec.encode(doc)
                debugRawMarkdownByID[summary.id] = encoded
                if selectedMeetingID == summary.id {
                    activeDocument = doc
                    rawMarkdown = encoded
                }
            }
            return
        }
        #endif

        do {
            let updated = try store.renameTitle(at: summary.fileURL, to: trimmed)
            if selectedMeetingID == summary.id {
                activeDocument = updated
                if let newURL = updated.fileURL, let raw = try? store.loadRawMarkdown(at: newURL) {
                    rawMarkdown = raw
                }
            }
            appController?.gitSync.noteLocalChange(section: .meetings)
            onMeetingsChanged?()
            Task { await refreshMeetings() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameSpeaker(_ speaker: MeetingSpeakerID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? speaker.defaultDisplayName : trimmed

        if isViewingLiveSession {
            #if DEBUG
            if debugMode != nil, let snap = liveSnapshot {
                var participants = snap.participants
                if let idx = participants.firstIndex(where: { $0.id == speaker }) {
                    participants[idx].name = resolved
                } else {
                    participants.append(MeetingParticipant(id: speaker, name: resolved))
                }
                liveSnapshot = MeetingLiveSnapshot(
                    documentID: snap.documentID,
                    title: snap.title,
                    startedAt: snap.startedAt,
                    elapsedSeconds: snap.elapsedSeconds,
                    participants: participants,
                    turns: snap.turns,
                    draftFileURL: snap.draftFileURL
                )
                return
            }
            #endif
            Task { await pipeline.renameSpeaker(speaker, to: trimmed) }
            return
        }

        guard let doc = activeDocument else { return }
        #if DEBUG
        if debugMode != nil {
            var updated = doc
            if let idx = updated.participants.firstIndex(where: { $0.id == speaker }) {
                updated.participants[idx].name = resolved
            } else {
                updated.participants.append(MeetingParticipant(id: speaker, name: resolved))
            }
            activeDocument = updated
            debugDocuments[doc.id] = updated
            let encoded = MeetingMarkdownCodec.encode(updated)
            rawMarkdown = encoded
            debugRawMarkdownByID[doc.id] = encoded
            return
        }
        #endif

        guard let url = doc.fileURL else { return }
        do {
            let updated = try store.renameSpeaker(at: url, speakerID: speaker, to: resolved)
            activeDocument = updated
            if let raw = try? store.loadRawMarkdown(at: url) {
                rawMarkdown = raw
            }
            appController?.gitSync.noteLocalChange(section: .meetings)
            onMeetingsChanged?()
            Task { await refreshMeetings() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteMeeting(_ summary: MeetingSummary) {
        #if DEBUG
        if debugMode != nil {
            meetings.removeAll { $0.id == summary.id }
            debugDocuments.removeValue(forKey: summary.id)
            debugRawMarkdownByID.removeValue(forKey: summary.id)
            if selectedMeetingID == summary.id {
                selectMeeting(meetings.first?.id)
            }
            return
        }
        #endif

        do {
            try store.moveToTrash(at: summary.fileURL)
            if selectedMeetingID == summary.id {
                selectedMeetingID = nil
                activeDocument = nil
                rawMarkdown = ""
            }
            appController?.gitSync.pruneDeletedConflicts(persist: true)
            appController?.gitSync.noteLocalChange(section: .meetings)
            onMeetingsChanged?()
            Task { await refreshMeetings() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Folder Management

    func chooseMeetingsFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Meetings Folder", comment: "Open panel title when picking a custom folder for Murder Mode Markdown transcripts.")
        panel.prompt = String(localized: "Choose", comment: "Confirm button in the folder picker panel.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.directory
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        setMeetingsDirectory(chosen)
    }

    func resetMeetingsFolder() {
        setMeetingsDirectory(nil)
    }

    func setMeetingsDirectory(_ url: URL?) {
        store.setDirectory(url)
        meetingsFolderURL = store.directory
        isUsingCustomFolder = store.isUsingCustomDirectory
        selectedMeetingID = nil
        activeDocument = nil
        rawMarkdown = ""
        startWatchingFolder()
        Task { await refreshMeetings() }
    }

    func revealMeetingsFolder() {
        try? store.ensureDirectoryExists()
        NSWorkspace.shared.activateFileViewerSelecting([store.directory])
    }

    // MARK: - Diarization Model Management

    func downloadDiarizerModel(_ model: DiarizationModel) {
        guard !isPreparingDiarizer else { return }
        diarizerErrorMessage = nil
        isPreparingDiarizer = true
        preparingDiarizerModel = model
        diarizerDownloadProgress = 0
        diarizerGeneration &+= 1
        let generation = diarizerGeneration

        let pipeline = self.pipeline
        diarizerTask = Task { [weak self] in
            do {
                try await pipeline.prepareDiarizer(model: model) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.diarizerGeneration == generation else { return }
                        self.diarizerDownloadProgress = max(0, min(1, fraction))
                    }
                }
                guard let self, self.diarizerGeneration == generation else { return }
                self.diarizationModel = model
                self.diarizerDownloadProgress = 1.0
                self.diarizerStorageRevision += 1
                self.appController?.bumpStorageRevision()
            } catch is CancellationError {
                // Cancelled by user.
            } catch {
                guard let self, self.diarizerGeneration == generation else { return }
                self.diarizerErrorMessage = error.localizedDescription
            }
            guard let self, self.diarizerGeneration == generation else { return }
            self.isPreparingDiarizer = false
            self.preparingDiarizerModel = nil
            self.diarizerDownloadProgress = nil
            self.diarizerTask = nil
        }
    }

    func cancelDiarizerDownload() {
        guard isPreparingDiarizer else { return }
        diarizerGeneration &+= 1
        diarizerTask?.cancel()
        diarizerTask = nil
        isPreparingDiarizer = false
        preparingDiarizerModel = nil
        diarizerDownloadProgress = nil
        diarizerErrorMessage = nil
    }

    func selectDiarizationModel(_ model: DiarizationModel) {
        diarizationModel = model
        if !model.isInstalled {
            downloadDiarizerModel(model)
        } else {
            diarizerStorageRevision += 1
            appController?.bumpStorageRevision()
        }
    }

    func removeDiarizationModel(_ model: DiarizationModel) {
        guard !isPreparingDiarizer else { return }
        diarizerErrorMessage = nil
        Task {
            if await pipeline.activeDiarizationModel == model {
                await pipeline.unloadDiarizer()
            }
            do {
                try ModelStorage.remove(model)
            } catch {
                diarizerErrorMessage = error.localizedDescription
            }
            diarizerStorageRevision += 1
            appController?.bumpStorageRevision()
        }
    }

    // MARK: - System Audio Permission

    func requestSystemAudioAccess() {
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                SystemAudioTap.probeAccess()
            }.value
            switch result {
            case .available:
                markSystemAudioGranted()
            case .denied:
                systemAudioGranted = false
                systemAudioDenied = true
                UserDefaults.standard.set(false, forKey: Self.systemAudioGrantedKey)
                openSystemAudioSettings()
            case .failed:
                systemAudioGranted = false
                openSystemAudioSettings()
            }
        }
    }

    func openSystemAudioSettings() {
        let primary = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
        let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        if let primary, NSWorkspace.shared.open(primary) { return }
        if let fallback { NSWorkspace.shared.open(fallback) }
    }

    private func markSystemAudioGranted() {
        if !systemAudioGranted {
            systemAudioGranted = true
            UserDefaults.standard.set(true, forKey: Self.systemAudioGrantedKey)
        }
        systemAudioDenied = false
    }

    private func isSystemAudioError(_ error: Error) -> Bool {
        error is SystemAudioTapError
    }

    // MARK: - Agent Handoff & Clipboard Actions

    @discardableResult
    func copyMarkdown(for summary: MeetingSummary? = nil) -> Bool {
        let content: String?
        if let summary {
            #if DEBUG
            if debugMode != nil {
                content = debugRawMarkdownByID[summary.id]
            } else {
                content = try? store.loadRawMarkdown(at: summary.fileURL)
            }
            #else
            content = try? store.loadRawMarkdown(at: summary.fileURL)
            #endif
        } else if !rawMarkdown.isEmpty {
            content = rawMarkdown
        } else if let doc = activeDocument {
            content = MeetingMarkdownCodec.encode(doc)
        } else {
            content = nil
        }
        guard let content, !content.isEmpty else { return false }
        copyToPasteboard(content)
        return true
    }

    @discardableResult
    func copyFilePath(for summary: MeetingSummary? = nil) -> Bool {
        let url = summary?.fileURL ?? activeDocument?.fileURL
        guard let path = url?.path, !path.isEmpty else { return false }
        copyToPasteboard(path)
        return true
    }

    func revealInFinder(for summary: MeetingSummary? = nil) {
        guard let url = summary?.fileURL ?? activeDocument?.fileURL else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            revealMeetingsFolder()
        }
    }

    func openInDefaultEditor(for summary: MeetingSummary? = nil) {
        guard let url = summary?.fileURL ?? activeDocument?.fileURL else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    func copyTurnQuote(_ turn: MeetingTurn) {
        let speakerName: String
        if let doc = activeDocument, !isViewingLiveSession {
            speakerName = doc.displayName(for: turn.speaker)
        } else if let snap = liveSnapshot {
            speakerName = snap.participants.first(where: { $0.id == turn.speaker })?.name ?? turn.speaker.defaultDisplayName
        } else {
            speakerName = turn.speaker.defaultDisplayName
        }
        let stamp = MeetingDocument.formatTimestamp(turn.startSeconds)
        copyToPasteboard("**\(stamp) · \(speakerName)**\n\(turn.text)")
    }

    func openQuickDictionary(for turn: MeetingTurn) {
        openQuickDictionary(text: turn.text)
    }

    func openQuickDictionary(text: String) {
        guard let dict = appController?.dictionary else { return }
        QuickDictionaryPresenter.shared.show(dictionary: dict, raw: text, final: text)
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - Subscriptions & Timers

    private func subscribeToPipeline() {
        stateTask = Task { [weak self] in
            guard let self else { return }
            let stream = await pipeline.state
            for await state in stream {
                #if DEBUG
                if self.debugMode != nil { continue }
                #endif
                self.handlePipelineState(state)
            }
        }
        levelsTask = Task { [weak self] in
            guard let self else { return }
            let stream = await pipeline.levels
            for await levels in stream {
                #if DEBUG
                if self.debugMode != nil { continue }
                #endif
                self.micLevel = levels.mic
                self.remoteLevel = levels.remote
                self.onAudioLevelsChanged?(levels.mic, levels.remote)
                if levels.remote > 0.002 && !self.systemAudioGranted {
                    self.markSystemAudioGranted()
                }
            }
        }
        snapshotTask = Task { [weak self] in
            guard let self else { return }
            let stream = await pipeline.snapshot
            for await snapshot in stream {
                #if DEBUG
                if self.debugMode != nil { continue }
                #endif
                self.liveSnapshot = snapshot
                self.elapsedSeconds = max(self.elapsedSeconds, snapshot.elapsedSeconds)
                self.pushActiveMeetingSnapshot(force: false)
            }
        }
        alertsTask = Task { [weak self] in
            guard let self else { return }
            let stream = await pipeline.alerts
            for await alert in stream {
                #if DEBUG
                if self.debugMode != nil { continue }
                #endif
                switch alert {
                case .systemAudioSilent:
                    self.systemAudioSilentWarning = true
                case .cleared:
                    self.systemAudioSilentWarning = false
                }
            }
        }
    }

    private func handlePipelineState(_ state: MeetingState) {
        recordingState = state
        switch state {
        case .recording:
            errorMessage = nil
            startElapsedTimer()
            if liveSnapshot != nil {
                pushActiveMeetingSnapshot(force: true)
            }
        case .paused:
            stopElapsedTimer()
            if liveSnapshot != nil {
                pushActiveMeetingSnapshot(force: true)
            }
        case .preparing:
            errorMessage = nil
            elapsedSeconds = 0
            stopElapsedTimer()
        case .finalizing:
            stopElapsedTimer()
        case .idle:
            stopElapsedTimer()
            elapsedSeconds = 0
            micLevel = 0
            remoteLevel = 0
            liveSnapshot = nil
            systemAudioSilentWarning = false
            isMicMuted = false
            lastActiveMeetingSnapshotPushAt = nil
            onActiveMeetingSnapshotChanged?(nil)
            appController?.onMurderModeRecordingEnded()
        case .error(let message):
            stopElapsedTimer()
            errorMessage = message
            micLevel = 0
            remoteLevel = 0
            lastActiveMeetingSnapshotPushAt = nil
            onActiveMeetingSnapshotChanged?(nil)
            appController?.onMurderModeRecordingEnded()
        }
    }

    private func startElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.recordingState == .recording else { break }
                self.elapsedSeconds += 1
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
    }

    private func makeActiveMeetingSnapshot(from snapshot: MeetingLiveSnapshot) -> ActiveMeetingSnapshot {
        let participantNames = Dictionary(
            uniqueKeysWithValues: snapshot.participants.map { ($0.id, $0.name) }
        )
        let recentTurns = snapshot.turns.suffix(25).map { turn in
            ActiveMeetingTurn(
                speaker: participantNames[turn.speaker] ?? turn.speaker.defaultDisplayName,
                startSeconds: turn.startSeconds,
                text: turn.text,
                isTentative: turn.isTentative
            )
        }
        return ActiveMeetingSnapshot(
            isRecording: recordingState == .recording || recordingState == .paused,
            isPaused: recordingState == .paused,
            title: snapshot.title,
            startedAt: snapshot.startedAt,
            elapsedSeconds: max(elapsedSeconds, snapshot.elapsedSeconds),
            recentTurns: recentTurns
        )
    }

    private func pushActiveMeetingSnapshot(force: Bool) {
        guard let callback = onActiveMeetingSnapshotChanged else { return }
        guard recordingState == .recording || recordingState == .paused,
              let snapshot = liveSnapshot else {
            return
        }
        let now = Date()
        if !force,
           let lastPush = lastActiveMeetingSnapshotPushAt,
           now.timeIntervalSince(lastPush) < 2.0 {
            return
        }
        lastActiveMeetingSnapshotPushAt = now
        callback(makeActiveMeetingSnapshot(from: snapshot))
    }

    private func startWatchingFolder() {
        watcherTask?.cancel()
        watcherTask = Task { [weak self] in
            guard let self else { return }
            let stream = store.watchDirectory(debounce: 0.25)
            for await _ in stream {
                guard !Task.isCancelled else { break }
                await self.refreshMeetings()
            }
        }
    }

    // MARK: - Debug Preview Fixtures

    #if DEBUG
    func applyDebugMode(_ mode: DebugMode) {
        debugMode = mode
        watcherTask?.cancel()
        stopElapsedTimer()
        errorMessage = nil
        diarizerErrorMessage = nil
        searchQuery = ""
        transcriptSearchQuery = ""
        speakerFilter = nil
        showRawMarkdown = false

        let fixtures = Self.makeDebugFixtures(folder: meetingsFolderURL)
        meetings = fixtures.summaries
        debugDocuments = fixtures.documents
        debugRawMarkdownByID = fixtures.rawByID

        switch mode {
        case .setup:
            recordingState = .idle
            selectedMeetingID = nil
            activeDocument = nil
            rawMarkdown = ""
            liveSnapshot = nil
            systemAudioGranted = false
            systemAudioDenied = false
            debugForcedDiarizerInstalled = false
            isPreparingDiarizer = false
            diarizerDownloadProgress = nil
            showSetupView = true

        case .empty:
            recordingState = .idle
            selectedMeetingID = nil
            activeDocument = nil
            rawMarkdown = ""
            liveSnapshot = nil
            systemAudioGranted = true
            systemAudioDenied = false
            debugForcedDiarizerInstalled = true
            showSetupView = false

        case .live:
            recordingState = .recording
            selectedMeetingID = nil
            activeDocument = nil
            rawMarkdown = ""
            systemAudioGranted = true
            systemAudioDenied = false
            debugForcedDiarizerInstalled = true
            showSetupView = false
            elapsedSeconds = 862
            micLevel = 0.56
            remoteLevel = 0.72
            isMicMuted = false
            systemAudioSilentWarning = false
            liveSnapshot = fixtures.liveSnapshot

        case .reader:
            recordingState = .idle
            liveSnapshot = nil
            systemAudioGranted = true
            systemAudioDenied = false
            debugForcedDiarizerInstalled = true
            showSetupView = false
            if let first = fixtures.summaries.first {
                selectedMeetingID = first.id
                activeDocument = fixtures.documents[first.id]
                rawMarkdown = fixtures.rawByID[first.id] ?? ""
            }
        }
    }

    private struct DebugFixtureBundle {
        let summaries: [MeetingSummary]
        let documents: [UUID: MeetingDocument]
        let rawByID: [UUID: String]
        let liveSnapshot: MeetingLiveSnapshot
    }

    private static func makeDebugFixtures(folder: URL) -> DebugFixtureBundle {
        let now = Date()
        let cal = Calendar.current
        let todayMorning = cal.date(byAdding: .hour, value: -2, to: now) ?? now
        let todayEarlier = cal.date(byAdding: .hour, value: -5, to: now) ?? now
        let yesterday = cal.date(byAdding: .day, value: -1, to: now) ?? now
        let threeDaysAgo = cal.date(byAdding: .day, value: -3, to: now) ?? now
        let twoWeeksAgo = cal.date(byAdding: .day, value: -14, to: now) ?? now

        let doc1ID = UUID(uuidString: "7B3E4A12-9C01-4D8E-A2F1-3E8C90B14F22")!
        let doc1 = MeetingDocument(
            id: doc1ID,
            title: "Q4 Launch Architecture Review",
            date: todayMorning,
            durationSeconds: 2538,
            speechModel: "Parakeet v3",
            diarizerModel: "Nemotron 3 (fast32)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Alex"),
                MeetingParticipant(id: .remote(1), name: "Maya"),
                MeetingParticipant(id: .remote(2), name: "Participant 3"),
            ],
            turns: [
                MeetingTurn(
                    speaker: .you,
                    startSeconds: 4,
                    endSeconds: 18,
                    text: "Thanks everyone for hopping on. Let's walk through the on-device Conspiracy pipeline and sign off on the Markdown handoff format before we cut the beta."
                ),
                MeetingTurn(
                    speaker: .remote(0),
                    startSeconds: 21,
                    endSeconds: 44,
                    text: "Sounds good. On the Core Audio side, the global process tap excludes our own PID cleanly and rebuilds automatically if someone swaps from MacBook speakers to AirPods mid-call."
                ),
                MeetingTurn(
                    speaker: .remote(1),
                    startSeconds: 47,
                    endSeconds: 72,
                    text: "And Nemotron 3 in the fast32 preset is running at roughly 179× real-time on Apple Silicon. Speaker attributions lock in under three seconds while keeping memory well below 3 MB per hour of probability frames."
                ),
                MeetingTurn(
                    speaker: .you,
                    startSeconds: 76,
                    endSeconds: 98,
                    text: "Love those numbers. What happens if an external coding agent appends a Summary or Action Items section to the Markdown file after the meeting ends?"
                ),
                MeetingTurn(
                    speaker: .remote(2),
                    startSeconds: 101,
                    endSeconds: 129,
                    text: "The codec treats any level-two heading below the turns as a preserved trailing section. So even if you rename Participant 3 to Jordan later inside Corvanib, your agent's notes stay completely intact."
                ),
                MeetingTurn(
                    speaker: .remote(0),
                    startSeconds: 133,
                    endSeconds: 158,
                    text: "One privacy detail worth double-checking: temporary crash-recovery WAV buffers delete automatically the millisecond the atomic Markdown write succeeds, and orphaned scratch folders clear on next launch."
                ),
                MeetingTurn(
                    speaker: .you,
                    startSeconds: 162,
                    endSeconds: 185,
                    text: "Perfect. Let's keep the default folder right in Documents so people can point Obsidian or Claude Code at it without hunting through Library containers."
                ),
            ],
            trailingMarkdown: """
            ## Summary

            - Core Audio Process Tap handles dynamic output-device switches and excludes Corvanib's own sounds.
            - Nemotron 3 (`fast32`) resolves remote speakers in ~2.9 s on-device with flat memory usage.
            - Atomic Markdown persistence preserves agent-appended sections across speaker and title renames.
            """,
            fileURL: folder.appendingPathComponent("2026-12-11 10-30 Q4 Launch Architecture Review.md")
        )

        let doc2ID = UUID(uuidString: "A19C04E0-4B21-48F2-910C-8D2F019A4411")!
        let doc2 = MeetingDocument(
            id: doc2ID,
            title: "Design Critique · Liquid Glass",
            date: todayEarlier,
            durationSeconds: 1680,
            speechModel: "Parakeet v3",
            diarizerModel: "Nemotron 3 (fast32)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Elena"),
                MeetingParticipant(id: .remote(1), name: "Sam"),
            ],
            turns: [
                MeetingTurn(speaker: .remote(0), startSeconds: 12, endSeconds: 34, text: "The two-column editorial dialogue layout reads much more cleanly than chat bubbles — you can scan a forty-minute meeting in seconds."),
                MeetingTurn(speaker: .you, startSeconds: 38, endSeconds: 59, text: "Agreed. Let's keep the Bayer dot-matrix waves compact in the telemetry strip and make sure every speaker chip passes AA contrast in both Light and Dark mode."),
            ],
            fileURL: folder.appendingPathComponent("2026-12-11 08-15 Design Critique Liquid Glass.md")
        )

        let doc3ID = UUID(uuidString: "C82B7710-2E11-4A95-8F43-1B7C5E920311")!
        let doc3 = MeetingDocument(
            id: doc3ID,
            title: "Customer Interview — Studio Nord",
            date: yesterday,
            durationSeconds: 3060,
            speechModel: "Cohere 2.0 Nano",
            diarizerModel: "Nemotron 3 (fast32)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Henrik"),
            ],
            turns: [
                MeetingTurn(speaker: .remote(0), startSeconds: 8, endSeconds: 42, text: "Our biggest blocker with cloud meeting bots is client NDA compliance. Having everything stay local as plain Markdown in our repo folder solves that immediately."),
            ],
            fileURL: folder.appendingPathComponent("2026-12-10 15-00 Customer Interview Studio Nord.md")
        )

        let doc4ID = UUID(uuidString: "D94F1120-5C84-4E12-B801-9F4A2C301177")!
        let doc4 = MeetingDocument(
            id: doc4ID,
            title: "Weekly Core ML Performance Sync",
            date: threeDaysAgo,
            durationSeconds: 2040,
            speechModel: "Parakeet v3",
            diarizerModel: "Nemotron 3 (c128-w8a8)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Alex"),
                MeetingParticipant(id: .remote(1), name: "Maya"),
                MeetingParticipant(id: .remote(2), name: "Devon"),
                MeetingParticipant(id: .remote(3), name: "Priya"),
            ],
            turns: [
                MeetingTurn(speaker: .remote(1), startSeconds: 15, endSeconds: 51, text: "Quantized w8a8 split graphs stay 100% on the Neural Engine, leaving GPU headroom free even during screen-sharing calls."),
            ],
            fileURL: folder.appendingPathComponent("2026-12-08 11-00 Weekly Core ML Performance Sync.md")
        )

        let doc5ID = UUID(uuidString: "E31D9988-7A23-4F90-8112-4A9E0C882244")!
        let doc5 = MeetingDocument(
            id: doc5ID,
            title: "Q3 Security & Privacy Audit",
            date: twoWeeksAgo,
            durationSeconds: 4320,
            speechModel: "Parakeet v3",
            diarizerModel: "Nemotron 3 (fast128)",
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Claire"),
                MeetingParticipant(id: .remote(1), name: "Marcus"),
                MeetingParticipant(id: .remote(2), name: "Nadia"),
            ],
            turns: [
                MeetingTurn(speaker: .remote(0), startSeconds: 22, endSeconds: 60, text: "Diagnostic logs passed inspection with zero transcript strings, device identifiers, or user file paths leaked."),
            ],
            fileURL: folder.appendingPathComponent("2026-11-27 14-00 Q3 Security and Privacy Audit.md")
        )

        let allDocs = [doc1, doc2, doc3, doc4, doc5]
        var docMap: [UUID: MeetingDocument] = [:]
        var rawMap: [UUID: String] = [:]
        var summaries: [MeetingSummary] = []

        for doc in allDocs {
            docMap[doc.id] = doc
            rawMap[doc.id] = MeetingMarkdownCodec.encode(doc)
            summaries.append(MeetingSummary(
                id: doc.id,
                fileURL: doc.fileURL!,
                title: doc.title,
                date: doc.date,
                durationSeconds: doc.durationSeconds,
                participantCount: doc.participants.count,
                participantNames: doc.participants.map(\.name),
                previewText: doc.turns.first?.text ?? "",
                modifiedAt: doc.date
            ))
        }

        let liveSnap = MeetingLiveSnapshot(
            documentID: UUID(),
            title: "Product Roadmap Sync",
            startedAt: now.addingTimeInterval(-862),
            elapsedSeconds: 862,
            participants: [
                MeetingParticipant(id: .you, name: "You"),
                MeetingParticipant(id: .remote(0), name: "Alex"),
                MeetingParticipant(id: .remote(1), name: "Maya"),
                MeetingParticipant(id: .remote(2), name: "Participant 3"),
            ],
            turns: [
                MeetingTurn(
                    speaker: .you,
                    startSeconds: 612,
                    endSeconds: 641,
                    text: "Let's lock the beta milestone for Friday. The dual-stream audio capture is super clean now, even when someone speaks on laptop speakers."
                ),
                MeetingTurn(
                    speaker: .remote(0),
                    startSeconds: 645,
                    endSeconds: 682,
                    text: "Agreed. The echo gate attenuated speaker bleed across all our Zoom and Meet tests without clipping double-talk when two people chime in together."
                ),
                MeetingTurn(
                    speaker: .remote(1),
                    startSeconds: 686,
                    endSeconds: 728,
                    text: "I also tested renaming speakers mid-meeting — clicking a chip updates every prior paragraph immediately and carries through to the final Markdown file."
                ),
                MeetingTurn(
                    speaker: .remote(2),
                    startSeconds: 734,
                    endSeconds: 775,
                    text: "Quick question on shortcuts: can people still browse older transcripts while a call is recording in the background?"
                ),
                MeetingTurn(
                    speaker: .you,
                    startSeconds: 780,
                    endSeconds: 818,
                    text: "Yes! The sidebar New Meeting button turns into a live recording pill, so you can jump back to the studio in one click — and closing the window keeps recording safely."
                ),
                MeetingTurn(
                    speaker: .remote(0),
                    startSeconds: 846,
                    endSeconds: 861,
                    text: "That's huge for long architecture reviews. Next up, let's walk through the remaining polish items for the release notes…",
                    isTentative: true
                ),
            ]
        )

        return DebugFixtureBundle(summaries: summaries, documents: docMap, rawByID: rawMap, liveSnapshot: liveSnap)
    }
    #endif
}
