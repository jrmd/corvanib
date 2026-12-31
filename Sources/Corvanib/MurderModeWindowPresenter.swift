import AppKit
import Combine
import CorvanibCore
import Foundation

/// Host-side bridge for Conspiracy's standalone helper process (`Conspiracy.app`).
/// `Corvanib.app` never creates an in-process Conspiracy `NSWindow` and never calls
/// `NSApp.activate` when opening or focusing Conspiracy. Audio capture (`MeetingPipeline`,
/// `SystemAudioTap`), diarization, `MeetingStore`, `GitSync`, `DictionaryStore`, and TCC
/// permissions remain inside `Corvanib.app`.
@MainActor
final class MurderModeWindowPresenter: NSObject {
    static let shared = MurderModeWindowPresenter()

    private weak var appController: AppController?
    private var cancellables = Set<AnyCancellable>()
    private var configured = false
    private var lastLevelPushAt: CFAbsoluteTime = 0
    private var pendingSnapshotTask: Task<Void, Never>?
    private(set) var isVisible: Bool = false

    func configure(controller: AppController) {
        self.appController = controller
        guard !configured else { return }
        configured = true

        DockHelperManager.shared.setMessageHandler(for: .conspiracy) { [weak self] message in
            self?.handleIncoming(message)
        }

        let mm = controller.murderMode
        mm.onAudioLevelsChanged = { [weak self] mic, remote in
            self?.pushAudioLevels(mic: mic, remote: remote)
        }

        // Coalesce state changes into clean snapshot pushes when Conspiracy is connected.
        let publishers: [AnyPublisher<Void, Never>] = [
            mm.$meetings.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$selectedMeetingID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$activeDocument.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$rawMarkdown.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$systemAudioSilentWarning.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$isMicMuted.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$diarizationModel.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$isPreparingDiarizer.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$preparingDiarizerModel.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$diarizerDownloadProgress.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$diarizerErrorMessage.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$systemAudioGranted.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$systemAudioDenied.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$meetingsFolderURL.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$isUsingCustomFolder.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$diarizerStorageRevision.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            mm.$errorMessage.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            controller.$corvidSpecies.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            controller.gitSync.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(publishers)
            .sink { [weak self] in
                self?.scheduleSnapshotPush()
            }
            .store(in: &cancellables)

        mm.$recordingState
            .dropFirst()
            .sink { [weak self] state in
                guard let self, DockHelperManager.shared.isConnected(.conspiracy) else { return }
                DockHelperManager.shared.send(
                    .conspiracyMeetingState(
                        state: WorkspaceMeetingState(state),
                        elapsedSeconds: mm.elapsedSeconds,
                        errorMessage: mm.errorMessage
                    ),
                    to: .conspiracy
                )
                self.scheduleSnapshotPush()
            }
            .store(in: &cancellables)

        mm.$liveSnapshot
            .dropFirst()
            .sink { [weak self] snapshot in
                guard let self, DockHelperManager.shared.isConnected(.conspiracy) else { return }
                DockHelperManager.shared.send(
                    .conspiracyLiveSnapshot(snapshot.map(WorkspaceMeetingLiveSnapshot.init)),
                    to: .conspiracy
                )
            }
            .store(in: &cancellables)

        mm.$diarizerDownloadProgress
            .dropFirst()
            .sink { [weak self] progress in
                guard let self, DockHelperManager.shared.isConnected(.conspiracy) else { return }
                DockHelperManager.shared.send(
                    .conspiracyDiarizerProgress(
                        isPreparing: mm.isPreparingDiarizer,
                        model: mm.preparingDiarizerModel.map(WorkspaceDiarizationModel.init),
                        progress: progress,
                        error: mm.diarizerErrorMessage,
                        isInstalled: mm.isDiarizerInstalled
                    ),
                    to: .conspiracy
                )
            }
            .store(in: &cancellables)
    }

    // MARK: - Window Lifecycle Directives

    func show(controller: AppController, from sourceApp: NSRunningApplication? = nil) {
        configure(controller: controller)
        controller.murderMode.ensureLoaded()
        isVisible = true

        let manager = DockHelperManager.shared
        let snapshot = makeSnapshot(controller: controller)
        if manager.isConnected(.conspiracy) {
            _ = manager.send(.conspiracySnapshot(snapshot), to: .conspiracy)
            _ = manager.send(.show, to: .conspiracy)
        } else {
            _ = manager.send(.conspiracySnapshot(snapshot), to: .conspiracy, queueIfDisconnected: true)
            _ = manager.ensureLaunched(.conspiracy, andSend: .show)
        }
    }

    func focus(controller: AppController, from sourceApp: NSRunningApplication? = nil) {
        configure(controller: controller)
        controller.murderMode.ensureLoaded()
        isVisible = true

        let manager = DockHelperManager.shared
        if manager.isConnected(.conspiracy) {
            _ = manager.send(.conspiracySnapshot(makeSnapshot(controller: controller)), to: .conspiracy)
            _ = manager.send(.focus, to: .conspiracy)
        } else {
            _ = manager.send(.conspiracySnapshot(makeSnapshot(controller: controller)), to: .conspiracy, queueIfDisconnected: true)
            _ = manager.ensureLaunched(.conspiracy, andSend: .focus)
        }
    }

    func toggle(controller: AppController) {
        configure(controller: controller)
        let manager = DockHelperManager.shared
        if isVisible && manager.isConnected(.conspiracy) {
            _ = manager.send(.toggle, to: .conspiracy)
        } else {
            show(controller: controller)
        }
    }

    func close() {
        // Never stop an active meeting recording when closing the Conspiracy window;
        // recording stays alive in Corvanib.app with live status in the menu bar.
        isVisible = false
        pendingSnapshotTask?.cancel()
        pendingSnapshotTask = nil
        DockHelperManager.shared.deactivate(.conspiracy)
    }

    // MARK: - Host -> Helper Updates

    private func scheduleSnapshotPush() {
        guard DockHelperManager.shared.isConnected(.conspiracy) else { return }
        pendingSnapshotTask?.cancel()
        pendingSnapshotTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let self, let controller = self.appController else { return }
            self.pendingSnapshotTask = nil
            guard DockHelperManager.shared.isConnected(.conspiracy) else { return }
            _ = DockHelperManager.shared.send(
                .conspiracySnapshot(self.makeSnapshot(controller: controller)),
                to: .conspiracy
            )
        }
    }

