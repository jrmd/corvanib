import AppKit
import Combine
import CorvanibCore
import Foundation

/// Chronological bucket for the Conspiracy sidebar meeting list.
enum ConspiracyMeetingTimeGroup: Int, CaseIterable, Identifiable {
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

struct ConspiracyMeetingSection: Identifiable {
    let group: ConspiracyMeetingTimeGroup
    let meetings: [MeetingSummary]
    var id: ConspiracyMeetingTimeGroup { group }
}

/// IPC-driven state store powering `Conspiracy.app`'s SwiftUI views.
/// Audio capture (`MeetingPipeline`, `SystemAudioTap`), diarization, `MeetingStore`, `GitSync`,
/// and `DictionaryStore` remain owned by `Corvanib.app`.
@MainActor
final class ConspiracyIPCStore: ObservableObject {
    // MARK: - Mirrored Host State

    @Published var meetings: [MeetingSummary] = []
    @Published var selectedMeetingID: UUID?
    @Published var activeDocument: MeetingDocument?
    @Published var rawMarkdown: String = ""
    @Published var recordingState: MeetingState = .idle
    @Published var elapsedSeconds: TimeInterval = 0
    /// Non-`@Published` so 30–60 Hz audio meter ticks are polled directly by `DualChannelDitherWave`'s
    /// `TimelineView` without invalidating the entire Conspiracy SwiftUI tree.
    private(set) var micLevel: Float = 0
    private(set) var remoteLevel: Float = 0
    @Published var liveSnapshot: MeetingLiveSnapshot?
    @Published var systemAudioSilentWarning: Bool = false
    @Published var isMicMuted: Bool = false
    @Published var activeMicrophoneName: String = String(
        localized: "Default microphone",
        comment: "Name shown for the microphone when macOS does not report a device name."
    )
    @Published var activeSpeechModelName: String = SpeechModel.parakeetV3.shortName
    @Published var isSpeechModelReady: Bool = false
    @Published var isMicrophoneGranted: Bool = false
    @Published var diarizationModel: DiarizationModel = .default
    @Published var isDiarizerInstalled: Bool = false
    @Published var installedDiarizerModels: Set<DiarizationModel> = []
    @Published var isPreparingDiarizer: Bool = false
    @Published var preparingDiarizerModel: DiarizationModel?
    @Published var diarizerDownloadProgress: Double?
    @Published var diarizerErrorMessage: String?
    @Published var systemAudioGranted: Bool = false
    @Published var systemAudioDenied: Bool = false
    @Published var meetingsFolderPath: String = ""
    @Published var isUsingCustomFolder: Bool = false
    @Published var corvidSpecies: CorvidSpecies = .carrionCrow
    @Published var gitSync: WorkspaceGitSyncState = .disabled
    @Published var errorMessage: String?
    @Published var flockTransitionToken: Int = 0
    @Published var holdingPreLiveView: Bool = false

    // MARK: - Local UI State

    @Published var searchQuery: String = ""
    @Published var transcriptSearchQuery: String = ""
    @Published var speakerFilter: MeetingSpeakerID?
    @Published var showRawMarkdown: Bool = false
    @Published var showSetupView: Bool = false
    @Published var hasReceivedInitialSnapshot: Bool = false

    // MARK: - IPC Sender

    var sendMessage: ((WorkspaceIPCMessage) -> Void)?

    private var elapsedTimerTask: Task<Void, Never>?
    private var flockSwapTask: Task<Void, Never>?

    deinit {
        elapsedTimerTask?.cancel()
        flockSwapTask?.cancel()
    }

    // MARK: - Derived State

    var isRecording: Bool {
        switch recordingState {
        case .preparing, .recording, .paused, .finalizing: true
        case .idle, .error: false
        }
    }

    var isActivelyRecording: Bool {
        recordingState == .recording
    }

    var isViewingLiveSession: Bool {
        isRecording && selectedMeetingID == nil && !showSetupView && !holdingPreLiveView
    }

    var needsSetup: Bool {
        !systemAudioGranted || !isDiarizerInstalled
    }

    var formattedElapsed: String {
        MeetingDocument.formatTimestamp(elapsedSeconds)
    }

    var abbreviatedFolderPath: String {
        guard !meetingsFolderPath.isEmpty else { return "~/Documents/Corvanib Meetings" }
        return (meetingsFolderPath as NSString).abbreviatingWithTildeInPath
    }

    var filteredMeetings: [MeetingSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return meetings }
        return meetings.filter { summary in
            if summary.title.lowercased().contains(query) { return true }
            if summary.participantNames.contains(where: { $0.lowercased().contains(query) }) { return true }
            if summary.previewText.lowercased().contains(query) { return true }
            return false
        }
    }

    var groupedMeetings: [ConspiracyMeetingSection] {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday

        var buckets: [ConspiracyMeetingTimeGroup: [MeetingSummary]] = [:]
        for meeting in filteredMeetings {
            let bucket: ConspiracyMeetingTimeGroup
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
        return ConspiracyMeetingTimeGroup.allCases.compactMap { group in
            guard let items = buckets[group], !items.isEmpty else { return nil }
            return ConspiracyMeetingSection(group: group, meetings: items)
        }
    }

    // MARK: - Applying Host IPC Updates

    func applySnapshot(_ snapshot: ConspiracyStateSnapshotDTO) {
        let wasRecording = isRecording
        meetings = snapshot.meetings
        selectedMeetingID = snapshot.selectedMeetingID
        activeDocument = snapshot.activeDocument
        rawMarkdown = snapshot.rawMarkdown
        recordingState = snapshot.recordingState.meetingState
        elapsedSeconds = snapshot.elapsedSeconds
        liveSnapshot = snapshot.liveSnapshot?.meetingLiveSnapshot
        systemAudioSilentWarning = snapshot.systemAudioSilentWarning
        isMicMuted = snapshot.isMicMuted
        activeMicrophoneName = snapshot.activeMicrophoneName
        activeSpeechModelName = snapshot.activeSpeechModelName
        isSpeechModelReady = snapshot.isSpeechModelReady
        isMicrophoneGranted = snapshot.isMicrophoneGranted
        diarizationModel = snapshot.diarizationModel.diarizationModel
        isDiarizerInstalled = snapshot.isDiarizerInstalled
        installedDiarizerModels = Set(snapshot.installedDiarizerModels.map(\.diarizationModel))
        isPreparingDiarizer = snapshot.isPreparingDiarizer
        preparingDiarizerModel = snapshot.preparingDiarizerModel?.diarizationModel
        diarizerDownloadProgress = snapshot.diarizerDownloadProgress
        diarizerErrorMessage = snapshot.diarizerErrorMessage
        systemAudioGranted = snapshot.systemAudioGranted
        systemAudioDenied = snapshot.systemAudioDenied
        meetingsFolderPath = snapshot.meetingsFolderPath
        isUsingCustomFolder = snapshot.isUsingCustomFolder
        if let species = CorvidSpecies(rawValue: snapshot.corvidSpecies) {
            corvidSpecies = species
        }
        gitSync = snapshot.gitSync
        errorMessage = snapshot.errorMessage

        if !hasReceivedInitialSnapshot {
            hasReceivedInitialSnapshot = true
            // When reopening Conspiracy during an active recording, jump straight into Live Studio.
            if isRecording {
                showSetupView = false
                selectedMeetingID = nil
            }
        }

        if snapshot.recordingState == .recording {
            startElapsedTimer()
        } else {
            stopElapsedTimer()
            if !isRecording {
                micLevel = 0
                remoteLevel = 0
            }
        }

        if wasRecording && !isRecording {
            cancelFlockHold()
        }
        if snapshot.recordingState != .idle && snapshot.recordingState != .preparing {
            // Host already entered recording state.
            if flockSwapTask == nil {
                holdingPreLiveView = false
            }
        }
    }

    func applyMeetingState(_ state: WorkspaceMeetingState, elapsed: Double, error: String?) {
        let converted = state.meetingState
        recordingState = converted
        elapsedSeconds = elapsed
        if let error {
            errorMessage = error
        } else if converted == .recording || converted == .preparing {
            errorMessage = nil
        }

        switch converted {
        case .recording:
            startElapsedTimer()
        case .paused, .finalizing, .preparing:
            stopElapsedTimer()
        case .idle:
            stopElapsedTimer()
            micLevel = 0
            remoteLevel = 0
            liveSnapshot = nil
            systemAudioSilentWarning = false
            isMicMuted = false
            cancelFlockHold()
        case .error:
            stopElapsedTimer()
            micLevel = 0
            remoteLevel = 0
            cancelFlockHold()
        }
    }

    func applyLiveSnapshot(_ snapshot: WorkspaceMeetingLiveSnapshot?) {
        liveSnapshot = snapshot?.meetingLiveSnapshot
        if let snapshot {
            elapsedSeconds = max(elapsedSeconds, snapshot.elapsedSeconds)
        }
    }

    func applyAudioLevels(mic: Float, remote: Float) {
        micLevel = mic
        remoteLevel = remote
    }

    func applyActiveDocument(meetingID: UUID?, document: MeetingDocument?, rawMarkdown: String) {
        selectedMeetingID = meetingID
        activeDocument = document
        self.rawMarkdown = rawMarkdown
    }

    func applyDiarizerProgress(
        isPreparing: Bool,
        model: WorkspaceDiarizationModel?,
        progress: Double?,
        error: String?,
        isInstalled: Bool
    ) {
        isPreparingDiarizer = isPreparing
        preparingDiarizerModel = model?.diarizationModel
        diarizerDownloadProgress = progress
        diarizerErrorMessage = error
        isDiarizerInstalled = isInstalled
        if let model, isInstalled {
            installedDiarizerModels.insert(model.diarizationModel)
        }
    }

    func applyCorvidSpecies(_ raw: String) {
        if let species = CorvidSpecies(rawValue: raw) {
            corvidSpecies = species
        }
    }

    // MARK: - User Actions (Forwarded to Host over IPC)

    func selectMeeting(_ id: UUID?) {
        cancelFlockHold()
        selectedMeetingID = id
        speakerFilter = nil
        transcriptSearchQuery = ""
        showRawMarkdown = false
        errorMessage = nil
        if id != nil {
            showSetupView = false
        } else {
            activeDocument = nil
            rawMarkdown = ""
        }
        sendMessage?(.conspiracySelectMeeting(id: id))
    }

    func returnToLiveMeeting() {
        cancelFlockHold()
        selectedMeetingID = nil
        showSetupView = false
        sendMessage?(.conspiracySelectMeeting(id: nil))
    }

    func startMeeting() {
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
        if animateFlock {
            holdingPreLiveView = true
            flockTransitionToken += 1
            flockSwapTask?.cancel()
            flockSwapTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(CorvidFlockTransitionOverlay.screenSwapDelay))
                guard !Task.isCancelled, let self else { return }
                self.holdingPreLiveView = false
                self.showSetupView = false
                self.selectedMeetingID = nil
                self.activeDocument = nil
                self.rawMarkdown = ""
                self.speakerFilter = nil
                self.transcriptSearchQuery = ""
            }
        } else {
            showSetupView = false
            selectedMeetingID = nil
            activeDocument = nil
            rawMarkdown = ""
            speakerFilter = nil
            transcriptSearchQuery = ""
        }