    private func pushSnapshotNow() {
        guard let controller = appController else { return }
        controller.murderMode.ensureLoaded()
        _ = DockHelperManager.shared.send(
            .conspiracySnapshot(makeSnapshot(controller: controller)),
            to: .conspiracy
        )
    }

    private func pushAudioLevels(mic: Float, remote: Float) {
        guard isVisible, DockHelperManager.shared.isConnected(.conspiracy) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        // Throttle meter frames to ~30 Hz over IPC; DualChannelDitherWave interpolates smoothly at 60 fps.
        guard now - lastLevelPushAt >= (1.0 / 30.0) else { return }
        lastLevelPushAt = now
        _ = DockHelperManager.shared.send(.conspiracyAudioLevels(mic: mic, remote: remote), to: .conspiracy)
    }

    private func makeSnapshot(controller: AppController) -> ConspiracyStateSnapshotDTO {
        let mm = controller.murderMode
        return ConspiracyStateSnapshotDTO(
            meetings: mm.meetings,
            selectedMeetingID: mm.selectedMeetingID,
            activeDocument: mm.activeDocument,
            rawMarkdown: mm.rawMarkdown,
            recordingState: WorkspaceMeetingState(mm.recordingState),
            elapsedSeconds: mm.elapsedSeconds,
            liveSnapshot: mm.liveSnapshot.map(WorkspaceMeetingLiveSnapshot.init),
            systemAudioSilentWarning: mm.systemAudioSilentWarning,
            isMicMuted: mm.isMicMuted,
            activeMicrophoneName: mm.activeMicrophoneName,
            activeSpeechModelName: mm.activeSpeechModelName,
            isSpeechModelReady: mm.isSpeechModelReady,
            isMicrophoneGranted: mm.isMicrophoneGranted,
            diarizationModel: WorkspaceDiarizationModel(mm.diarizationModel),
            isDiarizerInstalled: mm.isDiarizerInstalled,
            installedDiarizerModels: DiarizationModel.allCases.filter(\.isInstalled).map(WorkspaceDiarizationModel.init),
            isPreparingDiarizer: mm.isPreparingDiarizer,
            preparingDiarizerModel: mm.preparingDiarizerModel.map(WorkspaceDiarizationModel.init),
            diarizerDownloadProgress: mm.diarizerDownloadProgress,
            diarizerErrorMessage: mm.diarizerErrorMessage,
            systemAudioGranted: mm.systemAudioGranted,
            systemAudioDenied: mm.systemAudioDenied,
            meetingsFolderPath: mm.meetingsFolderURL.path,
            isUsingCustomFolder: mm.isUsingCustomFolder,
            corvidSpecies: controller.corvidSpecies.rawValue,
            gitSync: makeGitSyncState(controller.gitSync),
            errorMessage: mm.errorMessage,
            flockTransitionToken: mm.flockTransitionToken,
            holdingPreLiveView: mm.holdingPreLiveView
        )
    }

    private func makeGitSyncState(_ gitSync: GitSyncController) -> WorkspaceGitSyncState {
        let activity: WorkspaceGitSyncState.Activity
        switch gitSync.activity {
        case .disabled: activity = .disabled
        case .idle: activity = .idle
        case .syncing: activity = .syncing
        case .offline: activity = .offline
        case .pausedForActivity: activity = .pausedForActivity
        case .error(let msg): activity = .error(msg)
        }
        let title: String
        if case .idle = gitSync.activity, gitSync.unresolvedConflicts.isEmpty,
           let rel = gitSync.relativeLastSyncedText(referenceDate: Date()) {
            title = String(localized: "Git Sync · Synced \(rel)", comment: "Hover tooltip title showing relative last sync time.")
        } else {
            title = gitSync.tooltipTitle
        }
        return WorkspaceGitSyncState(
            isEnabled: gitSync.config.isEnabled,
            syncNotes: gitSync.config.syncNotes,
            syncMeetings: gitSync.config.syncMeetings,
            activity: activity,
            isSyncing: gitSync.isSyncing,
            unresolvedConflictCount: gitSync.unresolvedConflicts.count,
            tooltipTitle: title,
            tooltipDetail: gitSync.tooltipDetail,
            lastSyncedAt: gitSync.lastSyncedAt
        )
    }