        sendMessage?(.conspiracyStartMeeting)
    }

    func pauseOrResume() {
        sendMessage?(.conspiracyPauseOrResume)
    }

    func stopAndSave() {
        cancelFlockHold()
        sendMessage?(.conspiracyStopAndSave)
    }

    func cancelAndDiscard() {
        cancelFlockHold()
        sendMessage?(.conspiracyCancelAndDiscard)
    }

    func toggleMicMute() {
        isMicMuted.toggle()
        sendMessage?(.conspiracyToggleMicMute)
    }

    func updateActiveTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isViewingLiveSession, let snap = liveSnapshot {
            liveSnapshot = MeetingLiveSnapshot(
                documentID: snap.documentID,
                title: trimmed,
                startedAt: snap.startedAt,
                elapsedSeconds: snap.elapsedSeconds,
                participants: snap.participants,
                turns: snap.turns,
                draftFileURL: snap.draftFileURL
            )
        } else if var doc = activeDocument {
            doc.title = trimmed
            activeDocument = doc
        }
        sendMessage?(.conspiracyUpdateActiveTitle(title: trimmed))
    }

    func renameTitle(of summary: MeetingSummary, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sendMessage?(.conspiracyRenameMeeting(id: summary.id, title: trimmed))
    }

    func renameSpeaker(_ speaker: MeetingSpeakerID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? speaker.defaultDisplayName : trimmed
        let live = isViewingLiveSession

        if live, let snap = liveSnapshot {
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
        } else if var doc = activeDocument {
            if let idx = doc.participants.firstIndex(where: { $0.id == speaker }) {
                doc.participants[idx].name = resolved
            } else {
                doc.participants.append(MeetingParticipant(id: speaker, name: resolved))
            }
            activeDocument = doc
        }

        sendMessage?(.conspiracyRenameSpeaker(
            speaker: speaker,
            name: resolved,
            isLive: live,
            meetingID: live ? nil : activeDocument?.id
        ))
    }

    func deleteMeeting(_ summary: MeetingSummary) {
        sendMessage?(.conspiracyDeleteMeeting(id: summary.id))
    }

    func chooseMeetingsFolder() {
        let panel = NSOpenPanel()
        panel.title = String(
            localized: "Choose Meetings Folder",
            comment: "Open panel title when picking a custom folder for Murder Mode Markdown transcripts."
        )
        panel.prompt = String(localized: "Choose", comment: "Confirm button in the folder picker panel.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if !meetingsFolderPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: meetingsFolderPath, isDirectory: true)
        }
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        sendMessage?(.conspiracySetMeetingsDirectory(path: chosen.path))
    }

    func resetMeetingsFolder() {
        sendMessage?(.conspiracySetMeetingsDirectory(path: nil))
    }

    func revealMeetingsFolder() {
        sendMessage?(.conspiracyRevealMeetingsFolder)
    }

    func requestSystemAudioAccess() {
        sendMessage?(.conspiracyRequestSystemAudioAccess)
    }

    func openSystemAudioSettings() {
        sendMessage?(.conspiracyOpenSystemAudioSettings)
    }

    func downloadDiarizerModel(_ model: DiarizationModel) {
        sendMessage?(.conspiracyDownloadDiarizerModel(WorkspaceDiarizationModel(model)))
    }

    func cancelDiarizerDownload() {
        sendMessage?(.conspiracyCancelDiarizerDownload)
    }

    func selectDiarizationModel(_ model: DiarizationModel) {
        diarizationModel = model
        sendMessage?(.conspiracySelectDiarizationModel(WorkspaceDiarizationModel(model)))
    }

    func gitSyncNow() {
        sendMessage?(.gitSyncNow)
    }

    func openSyncSettings() {
        sendMessage?(.openSettings(tab: .sync))
    }

    func openSettings() {
        sendMessage?(.openSettings(tab: nil))
    }

    // MARK: - Clipboard & Agent Handoff Actions

    @discardableResult
    func copyMarkdown(for summary: MeetingSummary? = nil) -> Bool {
        if let summary, summary.id != activeDocument?.id {
            sendMessage?(.conspiracyCopyMarkdown(meetingID: summary.id))
            return true
        }
        if !rawMarkdown.isEmpty {
            copyToPasteboard(rawMarkdown)
            return true
        }
        if let doc = activeDocument {
            copyToPasteboard(MeetingMarkdownCodec.encode(doc))
            return true
        }
        if let summary {
            sendMessage?(.conspiracyCopyMarkdown(meetingID: summary.id))
            return true
        }
        return false
    }

    @discardableResult
    func copyFilePath(for summary: MeetingSummary? = nil) -> Bool {
        let url = summary?.fileURL ?? activeDocument?.fileURL
        if let path = url?.path, !path.isEmpty {
            copyToPasteboard(path)
            return true
        }
        sendMessage?(.conspiracyCopyFilePath(meetingID: summary?.id ?? activeDocument?.id))
        return true
    }

    func revealInFinder(for summary: MeetingSummary? = nil) {
        if let url = summary?.fileURL ?? activeDocument?.fileURL,
           FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            sendMessage?(.conspiracyRevealInFinder(meetingID: summary?.id ?? activeDocument?.id))
        }
    }

    func openInDefaultEditor(for summary: MeetingSummary? = nil) {
        if let url = summary?.fileURL ?? activeDocument?.fileURL,
           FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            sendMessage?(.conspiracyOpenInDefaultEditor(meetingID: summary?.id ?? activeDocument?.id))
        }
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
        sendMessage?(.conspiracyOpenQuickDictionary(text: turn.text))
    }

    // MARK: - Private Helpers

    private func cancelFlockHold() {
        flockSwapTask?.cancel()
        flockSwapTask = nil
        holdingPreLiveView = false
    }

    private func startElapsedTimer() {
        guard elapsedTimerTask == nil else { return }
        elapsedTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.recordingState == .recording else { break }
                self.elapsedSeconds += 1
            }
            if let self {
                self.elapsedTimerTask = nil
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