    // MARK: - Helper -> Host Message Handling

    private func handleIncoming(_ message: WorkspaceIPCMessage) {
        guard let controller = appController else { return }
        let mm = controller.murderMode

        switch message {
        case .helperReady:
            isVisible = true
            pushSnapshotNow()

        case .helperClosing:
            isVisible = false
            pendingSnapshotTask?.cancel()
            pendingSnapshotTask = nil

        case .conspiracyRequestSnapshot:
            isVisible = true
            pushSnapshotNow()

        case .conspiracyStartMeeting:
            mm.startMeeting()

        case .conspiracyPauseOrResume:
            mm.pauseOrResume()

        case .conspiracyStopAndSave:
            mm.stopAndSave()

        case .conspiracyCancelAndDiscard:
            mm.cancelAndDiscard()

        case .conspiracyToggleMicMute:
            mm.toggleMicMute()

        case .conspiracySelectMeeting(let id):
            mm.selectMeeting(id)
            _ = DockHelperManager.shared.send(
                .conspiracyActiveDocument(
                    meetingID: mm.selectedMeetingID,
                    document: mm.activeDocument,
                    rawMarkdown: mm.rawMarkdown
                ),
                to: .conspiracy
            )

        case .conspiracyUpdateActiveTitle(let title):
            mm.updateActiveTitle(title)

        case .conspiracyRenameMeeting(let id, let title):
            if let summary = mm.meetings.first(where: { $0.id == id }) {
                mm.renameTitle(of: summary, to: title)
            }

        case .conspiracyRenameSpeaker(let speaker, let name, let isLive, let meetingID):
            if isLive {
                Task { await mm.pipeline.renameSpeaker(speaker, to: name) }
            } else if meetingID == nil || meetingID == mm.selectedMeetingID {
                mm.renameSpeaker(speaker, to: name)
            } else if let meetingID, let summary = mm.meetings.first(where: { $0.id == meetingID }) {
                do {
                    _ = try mm.store.renameSpeaker(at: summary.fileURL, speakerID: speaker, to: name)
                    controller.gitSync.noteLocalChange(section: .meetings)
                    mm.onMeetingsChanged?()
                    Task { await mm.refreshMeetings() }
                } catch {
                    mm.errorMessage = error.localizedDescription
                }
            }

        case .conspiracyDeleteMeeting(let id):
            if let summary = mm.meetings.first(where: { $0.id == id }) {
                mm.deleteMeeting(summary)
            }

        case .conspiracyChooseMeetingsFolder:
            mm.chooseMeetingsFolder()

        case .conspiracyResetMeetingsFolder:
            mm.resetMeetingsFolder()

        case .conspiracySetMeetingsDirectory(let path):
            mm.setMeetingsDirectory(path.map { URL(fileURLWithPath: $0, isDirectory: true) })

        case .conspiracyRevealMeetingsFolder:
            mm.revealMeetingsFolder()

        case .conspiracyRequestSystemAudioAccess:
            mm.requestSystemAudioAccess()

        case .conspiracyOpenSystemAudioSettings:
            mm.openSystemAudioSettings()

        case .conspiracyDownloadDiarizerModel(let model):
            mm.downloadDiarizerModel(model.diarizationModel)

        case .conspiracyCancelDiarizerDownload:
            mm.cancelDiarizerDownload()

        case .conspiracySelectDiarizationModel(let model):
            mm.selectDiarizationModel(model.diarizationModel)

        case .conspiracyRemoveDiarizationModel(let model):
            mm.removeDiarizationModel(model.diarizationModel)

        case .conspiracyOpenQuickDictionary(let text):
            mm.openQuickDictionary(text: text)

        case .conspiracyCopyMarkdown(let meetingID):
            let summary = meetingID.flatMap { id in mm.meetings.first(where: { $0.id == id }) }
            _ = mm.copyMarkdown(for: summary)

        case .conspiracyCopyFilePath(let meetingID):
            let summary = meetingID.flatMap { id in mm.meetings.first(where: { $0.id == id }) }
            _ = mm.copyFilePath(for: summary)

        case .conspiracyRevealInFinder(let meetingID):
            let summary = meetingID.flatMap { id in mm.meetings.first(where: { $0.id == id }) }
            mm.revealInFinder(for: summary)

        case .conspiracyOpenInDefaultEditor(let meetingID):
            let summary = meetingID.flatMap { id in mm.meetings.first(where: { $0.id == id }) }
            mm.openInDefaultEditor(for: summary)

        case .gitSyncNow:
            controller.gitSync.syncNow()

        case .openSettings(let tab):
            if tab == .sync {
                controller.openSyncSettings()
            } else {
                controller.openSettingsHandler?()
            }

        default:
            break
        }
    }
}
